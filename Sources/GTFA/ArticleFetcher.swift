import Foundation
import OSLog

private let logger = Logger(subsystem: "com.gtfa", category: "fetcher")

@Observable
@MainActor
class ArticleFetcher {
    var status: String = "Ready"
    var isLoading: Bool = false

    /// Optional observer for status updates, for non-UI (CLI) callers.
    var onStatus: ((String) -> Void)?

    /// Why the last failed fetch failed, when there's something more useful to
    /// say than "not found" — set when a site answered with an INTERACTIVE
    /// Cloudflare challenge (SSRN, ScienceDirect), which no headless engine can
    /// pass but the user's own browser passes without noticing. Without this
    /// the app blames itself for a wall it cannot climb and gives the user
    /// nowhere to go. Cleared at the start of every fetch.
    var notFoundReason: String?

    /// Opt-in for sources that redistribute paywalled work without the
    /// publisher's permission (currently Sci-Hub). Off by default: the legal
    /// chain runs alone unless a caller asks for more, so nothing arrives from
    /// a grey-zone source without someone having chosen it.
    var greyZone: Bool = false

    /// True when the legal chain came up empty and a grey-zone source would
    /// have been tried next. Lets callers tell "no copy exists anywhere" from
    /// "no *freely licensed* copy exists" and suggest `--grey-zone`.
    var greyZoneWouldHelp: Bool = false

    private let scihubMirrors = [
        "https://sci-hub.se",
        "https://sci-hub.st",
        "https://sci-hub.ru",
        "https://sci-hub.ee",
        "https://sci-hub.ren",
    ]

    private let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"

    let web = WebViewFetcher()

    /// When true, the caller has a screen (the app): a site that demands a
    /// CAPTCHA (archive.today) is shown in a window for the user to solve
    /// instead of being given up on. The CLI leaves this off.
    var interactive: Bool = false

    /// Skip the live sources and go straight to the web archives
    /// (Wayback Machine, archive.today). CLI `--archive`.
    var archiveOnly: Bool = false

    /// How many reader comments to append after the article (most
    /// recommended first); 0 means none. Sites with a provider, see
    /// Comments.swift. CLI `--comments [N|all]`, app checkbox.
    var commentsLimit: Int = 0

    /// Hosts that answered 429 Too Many Requests even after a backoff retry
    /// during this fetch. On a VPN this is the usual reason a fetch fails: the
    /// exit IP is shared by thousands of users, and sites such as
    /// web.archive.org throttle it (measured 2026-11-26 on a commercial VPN:
    /// every Wayback request 429, the same request off-VPN 200).
    /// Without this record the miss reads as "not found".
    var rateLimitedHosts = Set<String>()

    /// One session for the whole fetcher. A fresh URLSession per request (the
    /// old computed property) never released its connections and repeated the
    /// TLS handshake every time, which costs most on a high-latency VPN path.
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        // A VPN reconnecting mid-fetch (sleep/wake, server switch) otherwise
        // fails every request instantly with "network connection was lost".
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    func fetchPDF(doi input: String) async -> (Data, String)? {
        let article = await fetchArticle(doi: input)
        return await addComments(to: article, input: input)
    }

    private func fetchArticle(doi: String) async -> (Data, String)? {
        isLoading = true
        notFoundReason = nil
        greyZoneWouldHelp = false
        rateLimitedHosts = []
        defer {
            isLoading = false
            explainRateLimitsIfNeeded()
        }

        // An archive snapshot link (web.archive.org/web/…, archive.ph/…):
        // the user already picked the copy they want, so fetch that.
        if let snapshot = Self.articleURL(from: doi), Self.isArchiveURL(snapshot) {
            return await fetchArchiveSnapshot(snapshot)
        }
        // --archive with a web address: don't touch the live site at all.
        if archiveOnly, let page = Self.articleURL(from: doi), !Self.looksLikeDOI(Self.normalizeDOI(doi)) {
            if let found = await fetchFromArchives(url: page) { return found }
            if notFoundReason == nil {
                notFoundReason = "No archived copy of that page on the Wayback Machine or archive.today."
            }
            return nil
        }

        var doi = Self.normalizeDOI(doi)

        // The user pasted an article URL that carries no DOI in its path — e.g.
        // Copernicus journals number articles by volume/page
        // (https://acp.copernicus.org/articles/21/14507/2021/). Every source
        // below is keyed by DOI, so without this the whole chain runs against a
        // URL-shaped "DOI" and always ends in "Article not found". Ask the page
        // itself instead: open-access publishers advertise both the PDF and the
        // canonical DOI in Highwire meta tags.
        if !Self.looksLikeDOI(doi), let pageURL = Self.articleURL(from: doi) {
            updateStatus("No DOI in that link — reading the article page...")
            if let found = await articlePage(pageURL) {
                if let pdf = found.pdf {
                    updateStatus("Found PDF link on the article page! Downloading...")
                    return (pdf, found.doi.map { $0.replacingOccurrences(of: "/", with: "_") + ".pdf" }
                                 ?? Self.filename(for: pageURL))
                }
                if let recovered = found.doi {
                    updateStatus("Recovered DOI from the page: \(recovered)")
                    doi = recovered
                }
            }
            // The page itself was unreachable (nature.com 303s non-browser
            // clients) — fall back to reconstructing the DOI from the URL for
            // publishers that encode it, confirming each guess with Crossref.
            if !Self.looksLikeDOI(doi) {
                for candidate in Self.doiCandidates(from: pageURL) where await doiExists(candidate) {
                    updateStatus("Derived DOI from the link: \(candidate)")
                    doi = candidate
                    break
                }
            }

            // Still no DOI: it isn't a paper the DOI chain can find (a news
            // story, a blog post, a page that has since gone or is paywalled).
            // The web archives are keyed by URL, so ask them for it instead of
            // stopping at "No DOI found".
            guard Self.looksLikeDOI(doi) else {
                updateStatus("No DOI on that page — checking the web archives...")
                if let page = await fetchFromArchives(url: pageURL) { return page }
                if notFoundReason == nil {
                    notFoundReason = "No DOI on that page, and no archived copy on the Wayback Machine or archive.today."
                }
                return nil
            }
        }

        let filename = doi.replacingOccurrences(of: "/", with: "_") + ".pdf"

        updateStatus("Searching for DOI: \(doi)")

        // A preprint DOI is often the WRONG thing to chase. SSRN in particular
        // (10.2139) is a Cloudflare-walled dead end — see trySSRN — while the
        // very same paper sits at a journal DOI that every tier below can
        // fetch. Crossref carries no preprint→published relation for these, so
        // find the twin by title and try it FIRST, keeping the preprint as the
        // fallback. This is what turns "Article not found" into a PDF for
        // 10.2139/ssrn.5142235 (the flash-atomisation MCB paper), which is
        // published as 10.1016/j.jaerosci.2025.106677.
        if let twin = await publishedVersion(of: doi) {
            updateStatus("That's a preprint — the published version is \(twin)")
            if let pdf = await fetchFromSources(doi: twin) {
                return (pdf, twin.replacingOccurrences(of: "/", with: "_") + ".pdf")
            }
            updateStatus("Published version didn't come through — back to the preprint")
        }

        if let pdf = await fetchFromSources(doi: doi) { return (pdf, filename) }
        return nil
    }

