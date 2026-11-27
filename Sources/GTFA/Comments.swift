import AppKit
import PDFKit

/// Reader comments, appended to the article PDF as extra pages.
///
/// New York Times only, for now. Its own comment panel reads them from
/// `www.nytimes.com/svc/community/V3/requestHandler`, which needs no key or
/// login and answers plain clients (the public Community API that needed a
/// key is retired). Measured 2026-11-26: `cmd=GetCommentsAll&sort=reader`
/// returns top-level comments by most recommended, up to `limit=100` per call,
/// paged by `offset`; each carries its first three replies inline. Articles
/// with comments closed or never opened answer `totalCommentsFound: 0`, which
/// many newer pieces do.
extension ArticleFetcher {
    struct Comment {
        let name: String
        let location: String
        let date: Date?
        let recommendations: Int
        let pick: Bool
        let body: String
        let replyCount: Int
        let replies: [Comment]
    }

    struct CommentThread {
        let articleURL: URL
        let total: Int
        let topLevelTotal: Int
        let comments: [Comment]
        /// Site as shown in "+ 12 more replies on <site>".
        var site: String = ""
        /// What the site calls an editor-highlighted comment.
        var pickLabel: String = "Editor's pick"
        /// "recommended", "likes", "points": follows the like count.
        var likeWord: String = "likes"
        var sortNote: String = "most liked first"
        var heading: String = "Reader comments"
    }

    /// Comments for whatever the input links to, from the first provider
    /// that recognizes it. nil when no provider does or the thread is empty.
    func comments(for input: String, limit: Int) async -> CommentThread? {
        var thread: CommentThread?
        if let article = Self.nytArticleURL(in: input) {
            updateStatus("Getting reader comments...")
            thread = await nytComments(for: article, limit: limit)
        } else if let (site, article) = Self.commentSiteArticle(in: input) {
            updateStatus("Getting reader comments...")
            thread = await siteComments(site, article: article, limit: limit)
        } else if let id = Self.hnItemID(in: input) {
            updateStatus("Getting the Hacker News thread...")
            thread = await hnComments(storyID: id, limit: limit)
        } else if let page = Self.articleURL(from: input), !Self.isArchiveURL(page) {
            // A site with no comment provider of its own: the Hacker News
            // discussion of that link, when there is one, is the next best.
            updateStatus("Looking for a Hacker News discussion of that link...")
            guard let id = await hnStoryID(discussing: page) else {
                updateStatus("No comments found for that link.")
                return nil
            }
            thread = await hnComments(storyID: id, limit: limit)
        } else {
            return nil // DOI or archive link with no known site inside
        }
        if thread == nil { updateStatus("No reader comments on that article.") }
        return thread
    }

