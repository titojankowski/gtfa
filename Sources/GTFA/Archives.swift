import Foundation
import OSLog

private let logger = Logger(subsystem: "com.gtfa", category: "archives")

/// The web archives: the Internet Archive's Wayback Machine (web.archive.org)
/// and archive.today (archive.ph / .is / .today / .li / .vn / .md / .fo).
///
/// Three ways in:
/// 1. A DOI the live sources can't deliver: look for an archived copy of the
///    publisher's PDF, or of its landing page and that page's PDF link
///    (`tryWayback(doi:)`, a step in the main chain).
/// 2. A web address that isn't a paper (news story, blog post, a page that has
///    since gone or gone behind a paywall): the newest archived copy, saved as
///    a PDF of the page (`fetchFromArchives(url:)`).
/// 3. An archive link itself (`fetchArchiveSnapshot(_:)`): the user already
///    chose the copy; fetch exactly that one.
///
/// Wayback raw mode (`<timestamp>id_/<url>`) returns the archived bytes
/// untouched, so an archived PDF arrives as the PDF. A timestamp of
/// 29991231 asks for the capture closest to the far future: the newest.
extension ArticleFetcher {
    static let archiveTodayHosts: Set<String> = [
        "archive.ph", "archive.is", "archive.today", "archive.li",
        "archive.vn", "archive.md", "archive.fo",
    ]