    /// The retrieval chain for one DOI, in the order the sources are worth
    /// trying. Split out of `fetchPDF` so a preprint and its published twin can
    /// each be run through the whole thing.
    private func fetchFromSources(doi: String) async -> Data? {
        if archiveOnly {
            updateStatus("Archive only: checking the Wayback Machine...")
            return await tryWayback(doi: doi)
        }

        // 1. Publisher Direct
        updateStatus("Checking Publisher Direct...")
        if let pdf = await tryPublisherDirect(doi: doi) {
            updateStatus("Found via Publisher Direct! Downloading...")
            return pdf
        }

        // 2. Landing Page Scrape
        updateStatus("Publisher Direct failed. Scanning landing page...")
        if let pdf = await tryLandingPageScrape(doi: doi) {
            updateStatus("Found PDF link on landing page! Downloading...")
            return pdf
        }

        // 3. Unpaywall
        updateStatus("Landing page scan failed. Checking Unpaywall...")
        if let pdf = await tryUnpaywall(doi: doi) {
            updateStatus("Found via Unpaywall! Downloading...")
            return pdf
        }

        // 4. PMC
        updateStatus("Unpaywall failed. Checking PubMed Central...")
        if let pdf = await tryPMC(doi: doi) {
            updateStatus("Found on PMC! Downloading...")
            return pdf
        }

        // 5. OpenAlex (often has direct PDF links Unpaywall lacks)
        updateStatus("PMC failed. Checking OpenAlex...")
        if let pdf = await tryOpenAlex(doi: doi) {
            updateStatus("Found via OpenAlex! Downloading...")
            return pdf
        }

        // 5b. Web archives. The Wayback Machine keeps copies of publisher PDFs
        //     and landing pages that are now gone, moved, or behind a wall a
        //     plain client cannot pass (and it is reachable from VPN IPs that
        //     publishers block). Cheap plain-HTTP lookups, so before the
        //     browser engine.
        updateStatus("OpenAlex failed. Checking the Wayback Machine...")
        if let pdf = await tryWayback(doi: doi) {
            updateStatus("Found on the Wayback Machine! Downloading...")
            return pdf
        }

        // 6. Browser engine — defeats bot blocks (science.org 403) and JS
        //    challenges (PMC proof-of-work) that plain HTTP clients can't pass.
        updateStatus("Trying browser engine (this can take a moment)...")
        if let pdf = await tryBrowserSources(doi: doi) {
            updateStatus("Found via browser engine! Downloading...")
            return pdf
        }

        // 7. Web Search (DOI)
        updateStatus("Searching web for open versions...")
        if let pdf = await tryWebSearch(query: "\"\(doi)\" filetype:pdf") {
            updateStatus("Found PDF via web search! Downloading...")
            return pdf
        }

        // 8. Web Search (Title)
        updateStatus("Web search (DOI) failed. Searching by title...")
        if let title = await getTitleFromDOI(doi: doi) {
            updateStatus("Title found: \(String(title.prefix(30)))...")
            if let pdf = await tryWebSearch(query: "\"\(title)\" filetype:pdf") {
                updateStatus("Found PDF via title search! Downloading...")
                return pdf
            }
        }

        // 9. Sci-Hub — LAST, and only when explicitly asked for. It
        //    redistributes paywalled work without the publisher's permission,
        //    so it is not something to fall into by default: everything above
        //    is either open access, the publisher's own copy, or a copy the
        //    author was entitled to post. Running it last also means a legal
        //    copy always wins when one exists, which the old ordering got
        //    backwards.
        guard greyZone else {
            greyZoneWouldHelp = true
            return nil
        }
        updateStatus("Legal sources exhausted. Checking Sci-Hub (grey zone)...")
        if let pdf = await trySciHub(doi: doi) {
            updateStatus("Found on Sci-Hub! Downloading...")
            return pdf
        }

        return nil
    }

    // MARK: - Status

    func updateStatus(_ msg: String) {
        status = msg
        onStatus?(msg)
        logger.info("\(msg)")
    }

    // MARK: - HTTP Helpers

    func request(_ url: URL, headers: [String: String] = [:], timeout: TimeInterval = 20) async -> (Data, HTTPURLResponse)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        // A host that already throttled us this fetch will again: don't pay
        // a backoff per lookup (the Wayback step makes up to eight).
        if let host = url.host, rateLimitedHosts.contains(host) { return nil }

