import WebKit

/// Open a page in a hidden WebKit view, as a reader's browser would, and run
/// an async JavaScript function inside it once it has loaded.
///
/// For sites whose comment service only answers the site's own pages
/// (Washington Post's Coral, WSJ's OpenWeb): the script makes the same
/// request the page's comment panel makes, from the page, so it carries the
/// page's real origin and cookies. Nothing is spoofed.
@MainActor
final class PageScript: NSObject, WKNavigationDelegate {
    private var loaded: CheckedContinuation<Bool, Never>?

    /// `body` is the body of an async JS function; its return value must be
    /// JSON-serializable (return JSON.stringify(...) for anything nested).
    static func run(_ url: URL, body: String, arguments: [String: Any] = [:],
                    timeout: TimeInterval = 45) async -> Any? {
        let runner = PageScript()
        return await runner.go(url, body: body, arguments: arguments, timeout: timeout)
    }

    private func go(_ url: URL, body: String, arguments: [String: Any], timeout: TimeInterval) async -> Any? {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900),
                             configuration: WKWebViewConfiguration())
        view.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"
        view.navigationDelegate = self
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            loaded = c
            view.load(URLRequest(url: url))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self?.finish(false)
            }
        }
        guard ok else { view.stopLoading(); return nil }
        let result = try? await view.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        view.navigationDelegate = nil
        return result
    }

    private func finish(_ ok: Bool) {
        loaded?.resume(returning: ok)
        loaded = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(false) }
}
