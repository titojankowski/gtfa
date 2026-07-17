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

    private let scihubMirrors = [
        "https://sci-hub.se",
        "https://sci-hub.st",
        "https://sci-hub.ru",
        "https://sci-hub.ee",
        "https://sci-hub.ren",
    ]

    private let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"

    private let web = WebViewFetcher()

    private var session: URLSession {
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }

    func fetchPDF(doi: String) async -> (Data, String)? {
        isLoading = true
        defer { isLoading = false }

        let doi = Self.normalizeDOI(doi)
        let filename = doi.replacingOccurrences(of: "/", with: "_") + ".pdf"

        updateStatus("Searching for DOI: \(doi)")

        // 1. Sci-Hub
        updateStatus("Checking Sci-Hub...")
        if let pdf = await trySciHub(doi: doi) {
            updateStatus("Found on Sci-Hub! Downloading...")
            return (pdf, filename)
        }

        // 2. Publisher Direct
        updateStatus("Sci-Hub failed. Checking Publisher Direct...")
        if let pdf = await tryPublisherDirect(doi: doi) {
            updateStatus("Found via Publisher Direct! Downloading...")
            return (pdf, filename)
        }

        // 3. Landing Page Scrape
        updateStatus("Publisher Direct failed. Scanning landing page...")
        if let pdf = await tryLandingPageScrape(doi: doi) {
            updateStatus("Found PDF link on landing page! Downloading...")
            return (pdf, filename)
        }

        // 4. Unpaywall
        updateStatus("Landing page scan failed. Checking Unpaywall...")
        if let pdf = await tryUnpaywall(doi: doi) {
            updateStatus("Found via Unpaywall! Downloading...")
            return (pdf, filename)
        }

        // 5. PMC
        updateStatus("Unpaywall failed. Checking PubMed Central...")
        if let pdf = await tryPMC(doi: doi) {
            updateStatus("Found on PMC! Downloading...")
            return (pdf, filename)
        }

        // 6. OpenAlex (often has direct PDF links Unpaywall lacks)
        updateStatus("PMC failed. Checking OpenAlex...")
        if let pdf = await tryOpenAlex(doi: doi) {
            updateStatus("Found via OpenAlex! Downloading...")
            return (pdf, filename)
        }

        // 7. Browser engine — defeats bot blocks (science.org 403) and JS
        //    challenges (PMC proof-of-work) that plain HTTP clients can't pass.
        updateStatus("Trying browser engine (this can take a moment)...")
        if let pdf = await tryBrowserSources(doi: doi) {
            updateStatus("Found via browser engine! Downloading...")
            return (pdf, filename)
        }

        // 8. Web Search (DOI)
        updateStatus("Searching web for open versions...")
        if let pdf = await tryWebSearch(query: "\"\(doi)\" filetype:pdf") {
            updateStatus("Found PDF via web search! Downloading...")
            return (pdf, filename)
        }

        // 7. Web Search (Title)
        updateStatus("Web search (DOI) failed. Searching by title...")
        if let title = await getTitleFromDOI(doi: doi) {
            updateStatus("Title found: \(String(title.prefix(30)))...")
            if let pdf = await tryWebSearch(query: "\"\(title)\" filetype:pdf") {
                updateStatus("Found PDF via title search! Downloading...")
                return (pdf, filename)
            }
        }

        return nil
    }

    // MARK: - Status

    private func updateStatus(_ msg: String) {
        status = msg
        onStatus?(msg)
        logger.info("\(msg)")
    }

    // MARK: - HTTP Helpers

    private func request(_ url: URL, headers: [String: String] = [:], timeout: TimeInterval = 20) async -> (Data, HTTPURLResponse)? {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return nil }
            return (data, http)
        } catch {
            logger.warning("Request failed for \(url): \(error)")
            return nil
        }
    }

    private func isPDF(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("application/pdf") == true
    }

    private func fetchPDFData(from url: URL, timeout: TimeInterval = 25) async -> Data? {
        guard let (data, resp) = await request(url, timeout: timeout) else { return nil }
        guard resp.statusCode == 200 else { return nil }
        // Trust the bytes, not the header: some servers mislabel a real PDF, and
        // others return an HTML "access denied"/challenge page with a PDF
        // Content-Type. The %PDF magic number is authoritative.
        return looksLikePDF(data) ? data : nil
    }

    /// True if the data really is a PDF (starts with the %PDF- signature within
    /// the first bytes, allowing for a small amount of leading whitespace/BOM).
    private func looksLikePDF(_ data: Data) -> Bool {
        guard data.count > 1024 else { return false }
        let head = data.prefix(1024)
        guard let sig = "%PDF-".data(using: .ascii) else { return false }
        return head.range(of: sig) != nil
    }

    // MARK: - HTML Parsing Helpers

    private func extractAttribute(html: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        let range = NSRange(html.startIndex..., in: html)
        guard let match = regex.firstMatch(in: html, range: range), match.numberOfRanges > 1 else { return nil }
        guard let capRange = Range(match.range(at: 1), in: html) else { return nil }
        return String(html[capRange])
    }

    private func extractAllMatches(html: String, pattern: String, group: Int = 1) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(html.startIndex..., in: html)
        return regex.matches(in: html, range: range).compactMap { match in
            guard match.numberOfRanges > group, let r = Range(match.range(at: group), in: html) else { return nil }
            return String(html[r])
        }
    }

    // MARK: - Sci-Hub

    private func trySciHub(doi: String) async -> Data? {
        for mirror in scihubMirrors {
            guard let url = URL(string: "\(mirror)/\(doi)") else { continue }
            logger.info("Checking Sci-Hub mirror: \(mirror)")

            guard let (data, resp) = await request(url, timeout: 15) else { continue }
            guard resp.statusCode == 200 else { continue }

            // If the response is already a PDF
            if isPDF(resp) { return data }

            let html = String(data: data, encoding: .utf8) ?? ""

            // Look for iframe#pdf or embed[type=application/pdf]
            var pdfURL: String? = extractAttribute(html: html, pattern: #"<iframe[^>]+id\s*=\s*["']pdf["'][^>]+src\s*=\s*["']([^"']+)["']"#)

            if pdfURL == nil {
                pdfURL = extractAttribute(html: html, pattern: #"<embed[^>]+type\s*=\s*["']application/pdf["'][^>]+src\s*=\s*["']([^"']+)["']"#)
            }

            // Also try src before id in iframe
            if pdfURL == nil {
                pdfURL = extractAttribute(html: html, pattern: #"<iframe[^>]+src\s*=\s*["']([^"']+)["'][^>]+id\s*=\s*["']pdf["']"#)
            }

            // Look for save links or .pdf links
            if pdfURL == nil {
                let hrefs = extractAllMatches(html: html, pattern: #"<a[^>]+href\s*=\s*["']([^"']+)["'][^>]*>"#)
                for href in hrefs {
                    if href.hasSuffix(".pdf") {
                        pdfURL = href
                        break
                    }
                }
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

            if var resolved = pdfURL {
                if resolved.hasPrefix("//") {
                    resolved = "https:" + resolved
                } else if resolved.hasPrefix("/") {
                    resolved = mirror + resolved
                }
                updateStatus("Found on Sci-Hub (\(mirror))...")
                if let pdfURL = URL(string: resolved), let pdf = await fetchPDFData(from: pdfURL) {
                    return pdf
                }
            }
        }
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
            if let html = await web.fetchRenderedHTML(from: doiURL),
               let pdfStr = extractAttribute(html: html, pattern: #"<meta[^>]+name\s*=\s*["']citation_pdf_url["'][^>]+content\s*=\s*["']([^"']+)["']"#),
               let pdfURL = URL(string: pdfStr) {
                updateStatus("Found PDF link; downloading via browser engine...")
                if let pdf = await web.fetchPDF(from: pdfURL), looksLikePDF(pdf) { return pdf }
            }
        }
        return nil
    }

    /// Known direct-PDF URL patterns for publishers that 403 plain HTTP clients
    /// but serve a real browser fine.
    private func publisherPDFCandidates(doi: String) -> [String] {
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