        // A 429 is "slow down", not "no": back off once (honouring a short
        // Retry-After) before giving up on the source. A long Retry-After
        // means the IP is throttled for real; don't stall the chain on it.
        for attempt in 0..<2 {
            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else { return nil }
                if http.statusCode == 429 {
                    let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 3
                    if attempt == 0 && wait <= 8 {
                        logger.info("429 from \(url.host ?? "?"); retrying in \(wait)s")
                        try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                        continue
                    }
                    if let host = url.host { rateLimitedHosts.insert(host) }
                }
                return (data, http)
            } catch {
                logger.warning("Request failed for \(url): \(error)")
                return nil
            }
        }
        return nil
    }

    /// Turn "a host throttled us" into the failure reason, naming the VPN
    /// when one is up, because that is nearly always why.
    private func explainRateLimitsIfNeeded() {
        // Cloudflare scores the client IP before anything else, and VPN exit
        // IPs score badly: a check a home connection passes silently becomes
        // an interactive one. Say so rather than leaving it at "the site".
        if let reason = notFoundReason, reason.contains("Cloudflare"), NetworkInfo.vpnActive() {
            notFoundReason = reason + " You're on a VPN, which makes these checks stricter; "
                + "with the VPN off (or GTFA excluded from it) the check may not appear."
            return
        }
        guard notFoundReason == nil, !rateLimitedHosts.isEmpty else { return }
        let hosts = rateLimitedHosts.sorted().joined(separator: ", ")
        if NetworkInfo.vpnActive() {
            notFoundReason = "\(hosts) refused this connection with 429 Too Many Requests. "
                + "You're on a VPN, and its exit IP is shared and throttled. "
                + "Switch VPN server, turn the VPN off for this fetch, or exclude GTFA from the VPN (split tunneling)."
        } else {
            notFoundReason = "\(hosts) refused this connection with 429 Too Many Requests. Wait a minute and try again."
        }
    }

    private func isPDF(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("application/pdf") == true
    }

    func fetchPDFData(from url: URL, timeout: TimeInterval = 25, headers: [String: String] = [:]) async -> Data? {
        guard let (data, resp) = await request(url, headers: headers, timeout: timeout) else { return nil }
        guard resp.statusCode == 200 else { return nil }
        // Trust the bytes, not the header: some servers mislabel a real PDF, and
        // others return an HTML "access denied"/challenge page with a PDF
        // Content-Type. The %PDF magic number is authoritative.
        return looksLikePDF(data) ? data : nil
    }

    /// True if the data really is a PDF (starts with the %PDF- signature within
    /// the first bytes, allowing for a small amount of leading whitespace/BOM).
    func looksLikePDF(_ data: Data) -> Bool {
        guard data.count > 1024 else { return false }
        let head = data.prefix(1024)
        guard let sig = "%PDF-".data(using: .ascii) else { return false }
        return head.range(of: sig) != nil
    }

    // MARK: - HTML Parsing Helpers

    func extractAttribute(html: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        let range = NSRange(html.startIndex..., in: html)
        guard let match = regex.firstMatch(in: html, range: range), match.numberOfRanges > 1 else { return nil }
        guard let capRange = Range(match.range(at: 1), in: html) else { return nil }
        return String(html[capRange])
    }

    func extractAllMatches(html: String, pattern: String, group: Int = 1) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, range: range).compactMap { match in
            guard match.numberOfRanges > group, let r = Range(match.range(at: group), in: html) else { return nil }
            return String(html[r])
        }
    }

    // MARK: - Sci-Hub

    /// Sci-Hub mirrors serve an HTML page whose iframe/embed/button points at
    /// the PDF host (currently sci.bban.top). That host is fronted by
    /// Cloudflare and answers a referer-less request with a managed challenge
    /// (HTTP 403, "Just a moment..."), so the download must carry the mirror
    /// page as `Referer` — exactly what a browser would send from the iframe.
    /// Without it every mirror "finds" the article and then fails to fetch it,
    /// which the user sees as "Found on Sci-Hub" followed by "Article not found".
    private func trySciHub(doi: String) async -> Data? {
        // Mirrors share one PDF host, so a URL one mirror handed us that the
        // host refused will be refused again from the next mirror. Skip repeats
        // instead of announcing the same "find" several times.
        var refusedPDFURLs = Set<String>()
        // Mirror pages that answered with a CAPTCHA. If no mirror works, the
        // app shows the first of these to the user to solve.
        var captchaPages: [(mirror: String, url: URL)] = []

        for mirror in scihubMirrors {
            guard let url = URL(string: "\(mirror)/\(doi)") else { continue }
            logger.info("Checking Sci-Hub mirror: \(mirror)")

            guard let (data, resp) = await request(url, timeout: 15) else { continue }
            guard resp.statusCode == 200 else { continue }

            // If the response is already a PDF
            if looksLikePDF(data) { return data }

            let html = String(data: data, encoding: .utf8) ?? ""
            let pdfURL = scihubPDFLink(in: html)

            // Some mirrors (sci-hub.ru) intermittently serve a "проверка на
            // робота" captcha page instead of the article. Nothing to parse;
            // say so and move on rather than looking like the paper is absent.
            if pdfURL == nil, Self.isScihubCaptcha(html) {
                logger.info("Sci-Hub mirror \(mirror) served a captcha page")
                updateStatus("\(mirror) is asking for a captcha; trying next mirror...")
                captchaPages.append((mirror, url))
                continue
            }

            // Check alternative external links (like OpenAlex)
            if pdfURL == nil {
                let links = extractAllMatches(html: html, pattern: #"<a[^>]+href\s*=\s*["'](https?://[^"']+)["']"#)
                for link in links {
                    let lower = link.lowercased()
                    if lower.contains("sci-hub") || lower.contains("doi.org") { continue }
                    if lower.contains("pdf") || lower.contains("article") || lower.contains("openalex") {
                        logger.info("Checking alternative link from Sci-Hub: \(link)")
                        updateStatus("Checking alternative link...")
                        if let altURL = URL(string: link), let pdf = await fetchPDFData(from: altURL) {
                            return pdf
                        }
                    }
                }
            }

            if let pdfURL, let pdf = await downloadScihubPDF(pdfURL, mirror: mirror, page: url,
                                                             refused: &refusedPDFURLs) {
                return pdf
            }
        }

        // Every mirror failed and at least one only wanted a CAPTCHA. With a
        // screen to show it on, hand that one to the user.
        if interactive, let wall = captchaPages.first {
            updateStatus("Sci-Hub wants a CAPTCHA. Solve it in the window that opened...")
            guard let solved = await ChallengeWindow.solve(
                url: wall.url, site: "Sci-Hub",
                title: "Sci-Hub: solve the check and GTFA carries on",
                isSolved: { [self] in scihubPDFLink(in: $0) != nil || !Self.isScihubCaptcha($0) }) else {
                notFoundReason = notFoundReason ?? "Sci-Hub's CAPTCHA wasn't solved."
                return nil
            }
            if let link = scihubPDFLink(in: solved.html),
               let pdf = await downloadScihubPDF(link, mirror: wall.mirror, page: wall.url,
                                                 refused: &refusedPDFURLs) {
                return pdf
            }
            logger.info("Sci-Hub page after the CAPTCHA had no PDF link")
        }
        return nil
    }

    /// A Sci-Hub mirror page that is a robot check rather than an article.
    static func isScihubCaptcha(_ html: String) -> Bool {
        html.contains("проверка на робота") || html.lowercased().contains("captcha")
    }

    /// The PDF link on a Sci-Hub article page, as written in the page
    /// (possibly relative or protocol-relative), or nil.
    func scihubPDFLink(in html: String) -> String? {
        // iframe#pdf, embed[type=application/pdf], src-before-id iframe
        let patterns = [
            #"<iframe[^>]+id\s*=\s*["']pdf["'][^>]+src\s*=\s*["']([^"']+)["']"#,
            #"<embed[^>]+type\s*=\s*["']application/pdf["'][^>]+src\s*=\s*["']([^"']+)["']"#,
            #"<iframe[^>]+src\s*=\s*["']([^"']+)["'][^>]+id\s*=\s*["']pdf["']"#,
        ]
        for pattern in patterns {
            if let link = extractAttribute(html: html, pattern: pattern) { return link }
        }
        // Save links or .pdf links
        let hrefs = extractAllMatches(html: html, pattern: #"<a[^>]+href\s*=\s*["']([^"']+)["'][^>]*>"#)
        if let href = hrefs.first(where: { $0.hasSuffix(".pdf") }) { return href }
        // The "save" button: onclick="location.href='https:\/\/host\/x.pdf?download=true'"
        // (slashes arrive backslash-escaped inside the attribute).
        if let raw = extractAttribute(html: html, pattern: #"location\.href\s*=\s*['"]([^'"]+\.pdf[^'"]*)['"]"#) {
            return raw.replacingOccurrences(of: "\\/", with: "/")
        }
        return nil
    }

    /// Download the PDF a mirror page links to: a plain request with the
    /// mirror page as Referer, then one try through the browser engine.
    private func downloadScihubPDF(_ link: String, mirror: String, page: URL,
                                   refused refusedPDFURLs: inout Set<String>) async -> Data? {
        var resolved = link
        if resolved.hasPrefix("//") {
            resolved = "https:" + resolved
        } else if resolved.hasPrefix("/") {
            resolved = mirror + resolved
        }
        // Strip the viewer fragment (#view=FitH); it is not part of the resource.
        if let hash = resolved.firstIndex(of: "#") { resolved = String(resolved[..<hash]) }

        if refusedPDFURLs.contains(resolved) {
            logger.info("Skipping \(mirror): it points at a PDF URL the host already refused")
            return nil
        }
        guard let pdfURL = URL(string: resolved) else { return nil }

        updateStatus("Found on Sci-Hub (\(mirror))...")
        let referer = ["Referer": page.absoluteString]
        if let pdf = await fetchPDFData(from: pdfURL, headers: referer) {
            return pdf
        }

        // The host challenged the plain request even with a Referer.
        // A real WebKit engine passes Cloudflare's non-interactive
        // managed challenge on its own; give it one try per URL.
        logger.warning("Sci-Hub PDF host refused \(resolved) from \(mirror); retrying via browser engine")
        updateStatus("PDF host challenged the download; retrying through the browser engine...")
        if let pdf = await web.fetchPDF(from: pdfURL, timeout: 30), looksLikePDF(pdf) {
            return pdf
        }

        refusedPDFURLs.insert(resolved)
        updateStatus("Sci-Hub's PDF host refused the download (\(mirror)); trying next mirror...")
        return nil
    }

    // MARK: - Publisher Direct

    private func tryPublisherDirect(doi: String) async -> Data? {
        var patterns: [String] = []
        let lower = doi.lowercased()

        if lower.contains("pnas") {
            patterns.append("https://www.pnas.org/doi/pdf/\(doi)")
        }
        if doi.contains("10.1029") {
            patterns.append("https://agupubs.onlinelibrary.wiley.com/doi/pdfdirect/\(doi)")
            patterns.append("https://agupubs.onlinelibrary.wiley.com/doi/pdf/\(doi)")
        }
        if lower.contains("wiley") || doi.contains("10.1002") {
            patterns.append("https://onlinelibrary.wiley.com/doi/pdfdirect/\(doi)")
        }

        for urlStr in patterns {
            guard let url = URL(string: urlStr) else { continue }
            logger.info("Checking Direct: \(urlStr)")
            if let pdf = await fetchPDFData(from: url) {
                return pdf
            }
        }
        return nil
    }

    // MARK: - Landing Page Scrape

    private func formatPII(_ pii: String) -> String {
        guard pii.count == 17, pii.hasPrefix("S") else { return pii }
        let s = Array(pii)
        return "\(s[0...4].map(String.init).joined())-\(s[5...8].map(String.init).joined())(\(s[9...10].map(String.init).joined()))\(s[11...15].map(String.init).joined())-\(s[16])"
    }

    private func tryLandingPageScrape(doi: String) async -> Data? {
        guard let doiURL = URL(string: "https://doi.org/\(doi)") else { return nil }
        logger.info("Resolving DOI for scrape: \(doiURL)")

        guard let (data, resp) = await request(doiURL, timeout: 15) else { return nil }

        // If DOI resolved directly to a PDF
        if resp.statusCode == 200 && isPDF(resp) { return data }

        guard resp.statusCode == 200 else { return nil }

        let html = String(data: data, encoding: .utf8) ?? ""

        // Check for meta refresh redirect
        if let refreshContent = extractAttribute(html: html, pattern: #"<meta[^>]+http-equiv\s*=\s*["']refresh["'][^>]+content\s*=\s*["']([^"']+)["']"#) {
            if let redirectURL = extractMetaRefreshURL(content: refreshContent, baseURL: resp.url ?? doiURL) {
                // Check for Elsevier/Cell PII pattern
                if let piiMatch = extractAttribute(html: redirectURL.absoluteString, pattern: #"/pii/(S[0-9A-Z]{16})"#) {
                    let formatted = formatPII(piiMatch)
                    if let baseMatch = extractAttribute(html: redirectURL.absoluteString, pattern: #"(https://[^/]+/[^/]+)/retrieve"#) {
                        let pdfGuess = "\(baseMatch)/pdf/\(formatted).pdf"
                        logger.info("Guessing Elsevier/Cell PDF: \(pdfGuess)")
                        if let pdfURL = URL(string: pdfGuess), let pdf = await fetchPDFData(from: pdfURL) {
                            return pdf
                        }
                    }
                }

                // Follow the redirect
                if let (rData, rResp) = await request(redirectURL, timeout: 15) {
                    if rResp.statusCode == 200 && isPDF(rResp) { return rData }
                    // Parse this page for citation_pdf_url
                    let rHTML = String(data: rData, encoding: .utf8) ?? ""
                    if let pdf = await fetchCitationPDF(html: rHTML) { return pdf }
                }
            }
        }

        // Look for citation_pdf_url meta tag
        if let pdf = await fetchCitationPDF(html: html) { return pdf }

        return nil
    }

    // MARK: - Article URL (no DOI in the link)

    /// Read a publisher article page directly, returning whatever it yields: the
    /// PDF itself (via `citation_pdf_url`) and/or the canonical DOI, so the
    /// caller can fall back to the normal DOI chain. Tries plain HTTP first and
    /// escalates to the browser engine for pages that render their meta tags in
    /// JavaScript or block non-browser clients.
    private func articlePage(_ url: URL) async -> (pdf: Data?, doi: String?)? {
        var html: String?

        if let (data, resp) = await request(url, timeout: 15) {
            // The link was a direct PDF all along.
            if resp.statusCode == 200 && isPDF(resp) && looksLikePDF(data) { return (data, nil) }
            if resp.statusCode == 200 { html = String(data: data, encoding: .utf8) }
        }

        if html == nil || Self.doiFromHTML(html!) == nil {
            updateStatus("Rendering the article page in the browser engine...")
            if let rendered = await web.fetchRenderedHTML(from: url) { html = rendered }
        }

        guard let html else { return nil }
        return (await fetchCitationPDF(html: html), Self.doiFromHTML(html))
    }

    /// Pull the canonical DOI out of an article page: the Highwire
    /// `citation_doi` meta tag, the Dublin Core equivalent, or any doi.org link
    /// in the markup.
    static func doiFromHTML(_ html: String) -> String? {
        let patterns = [
            #"<meta[^>]+(?:name|property)\s*=\s*["'](?:citation_doi|dc\.identifier|DC\.Identifier|prism\.doi)["'][^>]+content\s*=\s*["']([^"']+)["']"#,
            #"<meta[^>]+content\s*=\s*["']([^"']+)["'][^>]+(?:name|property)\s*=\s*["'](?:citation_doi|dc\.identifier|DC\.Identifier|prism\.doi)["']"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  match.numberOfRanges > 1,
                  let r = Range(match.range(at: 1), in: html) else { continue }
            let candidate = normalizeDOI(String(html[r]))
            if looksLikeDOI(candidate) { return candidate }
        }

        // No metadata: fall back to DOI links in the markup, but only when the
        // page names exactly one paper. A news story, blog post or Wikipedia
        // article links the papers it CITES, and taking the first of those
        // would save somebody else's paper in place of the page asked for.
        guard let loose = try? NSRegularExpression(
            pattern: #"(?:doi\.org/|\"doi\"\s*:\s*\")(10\.\d{4,9}/[^\s"'<>]+)"#, options: [.caseInsensitive])
        else { return nil }
        let found = Set(loose.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { m -> String? in
            guard let r = Range(m.range(at: 1), in: html) else { return nil }
            let candidate = normalizeDOI(String(html[r]))
            return looksLikeDOI(candidate) ? candidate.lowercased() : nil
        })
        return found.count == 1 ? found.first : nil
    }

    /// DOIs reconstructed from publishers whose article URLs encode the DOI
    /// without saying so. Guesses only — always confirm with `doiExists`.
    static func doiCandidates(from url: URL) -> [String] {
        let host = url.host?.lowercased() ?? ""
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }

        // https://www.nature.com/articles/s41467-021-24241-2 -> 10.1038/s41467-021-24241-2
        if host.hasSuffix("nature.com"), parts.first == "articles", parts.count >= 2 {
            return ["10.1038/\(parts[1])"]
        }

        // https://acp.copernicus.org/articles/21/14507/2021/ -> 10.5194/acp-21-14507-2021
        // (journal code is the host's first label; volume/page/year the path.)
        if host.hasSuffix("copernicus.org"), parts.first == "articles", parts.count >= 4,
           let journal = host.split(separator: ".").first {
            return ["10.5194/\(journal)-\(parts[1])-\(parts[2])-\(parts[3])"]
        }

        return []
    }

    /// Cheap existence check so a reconstructed DOI is never used blind.
    private func doiExists(_ doi: String) async -> Bool {
        guard let encoded = doi.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.crossref.org/works/\(encoded)/agency"),
              let (_, resp) = await request(url, headers: ["User-Agent": "GTFA/1.0 (mailto:gtfa_app@example.com)"], timeout: 10)
        else { return false }
        return resp.statusCode == 200
    }

    /// True if the string is a bare DOI rather than a URL or free text.
    static func looksLikeDOI(_ s: String) -> Bool {
        s.range(of: #"^10\.\d{4,9}/\S+$"#, options: .regularExpression) != nil
    }

    /// An http(s) URL the user pasted in place of a DOI, if that's what it is.
    static func articleURL(from s: String) -> URL? {
        guard let url = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    /// Fallback filename for a PDF found from a URL with no DOI attached:
    /// the last meaningful path components, e.g.
    /// https://acp.copernicus.org/articles/21/14507/2021/ -> articles_21_14507_2021.pdf
    static func filename(for url: URL) -> String {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        let stem = parts.suffix(4).joined(separator: "_")
        return (stem.isEmpty ? (url.host ?? "article") : stem) + ".pdf"
    }

    private func extractMetaRefreshURL(content: String, baseURL: URL) -> URL? {
        guard let match = extractAttribute(html: content, pattern: #"url\s*=\s*['"]?([^'";\s]+)"#) else { return nil }
        var urlString = match

        // Handle Redirect parameter
        if urlString.contains("Redirect="), let components = URLComponents(string: urlString),
           let redirect = components.queryItems?.first(where: { $0.name == "Redirect" })?.value {
            urlString = redirect
        }

        // Handle relative URLs
        if urlString.hasPrefix("/") {
            guard let scheme = baseURL.scheme, let host = baseURL.host else { return nil }
            urlString = "\(scheme)://\(host)\(urlString)"
        }

        return URL(string: urlString)
    }

    private func fetchCitationPDF(html: String) async -> Data? {
        guard let pdfURLStr = extractAttribute(html: html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#) else { return nil }
        updateStatus("Found PDF meta tag...")
        guard let pdfURL = URL(string: pdfURLStr) else { return nil }
        return await fetchPDFData(from: pdfURL)
    }

    // MARK: - Unpaywall

    private func tryUnpaywall(doi: String) async -> Data? {
        let email = "gtfa_app@example.com"
        guard let url = URL(string: "https://api.unpaywall.org/v2/\(doi)?email=\(email)") else { return nil }

        let headers = ["User-Agent": "GTFA/1.0 (mailto:\(email))"]
        guard let (data, resp) = await request(url, headers: headers, timeout: 10) else { return nil }
        guard resp.statusCode == 200 else { return nil }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        // Try best_oa_location first
        if let isOA = json["is_oa"] as? Bool, isOA,
           let best = json["best_oa_location"] as? [String: Any],
           let pdfStr = best["url_for_pdf"] as? String,
           let pdfURL = URL(string: pdfStr) {
            updateStatus("Found best OA location...")
            if let pdf = await fetchPDFData(from: pdfURL) { return pdf }
        }

        // Try secondary locations
        if let locations = json["oa_locations"] as? [[String: Any]] {
            for loc in locations {
                if let pdfStr = loc["url_for_pdf"] as? String, let pdfURL = URL(string: pdfStr) {
                    updateStatus("Checking secondary OA location...")
                    if let pdf = await fetchPDFData(from: pdfURL) { return pdf }
                }
            }
        }

        return nil
    }

    // MARK: - PMC

    private func tryPMC(doi: String) async -> Data? {
        let apiHeaders = ["User-Agent": "GTFA/1.0 (mailto:gtfa_app@example.com)"]
        guard let idURL = URL(string: "https://www.ncbi.nlm.nih.gov/pmc/utils/idconv/v1.0/?tool=gtfa&email=gtfa@example.com&ids=\(doi)&format=json") else { return nil }

        guard let (data, resp) = await request(idURL, headers: apiHeaders, timeout: 10) else { return nil }
        guard resp.statusCode == 200 else { return nil }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let records = json["records"] as? [[String: Any]] else { return nil }

        var pmcid: String?
        for record in records {
            if let id = record["pmcid"] as? String {
                pmcid = id
                break
            }
        }
        guard let pmcid else { return nil }

        updateStatus("Found PMCID: \(pmcid)")
        guard let pmcURL = URL(string: "https://pmc.ncbi.nlm.nih.gov/articles/\(pmcid)/") else { return nil }

        guard let (pmcData, pmcResp) = await request(pmcURL, headers: apiHeaders, timeout: 15) else { return nil }
        guard pmcResp.statusCode == 200 else { return nil }

        let html = String(data: pmcData, encoding: .utf8) ?? ""

        // Try citation_pdf_url meta tag
        var pdfURLStr = extractAttribute(html: html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#)

        // Try .pdf links
        if pdfURLStr == nil {
            let hrefs = extractAllMatches(html: html, pattern: #"<a[^>]+href\s*=\s*["']([^"']+\.pdf)["']"#)
            if let first = hrefs.first {
                pdfURLStr = first.hasPrefix("/") ? "https://pmc.ncbi.nlm.nih.gov\(first)" : first
            }
        }

        if let pdfURLStr, let pdfURL = URL(string: pdfURLStr) {
            updateStatus("Downloading from PMC...")
            if let pdf = await fetchPDFData(from: pdfURL, timeout: 30) { return pdf }
        }

        return nil
    }

    // MARK: - Web Search

    private func tryWebSearch(query: String) async -> Data? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://www.google.com/search?q=\(encoded)&num=10") else { return nil }

        let headers = [
            "User-Agent": userAgent,
            "Accept": "text/html,application/xhtml+xml",
            "Accept-Language": "en-US,en;q=0.9",
        ]

        guard let (data, resp) = await request(searchURL, headers: headers, timeout: 15) else { return nil }
        guard resp.statusCode == 200 else { return nil }

        let html = String(data: data, encoding: .utf8) ?? ""

        // Google wraps links as /url?q=ACTUAL_URL&...
        let resultURLs = extractAllMatches(html: html, pattern: #"/url\?q=(https?://[^&"]+)"#)

        for rawURL in resultURLs {
            let decoded = rawURL.removingPercentEncoding ?? rawURL
            let lower = decoded.lowercased()
            guard lower.contains("pdf") || lower.hasSuffix(".pdf") else { continue }
            // Skip google domains
            if lower.contains("google.com") || lower.contains("google.co") { continue }

            logger.info("Checking search result: \(decoded)")
            updateStatus("Checking web result...")

            if let url = URL(string: decoded), let pdf = await fetchPDFData(from: url, timeout: 15) {
                return pdf
            }
        }

        return nil
    }

    // MARK: - Title Lookup

    private func getTitleFromDOI(doi: String) async -> String? {
        guard let url = URL(string: "https://api.crossref.org/works/\(doi)") else { return nil }
        let headers = ["User-Agent": "GTFA/1.0 (mailto:gtfa_app@example.com)"]
        guard let (data, resp) = await request(url, headers: headers, timeout: 10) else { return nil }
        guard resp.statusCode == 200 else { return nil }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              let titles = message["title"] as? [String],
              let title = titles.first else { return nil }
        return title
    }

    // MARK: - OpenAlex

    private func tryOpenAlex(doi: String) async -> Data? {
        guard let url = URL(string: "https://api.openalex.org/works/https://doi.org/\(doi)") else { return nil }
        let headers = ["User-Agent": "GTFA/1.0 (mailto:gtfa_app@example.com)"]
        guard let (data, resp) = await request(url, headers: headers, timeout: 10), resp.statusCode == 200 else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        // Gather every PDF URL OpenAlex knows about, best first.
        var pdfURLs: [String] = []
        if let best = json["best_oa_location"] as? [String: Any], let u = best["pdf_url"] as? String { pdfURLs.append(u) }
        if let prim = json["primary_location"] as? [String: Any], let u = prim["pdf_url"] as? String { pdfURLs.append(u) }
        if let locs = json["locations"] as? [[String: Any]] {
            for l in locs { if let u = l["pdf_url"] as? String { pdfURLs.append(u) } }
        }
        for str in pdfURLs {
            guard let u = URL(string: str) else { continue }
            updateStatus("Checking OpenAlex location...")
            if let pdf = await fetchPDFData(from: u) { return pdf }
        }
        return nil
    }

    // MARK: - Browser engine tier

    /// Retrieve through a real WebKit engine. This is what gets past science.org's
    /// bot 403s and PMC's JavaScript "Preparing to download…" proof-of-work gate.
    private func tryBrowserSources(doi: String) async -> Data? {
        // 0. SSRN, which needs its own path (see trySSRN).
        if let pdf = await trySSRN(doi: doi) { return pdf }

        // 1. Known publisher PDF endpoints that block plain clients.
        for str in publisherPDFCandidates(doi: doi) {
            guard let url = URL(string: str) else { continue }
            updateStatus("Opening publisher in browser engine...")
            if let pdf = await web.fetchPDF(from: url), looksLikePDF(pdf) { return pdf }
        }

        // 2. PMC via browser (solves the proof-of-work challenge).
        if let pmcid = await getPMCID(doi: doi), let pdfURL = await pmcPDFURL(pmcid: pmcid) {
            updateStatus("Downloading from PMC via browser engine...")
            if let pdf = await web.fetchPDF(from: pdfURL), looksLikePDF(pdf) { return pdf }
        }

        // 3. Render the DOI landing page and pull citation_pdf_url from the live
        //    DOM, then download that PDF through the engine too.
        if let doiURL = URL(string: "https://doi.org/\(doi)") {
            updateStatus("Rendering landing page in browser engine...")
            if let html = await web.fetchRenderedHTML(from: doiURL) {
                if Self.isChallengePage(html), notFoundReason == nil {
                    notFoundReason = "The publisher's site is behind an interactive Cloudflare "
                        + "check that no automated browser can pass. Open it yourself: "
                        + doiURL.absoluteString
                }
                if let pdfStr = extractAttribute(html: html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#),
                   let pdfURL = URL(string: pdfStr) {
                    updateStatus("Found PDF link; downloading via browser engine...")
                    if let pdf = await web.fetchPDF(from: pdfURL), looksLikePDF(pdf) { return pdf }
                }
            }
        }
        return nil
    }

    /// A Cloudflare (or similar) interactive challenge page rather than the
    /// article. These "load" successfully and contain no article markup, so
    /// without this check they read as an ordinary empty page.
    static func isChallengePage(_ html: String) -> Bool {
        let markers = ["Just a moment...", "cf-browser-verification", "cf_chl_opt",
                       "Enable JavaScript and cookies to continue", "Checking your browser",
                       // Akamai Bot Manager (nature.com, Springer): what a
                       // non-browser, or the Wayback crawler, gets instead.
                       "<title>Client Challenge</title>"]
        return markers.contains { html.contains($0) }
    }

    /// For a preprint DOI, the journal DOI of the same paper — or nil if this
    /// isn't a preprint, or no published twin can be found.
    ///
    /// Crossref does define a `relation.is-preprint-of` field, and SSRN records
    /// simply don't populate it (10.2139/ssrn.5142235 returns `relation: {}`),
    /// so the link has to be recovered by matching titles: ask Crossref for the
    /// bibliographic query and take the first `journal-article` whose title is
    /// the same paper. Title comparison ignores case, punctuation and spacing —
    /// the preprint is titled in Headline Case and the journal version in
    /// sentence case, and nothing else about them differs.
    private func publishedVersion(of doi: String) async -> String? {
        guard let work = await crossrefWork(doi) else { return nil }
        guard (work["type"] as? String) == "posted-content" else { return nil }
        // Free hit when the publisher did populate the relation.
        if let relation = work["relation"] as? [String: Any],
           let preprintOf = relation["is-preprint-of"] as? [[String: Any]],
           let id = preprintOf.first?["id"] as? String, Self.looksLikeDOI(id) {
            return id
        }
        guard let title = (work["title"] as? [String])?.first else { return nil }

        updateStatus("Preprint — looking for the published version...")
        var comps = URLComponents(string: "https://api.crossref.org/works")!
        comps.queryItems = [
            URLQueryItem(name: "query.bibliographic", value: title),
            URLQueryItem(name: "rows", value: "5"),
        ]
        guard let url = comps.url,
              let (data, _) = await request(url, headers: ["User-Agent": "GTFA/1.0 (mailto:gtfa_app@example.com)"]),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = (json["message"] as? [String: Any])?["items"] as? [[String: Any]]
        else { return nil }

        let wanted = Self.titleKey(title)
        for item in items {
            guard (item["type"] as? String) == "journal-article",
                  let found = (item["title"] as? [String])?.first,
                  Self.titleKey(found) == wanted,
                  let twin = item["DOI"] as? String, twin.lowercased() != doi.lowercased()
            else { continue }
            return twin
        }
        return nil
    }

    func crossrefWork(_ doi: String) async -> [String: Any]? {
        guard let encoded = doi.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.crossref.org/works/\(encoded)"),
              let (data, response) = await request(url, headers: ["User-Agent": "GTFA/1.0 (mailto:gtfa_app@example.com)"]),
              response.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["message"] as? [String: Any]
    }

    /// A title reduced to comparable form: lowercase, letters and digits only.
    static func titleKey(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// SSRN preprints (DOI prefix 10.2139), which no other tier can reach.
    ///
    /// Every metadata source agrees these are open access and then hands back
    /// nothing to open: for 10.2139/ssrn.5142235, Crossref carries no `link`
    /// entries at all, and Unpaywall and OpenAlex both report `is_oa: true`
    /// with the doi.org landing page as the only location and `pdf_url: null`.
    /// So the Unpaywall/OpenAlex tiers "succeed" at finding a record and still
    /// come away with no file, and the run ends in "Article not found" for a
    /// paper that is free to anyone with a browser.
    ///
    /// SSRN also answers every plain HTTP client with a Cloudflare 403 —
    /// abstract page and Delivery.cfm alike — which is why this belongs in the
    /// browser tier: render the abstract page (earning the clearance cookie in
    /// the shared WKWebsiteDataStore), take the real Delivery.cfm link out of
    /// the live DOM, and download it through the same engine.
    private func trySSRN(doi: String) async -> Data? {
        guard doi.lowercased().hasPrefix("10.2139/") else { return nil }
        // Suffix is "ssrn.5142235" — the number is SSRN's abstract id.
        let suffix = doi.split(separator: "/").dropFirst().joined(separator: "/")
        let id = suffix.lowercased().replacingOccurrences(of: "ssrn.", with: "")
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }

        updateStatus("SSRN paper — opening the abstract page in the browser engine...")
        guard let abstract = URL(string: "https://papers.ssrn.com/sol3/papers.cfm?abstract_id=\(id)"),
              let html = await web.fetchRenderedHTML(from: abstract) else { return nil }

        // Measured 2026-08-07: SSRN answers the engine with Cloudflare's "Just
        // a moment..." interstitial and never clears it — 90s of polling, the
        // same 27KB challenge page every time. Same class of wall as
        // science.org. Nothing below can work, so record why and stop.
        if Self.isChallengePage(html) {
            notFoundReason = "SSRN is behind an interactive Cloudflare check that no automated "
                + "browser can pass. Open it yourself and click Download This Paper: "
                + abstract.absoluteString
            return nil
        }

        var candidates: [String] = []
        if let meta = extractAttribute(
            html: html,
            pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#) {
            candidates.append(meta)
        }
        // "Download This Paper" and the PDF viewer both point at Delivery.cfm.
        candidates.append(contentsOf: extractAllMatches(
            html: html, pattern: #"(?:href|content)\s*=\s*["']([^"']*Delivery\.cfm[^"']*)["']"#))
        // Last resort: the canonical shape of that link, built from the id.
        candidates.append("https://papers.ssrn.com/sol3/Delivery.cfm/\(id).pdf?abstractid=\(id)&mirid=1")

        var seen = Set<String>()
        for candidate in candidates {
            let cleaned = candidate.replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: cleaned, relativeTo: abstract)?.absoluteURL,
                  seen.insert(url.absoluteString).inserted else { continue }
            updateStatus("Downloading from SSRN via browser engine...")
            if let pdf = await web.fetchPDF(from: url), looksLikePDF(pdf) { return pdf }
        }
        return nil
    }

    /// Known direct-PDF URL patterns for publishers that 403 plain HTTP clients
    /// but serve a real browser fine.
    func publisherPDFCandidates(doi: String) -> [String] {
        var out: [String] = []
        if doi.hasPrefix("10.1126") {            // AAAS / Science, Science Advances
            out.append("https://www.science.org/doi/pdf/\(doi)?download=true")
        }
        if doi.hasPrefix("10.1073") {            // PNAS
            out.append("https://www.pnas.org/doi/pdf/\(doi)?download=true")
        }
        if doi.hasPrefix("10.1002") || doi.hasPrefix("10.1029") { // Wiley / AGU
            out.append("https://onlinelibrary.wiley.com/doi/pdfdirect/\(doi)?download=true")
        }
        if doi.hasPrefix("10.1021") {            // ACS
            out.append("https://pubs.acs.org/doi/pdf/\(doi)")
        }
        return out
    }

    private func getPMCID(doi: String) async -> String? {
        let headers = ["User-Agent": "GTFA/1.0 (mailto:gtfa_app@example.com)"]
        // Current NCBI ID-converter endpoint.
        guard let url = URL(string: "https://pmc.ncbi.nlm.nih.gov/tools/idconv/api/v1/articles/?tool=gtfa&email=gtfa@example.com&ids=\(doi)&format=json"),
              let (data, resp) = await request(url, headers: headers, timeout: 10), resp.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let records = json["records"] as? [[String: Any]] else { return nil }
        for record in records {
            if let id = record["pmcid"] as? String { return id }
        }
        return nil
    }

    private func pmcPDFURL(pmcid: String) async -> URL? {
        let headers = ["User-Agent": userAgent]
        guard let page = URL(string: "https://pmc.ncbi.nlm.nih.gov/articles/\(pmcid)/"),
              let (data, resp) = await request(page, headers: headers, timeout: 15), resp.statusCode == 200 else {
            return URL(string: "https://pmc.ncbi.nlm.nih.gov/articles/\(pmcid)/pdf/")
        }
        let html = String(data: data, encoding: .utf8) ?? ""
        if let s = extractAttribute(html: html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#),
           let u = URL(string: s) {
            return u
        }
        return URL(string: "https://pmc.ncbi.nlm.nih.gov/articles/\(pmcid)/pdf/")
    }

    // MARK: - DOI normalization

    /// Accept whatever the user pastes: a bare DOI, a `doi:` prefix, a doi.org
    /// URL, or a full publisher article URL with tracking query parameters
    /// (e.g. https://www.science.org/doi/10.1126/sciadv.adx3012?adobe_mc=...).
    /// We locate the DOI pattern anywhere in the string and strip trailing
    /// query/fragment/URL cruft.
    static func normalizeDOI(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Pull the DOI out of anything containing one (a URL, a citation, etc.).
        // DOIs are "10." followed by a registrant and a suffix.
        if let regex = try? NSRegularExpression(pattern: #"10\.\d{4,9}/[^\s"'<>]+"#),
           let match = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let r = Range(match.range, in: s) {
            s = String(s[r])
        }

        // Drop a URL query string or fragment that rode along with the DOI.
        if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
        if let h = s.firstIndex(of: "#") { s = String(s[..<h]) }

        // Trim stray trailing punctuation from copy/paste.
        while let last = s.last, ".,;)]".contains(last) { s.removeLast() }

        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
