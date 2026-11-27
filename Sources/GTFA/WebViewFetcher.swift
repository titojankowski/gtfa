import Foundation
import AppKit
import WebKit
import OSLog

private let logger = Logger(subsystem: "com.gtfa", category: "webview")

/// Fetches content through a real WebKit engine so we can get past defenses that
/// block plain HTTP clients: Cloudflare/JS challenges, publisher bot blocks
/// (e.g. science.org 403s), and NCBI/PMC's "Preparing to download…" proof-of-work
/// gate. A hidden WKWebView runs the page's JavaScript, carries real browser
/// headers and cookies, and hands us the resulting PDF via WKDownload.
/// A page loaded in the engine: its live DOM, where it ended up after
/// redirects, and (if asked for) the page printed to PDF.
struct RenderedPage {
    let html: String
    let finalURL: URL?
    let pdf: Data?
}

@MainActor
final class WebViewFetcher: NSObject {
    private enum Mode { case pdf, html, render }

    private var webView: WKWebView?
    private var mode: Mode = .pdf
    private var pdfContinuation: CheckedContinuation<Data?, Never>?
    private var htmlContinuation: CheckedContinuation<String?, Never>?
    private var renderContinuation: CheckedContinuation<RenderedPage?, Never>?
    private var renderScheduled = false
    private var renderSettle: TimeInterval = 2
    private var timeoutTask: Task<Void, Never>?
    private var didResume = false
    private var downloadStarted = false
    private var downloadTempURL: URL?

    // A current, real Safari UA. Challenge pages fingerprint the engine, so keep
    // this consistent with the WebKit build we actually run on.
    private let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

    /// Load `url` in the engine and return PDF bytes once the page (or a redirect
    /// it triggers) resolves to a PDF download. Returns nil on timeout or failure.
    func fetchPDF(from url: URL, timeout: TimeInterval = 45) async -> Data? {
        await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            beginPDF(url: url, timeout: timeout, cont: cont)
        }
    }

    /// Load `url`, let its JavaScript run, and return the rendered HTML. Useful
    /// for scraping pages (e.g. a publisher landing page) that a plain fetch
    /// cannot reach, so we can pull `citation_pdf_url` out of the live DOM.
    func fetchRenderedHTML(from url: URL, timeout: TimeInterval = 30) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            beginHTML(url: url, timeout: timeout, cont: cont)
        }
    }

    /// Load `url`, let it settle (scripts, lazy images), and return its DOM and
    /// a PDF of the whole page. This is how a web page that is not a paper — an
    /// archived news story, say — becomes a file. The caller inspects `html`
    /// before keeping the PDF: a CAPTCHA page prints just as happily.
    func renderPage(from url: URL, timeout: TimeInterval = 45, settle: TimeInterval = 2) async -> RenderedPage? {
        await withCheckedContinuation { (cont: CheckedContinuation<RenderedPage?, Never>) in
            reset()
            mode = .render
            renderSettle = settle
            renderContinuation = cont
            startLoad(url: url, timeout: timeout)
        }
    }

    // MARK: - Setup

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        let view = WKWebView(frame: .init(x: 0, y: 0, width: 1024, height: 768), configuration: config)
        view.customUserAgent = userAgent
        view.navigationDelegate = self
        return view
    }

    private func beginPDF(url: URL, timeout: TimeInterval, cont: CheckedContinuation<Data?, Never>) {
        reset()
        mode = .pdf
        pdfContinuation = cont
        startLoad(url: url, timeout: timeout)
    }

    private func beginHTML(url: URL, timeout: TimeInterval, cont: CheckedContinuation<String?, Never>) {
        reset()
        mode = .html
        htmlContinuation = cont
        startLoad(url: url, timeout: timeout)
    }

    private func startLoad(url: URL, timeout: TimeInterval) {
        let view = makeWebView()
        webView = view
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            logger.warning("WebView fetch timed out for \(url)")
            self?.finish(pdf: nil, html: nil)
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        view.load(req)
    }

    // MARK: - Completion

    private func finish(pdf: Data?, html: String?) {
        guard !didResume else { return }
        didResume = true
        timeoutTask?.cancel()
        timeoutTask = nil

        if let temp = downloadTempURL {
            try? FileManager.default.removeItem(at: temp)
            downloadTempURL = nil
        }
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil

        if let cont = pdfContinuation {
            pdfContinuation = nil
            cont.resume(returning: pdf)
        }
        if let cont = htmlContinuation {
            htmlContinuation = nil
            cont.resume(returning: html)
        }
        if let cont = renderContinuation {
            renderContinuation = nil
            cont.resume(returning: rendered)
        }
    }

    private var rendered: RenderedPage?

    private func reset() {
        rendered = nil
        renderScheduled = false
        didResume = false
        downloadStarted = false
        downloadTempURL = nil
    }
}