    static func isArchiveURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return host == "web.archive.org" || host == "wayback.archive.org" || archiveTodayHosts.contains(host)
    }

    // MARK: - Wayback Machine

    private struct WaybackCapture {
        let data: Data
        let timestamp: String?
    }

    /// Real captures of `url`, newest first: HTTP 200 only, one per distinct
    /// content digest. The plain "newest capture" is often not the page — for
    /// nature.com/articles/s41467-021-24241-2 the last three captures are a
    /// 1.2 KB Akamai "Client Challenge" page recorded with no status, and the
    /// article itself is a 200 from June 2025. CDX on one exact URL needs no
    /// key (wildcard queries do). Nil when CDX itself is unavailable.
    private func waybackCaptures(_ url: String, before timestamp: String? = nil) async -> [String]? {
        var comps = URLComponents(string: "https://web.archive.org/cdx/search/cdx")!
        comps.queryItems = [
            URLQueryItem(name: "url", value: url),
            URLQueryItem(name: "output", value: "json"),
            URLQueryItem(name: "filter", value: "statuscode:200"),
            URLQueryItem(name: "fl", value: "timestamp,digest"),
            URLQueryItem(name: "limit", value: "-12"),
        ]
        if let timestamp { comps.queryItems?.append(URLQueryItem(name: "to", value: timestamp)) }
        guard let cdx = comps.url,
              let (data, resp) = await request(cdx, timeout: 20), resp.statusCode == 200,
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String]] else { return nil }
        var seen = Set<String>()
        return rows.dropFirst().reversed().compactMap { row in
            guard row.count >= 2, seen.insert(row[1]).inserted else { return nil }
            return row[0]
        }
    }

    /// The newest real capture of a page (skipping archived bot walls), or the
    /// newest real one at or before `timestamp` when the user gave one.
    private func waybackBestPage(_ url: String, timestamp: String? = nil) async -> WaybackCapture? {
        if let stamps = await waybackCaptures(url, before: timestamp) {
            for ts in stamps.prefix(4) {
                guard let capture = await waybackRaw(url, timestamp: ts) else { continue }
                let html = String(decoding: capture.data.prefix(200_000), as: UTF8.self)
                if looksLikePDF(capture.data) || !Self.isChallengePage(html) { return capture }
                logger.info("Wayback capture \(ts, privacy: .public) of \(url, privacy: .public) is a bot wall; trying an older one")
            }
            if !stamps.isEmpty { return nil }
        }
        // CDX down or rate-limited: settle for the nearest capture.
        return await waybackRaw(url, timestamp: timestamp ?? "29991231")
    }

    /// The newest capture of `url` (or the one nearest `timestamp`), raw.
    private func waybackRaw(_ url: String, timestamp: String = "29991231") async -> WaybackCapture? {
        guard let lookup = URL(string: "https://web.archive.org/web/\(timestamp)id_/\(url)"),
              let (data, resp) = await request(lookup, timeout: 30),
              resp.statusCode == 200 else { return nil }
        let ts = resp.url.flatMap {
            extractAttribute(html: $0.absoluteString, pattern: #"/web/(\d{14})id_/"#)
        }
        return WaybackCapture(data: data, timestamp: ts)
    }

    /// Archived copies of the paper behind `doi`. Asks Crossref where the
    /// publisher keeps the article (landing page, full-text links), then looks
    /// each up on the Wayback Machine. The landing page goes first because its
    /// `citation_pdf_url` names the PDF URL most likely to have been captured.
    func tryWayback(doi: String) async -> Data? {
        var landings: [String] = []
        var pdfCandidates: [String] = []

        if let work = await crossrefWork(doi) {
            if let primary = (work["resource"] as? [String: Any])?["primary"] as? [String: Any],
               let landing = primary["URL"] as? String {
                landings.append(landing)
            }
            for link in work["link"] as? [[String: Any]] ?? [] {
                guard let u = link["URL"] as? String else { continue }
                let type = (link["content-type"] as? String ?? "unspecified").lowercased()
                if type.contains("pdf") || type == "unspecified" { pdfCandidates.append(u) }
            }
        }
        for candidate in publisherPDFCandidates(doi: doi) {
            pdfCandidates.append(candidate.replacingOccurrences(of: "?download=true", with: ""))
            pdfCandidates.append(candidate)
        }

        for landing in landings.prefix(2) {
            updateStatus("Wayback Machine: looking up the article page...")
            guard let capture = await waybackBestPage(landing) else { continue }
            if looksLikePDF(capture.data) { return capture.data }
            let html = String(decoding: capture.data, as: UTF8.self)
            if let pdfStr = extractAttribute(html: html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#),
               let pdfURL = URL(string: pdfStr.replacingOccurrences(of: "&amp;", with: "&"),
                                relativeTo: URL(string: landing))?.absoluteString {
                pdfCandidates.insert(pdfURL, at: 0)
            }
        }

        var seen = Set<String>()
        for candidate in pdfCandidates where seen.insert(candidate).inserted {
            guard seen.count <= 6 else { break } // a few cheap lookups, not a crawl
            updateStatus("Wayback Machine: checking an archived PDF...")
            if let capture = await waybackRaw(candidate), looksLikePDF(capture.data) {
                return capture.data
            }
        }
        return nil
    }

    /// The newest Wayback capture of a web page: the PDF itself if the URL was
    /// one, the paper's archived PDF if the page names one, otherwise the
    /// archived page printed to PDF.
    private func waybackPage(_ url: URL, timestamp: String? = nil) async -> (Data, String)? {
        updateStatus("Checking the Wayback Machine...")
        guard let capture = await waybackBestPage(url.absoluteString, timestamp: timestamp) else {
            logger.info("No usable Wayback capture of \(url, privacy: .public)")
            return nil
        }
        let fallbackName = Self.webFilename(for: url, title: nil)
        if looksLikePDF(capture.data) { return (capture.data, fallbackName) }

        let html = String(decoding: capture.data, as: UTF8.self)
        let title = Self.pageTitle(html)
        let name = Self.webFilename(for: url, title: title)

        // An article page: prefer its archived PDF to a printout of the page.
        if let pdfStr = extractAttribute(html: html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#),
           let pdfURL = URL(string: pdfStr.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: url)?.absoluteString,
           let pdf = await waybackRaw(pdfURL, timestamp: capture.timestamp ?? "29991231"), looksLikePDF(pdf.data) {
            return (pdf.data, name)
        }

        // The Wayback Machine faithfully archives bot walls too.
        if Self.isChallengePage(html) {
            logger.info("Wayback's capture of \(url, privacy: .public) is a bot wall")
            notFoundReason = notFoundReason ?? "The Wayback Machine only has the site's bot check for that page, not the page."
            return nil
        }

        // `if_` = the archived page with its links rewritten to the archive
        // (so styles and images load) but without the Wayback toolbar.
        guard let ts = capture.timestamp,
              let viewURL = URL(string: "https://web.archive.org/web/\(ts)if_/\(url.absoluteString)") else { return nil }
        updateStatus("Found a Wayback copy from \(Self.humanDate(ts)). Saving the page...")
        guard let page = await web.renderPage(from: viewURL, timeout: 60, settle: 3),
              let pdf = page.pdf, looksLikePDF(pdf), !Self.isChallengePage(page.html) else { return nil }
        return (pdf, name)
    }

    // MARK: - archive.today

    static func isCaptchaPage(_ html: String) -> Bool {
        let markers = ["g-recaptcha", "recaptcha/api.js", "Please complete the security check",
                       "hcaptcha.com", "challenges.cloudflare.com/turnstile"]
        return markers.contains { html.contains($0) }
    }

    /// archive.today snapshot ids are short base-62 paths (archive.ph/AbC12);
    /// the long form is /<14-digit timestamp>/<url>.
    static func isArchiveTodaySnapshot(_ url: URL?) -> Bool {
        guard let url, let host = url.host?.lowercased(),
              archiveTodayHosts.contains(host.replacingOccurrences(of: "www.", with: "")) else { return false }
        let path = url.path
        return path.range(of: #"^/[A-Za-z0-9]{4,8}$"#, options: .regularExpression) != nil
            || path.range(of: #"^/\d{14}/"#, options: .regularExpression) != nil
    }

    /// Load an archive.today page, handing its CAPTCHA to the user when there
    /// is a screen to show it on.
    private func archiveTodayRender(_ pageURL: URL) async -> RenderedPage? {
        guard var page = await web.renderPage(from: pageURL, timeout: 45, settle: 2) else { return nil }
        guard Self.isCaptchaPage(page.html) else { return page }

        guard interactive else {
            if notFoundReason == nil {
                notFoundReason = "archive.today wants a CAPTCHA, as it does for every automated browser "
                    + (NetworkInfo.vpnActive() ? "(and every VPN address). " : "(more often on a VPN). ")
                    + "Paste the link into the GTFA app, which shows you the check, or open it yourself: "
                    + pageURL.absoluteString
            }
            return nil
        }
        updateStatus("archive.today wants a CAPTCHA. Solve it in the window that opened...")
        guard let solved = await ChallengeWindow.solve(
            url: pageURL, site: "archive.today", title: "archive.today: solve the check and GTFA carries on",
            isSolved: { !Self.isCaptchaPage($0) }) else {
            notFoundReason = notFoundReason ?? "archive.today's CAPTCHA wasn't solved."
            return nil
        }
        page = solved
        return page
    }

    /// The newest archive.today snapshot of `url`, printed to PDF.
    private func archiveTodayPage(_ url: URL) async -> (Data, String)? {
        guard let lookup = URL(string: "https://archive.ph/newest/\(url.absoluteString)") else { return nil }
        updateStatus("Checking archive.today...")
        guard let page = await archiveTodayRender(lookup) else { return nil }
        // No snapshot: archive.today stays on /newest/ (or offers to archive it).
        guard Self.isArchiveTodaySnapshot(page.finalURL) else {
            logger.info("archive.today has no snapshot of \(url, privacy: .public) (ended at \(page.finalURL?.absoluteString ?? "nil", privacy: .public), captcha=\(Self.isCaptchaPage(page.html), privacy: .public), \(page.html.count, privacy: .public) chars)")
            return nil
        }
        guard let pdf = page.pdf, looksLikePDF(pdf) else { return nil }
        updateStatus("Found on archive.today! Saving the page...")
        return (pdf, Self.webFilename(for: url, title: Self.pageTitle(page.html)))
    }

    // MARK: - Entry points

    /// A web page from the archives: archive.today first (it captures the page
    /// as a reader saw it, paywall usually lifted), then the Wayback Machine.
    func fetchFromArchives(url: URL) async -> (Data, String)? {
        if let found = await archiveTodayPage(url) { return found }
        if let found = await waybackPage(url) { return found }
        return nil
    }

    /// An archive link the user pasted: fetch that snapshot, not the newest.
    func fetchArchiveSnapshot(_ snapshot: URL) async -> (Data, String)? {
        let host = (snapshot.host ?? "").lowercased()
        if host.hasSuffix("archive.org") {
            // /web/<timestamp><flags>/<original url>
            if let ts = extractAttribute(html: snapshot.absoluteString, pattern: #"/web/(\d{1,14})[a-z_]*/"#),
               let original = extractAttribute(html: snapshot.absoluteString, pattern: #"/web/\d{1,14}[a-z_]*/(.+)$"#),
               let originalURL = URL(string: original.hasPrefix("http") ? original : "https://\(original)") {
                updateStatus("Wayback Machine link: fetching that capture...")
                if let found = await waybackPage(originalURL, timestamp: ts) { return found }
                notFoundReason = notFoundReason ?? "The Wayback Machine has no capture at that link."
                return nil
            }
            // Anything else on archive.org (a /details/ item page): print it.
        }

        updateStatus("Archive link: opening the snapshot...")
        let page: RenderedPage?
        if Self.archiveTodayHosts.contains(host.replacingOccurrences(of: "www.", with: "")) {
            page = await archiveTodayRender(snapshot)
        } else {
            page = await web.renderPage(from: snapshot, timeout: 60, settle: 3)
        }
        guard let page, let pdf = page.pdf, looksLikePDF(pdf) else {
            notFoundReason = notFoundReason ?? "Couldn't load that archive link."
            return nil
        }
        // A snapshot of a paper: the archived page may link the archived PDF.
        if let pdfStr = extractAttribute(html: page.html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#),
           let pdfURL = URL(string: pdfStr, relativeTo: snapshot)?.absoluteURL,
           Self.isArchiveURL(pdfURL),
           let paper = await fetchPDFData(from: pdfURL, timeout: 30) {
            return (paper, Self.webFilename(for: snapshot, title: Self.pageTitle(page.html)))
        }
        updateStatus("Saving the archived page...")
        return (pdf, Self.webFilename(for: snapshot, title: Self.pageTitle(page.html)))
    }

    // MARK: - Naming

    static func pageTitle(_ html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"<title[^>]*>([^<]+)</title>"#, options: [.caseInsensitive]),
              let m = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        let title = String(html[r])
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty || title.lowercased().hasPrefix("archive.") ? nil : title
    }

    /// "nytimes.com - The headline.pdf", or host + last path segment when the
    /// page has no usable title.
    static func webFilename(for url: URL, title: String?) -> String {
        let host = (url.host ?? "page").replacingOccurrences(of: "www.", with: "")
        if let title {
            let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/\\:|\n\t")).joined(separator: " ")
            return "\(host) - \(String(cleaned.prefix(90)).trimmingCharacters(in: .whitespaces)).pdf"
        }
        let last = url.deletingPathExtension().lastPathComponent
        return (last.isEmpty || last == "/" ? host : "\(host)_\(last)") + ".pdf"
    }

    /// 20261104192149 -> "Nov 4, 2026"
    static func humanDate(_ ts: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMddHHmmss"
        f.timeZone = TimeZone(identifier: "UTC")
        guard let d = f.date(from: String(ts.prefix(14))) else { return ts }
        return d.formatted(date: .abbreviated, time: .omitted)
    }
}