    /// The nytimes.com article an input points at: the link itself, or the
    /// original inside an archive link (web.archive.org/web/…/https://www.nytimes.com/…).
    static func nytArticleURL(in input: String) -> URL? {
        guard let regex = try? NSRegularExpression(
            pattern: #"https?://(?:www\.)?nytimes\.com/(?:\d{4}/\d{2}/\d{2}/|interactive/)[^?#\s]+?\.html"#,
            options: .caseInsensitive),
              let m = regex.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)),
              let r = Range(m.range, in: input) else { return nil }
        // The comment service keys on the canonical https://www. form.
        var s = String(input[r])
        if let path = s.range(of: "nytimes.com/") {
            s = "https://www.nytimes.com/" + s[path.upperBound...]
        }
        return URL(string: s)
    }

    /// Top `limit` comments by recommendations, with their inline replies.
    func nytComments(for article: URL, limit: Int) async -> CommentThread? {
        guard var base = URLComponents(string: "https://www.nytimes.com/svc/community/V3/requestHandler") else { return nil }
        var collected: [Comment] = []
        var total = 0, topLevelTotal = 0
        var offset = 0
        while collected.count < limit {
            let page = min(100, limit - collected.count)
            base.queryItems = [
                .init(name: "url", value: article.absoluteString),
                .init(name: "method", value: "get"),
                .init(name: "commentSequence", value: "0"),
                .init(name: "offset", value: String(offset)),
                .init(name: "limit", value: String(page)),
                .init(name: "includeReplies", value: "true"),
                .init(name: "sort", value: "reader"),
                .init(name: "cmd", value: "GetCommentsAll"),
            ]
            guard let url = base.url,
                  let (data, resp) = await request(url, timeout: 20), resp.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [String: Any],
                  let raw = results["comments"] as? [[String: Any]] else { break }
            total = Self.int(results["totalCommentsFound"])
            topLevelTotal = Self.int(results["totalParentCommentsFound"])
            if raw.isEmpty { break }
            collected += raw.map(Self.comment)
            offset += raw.count
            if offset >= topLevelTotal { break }
            updateStatus("Getting reader comments... \(collected.count) of \(min(limit, topLevelTotal))")
        }
        guard !collected.isEmpty else { return nil }
        return CommentThread(articleURL: article, total: total, topLevelTotal: topLevelTotal,
                             comments: Array(collected.prefix(limit)),
                             site: "nytimes.com", pickLabel: "NYT Pick",
                             likeWord: "recommended", sortNote: "most recommended first")
    }

    static func int(_ v: Any?) -> Int {
        if let n = v as? Int { return n }
        if let s = v as? String { return Int(s) ?? 0 }
        return 0
    }

    private static func comment(_ c: [String: Any]) -> Comment {
        let replies = (c["replies"] as? [[String: Any]] ?? []).map(comment)
        return Comment(
            name: (c["userDisplayName"] as? String) ?? "Anonymous",
            location: (c["userLocation"] as? String) ?? "",
            date: Double("\(c["createDate"] ?? "")").map { Date(timeIntervalSince1970: $0) },
            recommendations: int(c["recommendations"]),
            pick: "\(c["editorsSelection"] ?? "")".lowercased() == "true",
            body: plainText(fromCommentHTML: (c["commentBody"] as? String) ?? ""),
            replyCount: int(c["replyCount"]),
            replies: replies)
    }

    /// Comment bodies are light HTML: <br/> line breaks, entities, the odd <a>.
    static func plainText(fromCommentHTML html: String) -> String {
        var s = html.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"</p>\s*"#, with: "\n\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for (entity, char) in [("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&apos;", "'"),
                               ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        // Remaining numeric entities (&#8217; and friends).
        if let regex = try? NSRegularExpression(pattern: #"&#([xX]?)([0-9a-fA-F]+);"#) {
            let ns = s as NSString
            var out = ""
            var last = 0
            for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                let hex = m.range(at: 1).length > 0
                let code = UInt32(ns.substring(with: m.range(at: 2)), radix: hex ? 16 : 10) ?? 63
                out += Unicode.Scalar(code).map { String(Character($0)) } ?? "?"
                last = m.range.location + m.range.length
            }
            out += ns.substring(from: last)
            s = out
        }
        // Forum HTML leaves runs of blank and space-only lines.
        s = s.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\n[ \t]+"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - PDF

    /// Paginated US Letter pages: a heading, then each comment with its
    /// replies indented under it.
    static func commentsPDF(_ thread: CommentThread, title: String?) -> Data {
        let text = NSMutableAttributedString()
        let ink = NSColor.black
        let grey = NSColor(white: 0.38, alpha: 1)
        let accent = NSColor(red: 0.12, green: 0.38, blue: 0.68, alpha: 1)

        func para(indent: CGFloat, before: CGFloat, after: CGFloat = 0) -> NSParagraphStyle {
            let p = NSMutableParagraphStyle()
            p.firstLineHeadIndent = indent
            p.headIndent = indent
            p.paragraphSpacingBefore = before
            p.paragraphSpacing = after
            p.lineSpacing = 1.5
            return p
        }
        func add(_ s: String, _ font: NSFont, _ color: NSColor, _ style: NSParagraphStyle) {
            text.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }

        add(thread.heading + "\n", .boldSystemFont(ofSize: 20), ink, para(indent: 0, before: 0, after: 2))
        if let title { add(title + "\n", .systemFont(ofSize: 13), ink, para(indent: 0, before: 0, after: 2)) }
        let shown = thread.comments.count
        let withReplies = thread.total > thread.topLevelTotal ? " (\(thread.total.formatted()) with replies)" : ""
        let summary = "Top \(shown) of \(thread.topLevelTotal.formatted()) comments\(withReplies), "
            + "\(thread.sortNote). Saved \(Date().formatted(date: .abbreviated, time: .omitted)) from "
            + thread.articleURL.absoluteString + "\n"
        add(summary, .systemFont(ofSize: 9.5), grey, para(indent: 0, before: 0, after: 10))

        func render(_ c: Comment, indent: CGFloat, first: Bool) {
            var meta = c.name
            if !c.location.isEmpty { meta += " · " + c.location }
            if let d = c.date { meta += " · " + d.formatted(date: .abbreviated, time: .shortened) }
            add(meta, .boldSystemFont(ofSize: indent > 0 ? 9.5 : 10.5), ink,
                para(indent: indent, before: first ? 14 : 8))
            var tags = ""
            if c.recommendations > 0 { tags += "   \(c.recommendations.formatted()) \(thread.likeWord)" }
            if c.pick { tags += "   \(thread.pickLabel)" }
            add(tags + "\n", .systemFont(ofSize: 9), accent, para(indent: indent, before: first ? 14 : 8))
            add(c.body + "\n", .systemFont(ofSize: indent > 0 ? 9.5 : 10.5), ink, para(indent: indent, before: 2))
        }

        // Replies nest (Reddit and Hacker News go deep); indent caps at
        // three levels so a long chain stays readable on a Letter page.
        func tree(_ c: Comment, depth: Int) {
            let indent = CGFloat(min(depth, 3)) * 22
            render(c, indent: indent, first: depth == 0)
            for r in c.replies { tree(r, depth: depth + 1) }
            let more = c.replyCount - c.replies.count
            if more > 0 {
                let where_ = thread.site.isEmpty ? "" : " on \(thread.site)"
                add("+ \(more.formatted()) more \(more == 1 ? "reply" : "replies")\(where_)\n",
                    .systemFont(ofSize: 9), grey, para(indent: CGFloat(min(depth + 1, 3)) * 22, before: 4))
            }
        }
        for c in thread.comments { tree(c, depth: 0) }
        return paginate(text)
    }

    /// Lay attributed text out over as many Letter pages as it needs.
    @MainActor
    private static func paginate(_ text: NSAttributedString) -> Data {
        let page = CGRect(x: 0, y: 0, width: 612, height: 792)
        let margin: CGFloat = 54
        let box = CGSize(width: page.width - 2 * margin, height: page.height - 2 * margin)

        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        var containers: [NSTextContainer] = []
        while containers.count < 3000 {
            let c = NSTextContainer(size: box)
            c.lineFragmentPadding = 0
            layout.addTextContainer(c)
            containers.append(c)
            if NSMaxRange(layout.glyphRange(for: c)) >= layout.numberOfGlyphs { break }
        }

        let data = NSMutableData()
        var media = page
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let ctx = CGContext(consumer: consumer, mediaBox: &media, nil) else { return Data() }
        for (i, c) in containers.enumerated() {
            ctx.beginPDFPage(nil)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: page.height)
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            let glyphs = layout.glyphRange(for: c)
            let origin = CGPoint(x: margin, y: margin)
            layout.drawBackground(forGlyphRange: glyphs, at: origin)
            layout.drawGlyphs(forGlyphRange: glyphs, at: origin)
            let footer = NSAttributedString(string: "page \(i + 1) of \(containers.count)",
                                            attributes: [.font: NSFont.systemFont(ofSize: 8),
                                                         .foregroundColor: NSColor(white: 0.5, alpha: 1)])
            footer.draw(at: CGPoint(x: margin, y: page.height - margin + 20))
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    /// The article PDF with the comment pages after it.
    static func appending(_ extra: Data, to article: Data) -> Data {
        guard let doc = PDFDocument(data: article), let more = PDFDocument(data: extra) else { return article }
        for i in 0..<more.pageCount {
            if let p = more.page(at: i) { doc.insert(p, at: doc.pageCount) }
        }
        return doc.dataRepresentation() ?? article
    }

    /// After the article fetch: add the comments when asked for and the link
    /// is one we know how to get them for. Comments alone are still worth
    /// saving when the article itself couldn't be had.
    func addComments(to result: (Data, String)?, input: String) async -> (Data, String)? {
        guard commentsLimit > 0 else { return result }
        isLoading = true
        defer { isLoading = false }
        guard let thread = await comments(for: input, limit: commentsLimit) else {
            return result
        }
        let article = thread.articleURL
        var title: String?
        if let name = result?.1, name.contains(" - ") {
            title = name.components(separatedBy: " - ").dropFirst().joined(separator: " - ")
                .replacingOccurrences(of: ".pdf", with: "")
        }
        let pages = Self.commentsPDF(thread, title: title)
        updateStatus("Added \(thread.comments.count) reader comments.")
        if let (data, name) = result {
            return (Self.appending(pages, to: data), name)
        }
        let stem = Self.webFilename(for: article, title: nil).replacingOccurrences(of: ".pdf", with: "")
        return (pages, stem + " - comments.pdf")
    }
}