// MARK: - WKNavigationDelegate

extension WebViewFetcher: WKNavigationDelegate {
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        if mode == .pdf && mime.contains("application/pdf") {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView,
                 navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        downloadStarted = true
        download.delegate = self
    }

    func webView(_ webView: WKWebView,
                 navigationAction: WKNavigationAction,
                 didBecome download: WKDownload) {
        downloadStarted = true
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if mode == .render {
            // A page can finish more than once (script redirects); capture
            // once, after it has had time to settle, whatever is showing then.
            guard !renderScheduled else { return }
            renderScheduled = true
            let settle = renderSettle
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(settle * 1_000_000_000))
                guard let self, !self.didResume, let view = self.webView else { return }
                self.rendered = await PageCapture.capture(view)
                self.finish(pdf: nil, html: nil)
            }
            return
        }
        guard mode == .html else {
            // In PDF mode a finished page is often just an interstitial (e.g. the
            // PMC proof-of-work gate) that then redirects to the real PDF. Keep
            // waiting for the download or the timeout rather than resolving here.
            return
        }
        webView.evaluateJavaScript("document.documentElement.outerHTML") { [weak self] result, _ in
            self?.finish(pdf: nil, html: result as? String)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        // WebKit reports "Frame load interrupted" when a navigation is converted
        // into a download — that's success in progress, not a failure.
        if !downloadStarted { finish(pdf: nil, html: nil) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !downloadStarted { finish(pdf: nil, html: nil) }
    }
}

// MARK: - WKDownloadDelegate

extension WebViewFetcher: WKDownloadDelegate {
    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("gtfa-\(UUID().uuidString).pdf")
        downloadTempURL = temp
        completionHandler(temp)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let data = downloadTempURL.flatMap { try? Data(contentsOf: $0) }
        finish(pdf: data, html: nil)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        logger.warning("WebView download failed: \(error.localizedDescription)")
        finish(pdf: nil, html: nil)
    }
}

// MARK: - Page capture

enum PageCapture {
    /// Scroll through the page so lazy-loaded images arrive, then take the DOM
    /// and print the full page to PDF.
    @MainActor
    static func capture(_ view: WKWebView) async -> RenderedPage {
        _ = try? await view.evaluateJavaScript(
            "window.scrollTo(0, document.body ? document.body.scrollHeight : 0); 0")
        try? await Task.sleep(nanoseconds: 800_000_000)
        _ = try? await view.evaluateJavaScript("window.scrollTo(0, 0); 0")
        let html = (try? await view.evaluateJavaScript("document.documentElement.outerHTML")) as? String ?? ""
        let pdf = try? await view.pdf(configuration: WKPDFConfiguration())
        return RenderedPage(html: html, finalURL: view.url, pdf: pdf)
    }
}

// MARK: - Interactive challenge window

/// A real window showing a page that wants a human: archive.today puts a
/// reCAPTCHA in front of every automated browser (always, from VPN exit IPs),
/// and no headless engine can answer it. The app shows the page, the user
/// ticks the box, and the fetch carries on by itself once `isSolved` says the
/// wall is gone. The clearance cookie lands in the default website data store
/// that the hidden engine shares, so later fetches skip the check while it
/// lasts. App only: the CLI has no window to show.
@MainActor
final class ChallengeWindow: NSObject, NSWindowDelegate {
    private var closedByUser = false

    static func solve(url: URL, site: String, title: String, timeout: TimeInterval = 180,
                      isSolved: @escaping (String) -> Bool) async -> RenderedPage? {
        let controller = ChallengeWindow()
        return await controller.run(url: url, site: site, title: title, timeout: timeout, isSolved: isSolved)
    }

    private func run(url: URL, site: String, title: String, timeout: TimeInterval,
                     isSolved: (String) -> Bool) async -> RenderedPage? {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 760),
                             configuration: WKWebViewConfiguration())
        view.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"
        let window = NSWindow(contentRect: view.frame,
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentView = view
        window.delegate = self
        window.center()
        // Bring it up in front of the GTFA window the user is already using;
        // no NSApp.activate, so it never pulls focus from another app.
        window.makeKeyAndOrderFront(nil)
        view.load(URLRequest(url: url))
        // If the user has gone to another app while the fetch runs, the
        // window is out of sight: say so with a notification and a Dock bounce.
        ChallengeAlert.shared.announce(site: site, window: window)

        defer { ChallengeAlert.shared.clear(); window.delegate = nil; window.close() }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !closedByUser {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !view.isLoading,
                  let html = (try? await view.evaluateJavaScript("document.documentElement.outerHTML")) as? String,
                  isSolved(html) else { continue }
            try? await Task.sleep(nanoseconds: 2_000_000_000) // let the real page settle
            return await PageCapture.capture(view)
        }
        return nil
    }

    func windowWillClose(_ notification: Notification) { closedByUser = true }
}
