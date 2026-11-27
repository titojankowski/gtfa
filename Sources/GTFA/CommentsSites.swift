import Foundation

/// Reader comments from news sites other than the NYT. Every endpoint here
/// answers plain clients with no login or key (measured 2026-11-26). The
/// Washington Post, WSJ and Reddit do not (bot walls on every route) and are
/// left out.
///
/// | site        | system           | thread id from                    |
/// |-------------|------------------|-----------------------------------|
/// | Guardian    | discussion API   | api.nextgen.guardianapps.co.uk JSON |
/// | Daily Mail  | own              | `article-(\d+)` in the URL        |
/// | Fox News    | Hedgehog         | `<hedgehog-comment-embed id=…>`   |
/// | New York Post | OpenWeb (Spot.IM) | `spotId` + `post_id` in the page |
/// | Ars Technica | Civis (XenForo) | thread link in the page           |
extension ArticleFetcher {
    enum CommentSite: String {
        case guardian, dailyMail, fox, nyPost, ars, wapo, wsj

        static func of(_ url: URL) -> CommentSite? {
            let host = (url.host ?? "").lowercased()
            if host.hasSuffix("theguardian.com") { return .guardian }
            if host.hasSuffix("dailymail.co.uk") || host.hasSuffix("dailymail.com") { return .dailyMail }
            if host.hasSuffix("foxnews.com") || host.hasSuffix("foxbusiness.com") { return .fox }
            if host.hasSuffix("nypost.com") { return .nyPost }
            if host.hasSuffix("arstechnica.com") { return .ars }
            if host.hasSuffix("washingtonpost.com") { return .wapo }
            if host.hasSuffix("wsj.com") { return .wsj }
            return nil
        }
    }

    /// The article link inside an input (itself, or the original inside an
    /// archive link) when it belongs to a site with a comment provider.
    static func commentSiteArticle(in input: String) -> (CommentSite, URL)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates: [URL] = []
        if let u = URL(string: trimmed) { candidates.append(u) }
        // web.archive.org/web/<ts>/https://site/…  or  archive.ph/newest/https://site/…
        if let r = trimmed.range(of: #"https?://(?!web\.archive\.org|archive\.)[^\s]+$"#,
                                 options: .regularExpression),
           r.lowerBound != trimmed.startIndex, let u = URL(string: String(trimmed[r])) {
            candidates.append(u)
        }
        for u in candidates { if let s = CommentSite.of(u) { return (s, u) } }
        return nil
    }

    func siteComments(_ site: CommentSite, article: URL, limit: Int) async -> CommentThread? {
        switch site {
        case .guardian: return await guardianComments(article, limit: limit)
        case .dailyMail: return await dailyMailComments(article, limit: limit)
        case .fox: return await foxComments(article, limit: limit)
        case .nyPost: return await nyPostComments(article, limit: limit)
        case .ars: return await arsComments(article, limit: limit)
        case .wapo: return await wapoComments(article, limit: limit)
        case .wsj: return await wsjComments(article, limit: limit)
        }
    }

    // MARK: - Small helpers

    private func getJSON(_ url: URL, headers: [String: String] = [:]) async -> [String: Any]? {
        guard let (data, resp) = await request(url, headers: headers, timeout: 20),
              resp.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func getText(_ url: URL) async -> String? {
        guard let (data, resp) = await request(url, timeout: 20), resp.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func postJSON(_ url: URL, body: Any, headers: [String: String] = [:]) async -> [String: Any]? {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func firstGroup(_ text: String, _ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    static func isoDate(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        // XenForo: 2026-11-26T07:16:21-0500
        let x = DateFormatter()
        x.locale = Locale(identifier: "en_US_POSIX")
        x.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZ"
        return x.date(from: s)
    }

    private static func bool(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        return "\(v ?? "")".lowercased() == "true"
    }

    // MARK: - Guardian

    /// The article's discussion key comes from the site's JSON twin on
    /// api.nextgen.guardianapps.co.uk (www.theguardian.com 403s plain clients).
    func guardianComments(_ article: URL, limit: Int) async -> CommentThread? {
        guard let meta = URL(string: "https://api.nextgen.guardianapps.co.uk\(article.path).json?dcr"),
              let (data, resp) = await request(meta, timeout: 20), resp.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              let key = Self.firstGroup(text, #""shortUrlId":"(/p/\w+)""#) else { return nil }
        var collected: [Comment] = []
        var total = 0, topLevel = 0
        var page = 1
        while collected.count < limit {
            guard let url = URL(string: "https://discussion.theguardian.com/discussion-api/discussion\(key)"
                    + "?orderBy=mostRecommended&pageSize=100&page=\(page)&displayThreaded=true&maxResponses=3"),
                  let json = await getJSON(url),
                  let disc = json["discussion"] as? [String: Any],
                  let raw = disc["comments"] as? [[String: Any]], !raw.isEmpty else { break }
            total = Self.int(disc["commentCount"])
            topLevel = Self.int(disc["topLevelCommentCount"])
            collected += raw.map(Self.guardianComment)
            if page >= Self.int(json["pages"]) { break }
            page += 1
            updateStatus("Getting reader comments... \(collected.count) of \(min(limit, topLevel))")
        }
        guard !collected.isEmpty else { return nil }
        return CommentThread(articleURL: article, total: total, topLevelTotal: topLevel,
                             comments: Array(collected.prefix(limit)), site: "theguardian.com",
                             pickLabel: "Guardian Pick", likeWord: "recommended",
                             sortNote: "most recommended first")
    }

    private static func guardianComment(_ c: [String: Any]) -> Comment {
        let replies = (c["responses"] as? [[String: Any]] ?? []).map(guardianComment)
        let meta = c["metaData"] as? [String: Any]
        return Comment(
            name: (c["userProfile"] as? [String: Any])?["displayName"] as? String ?? "Anonymous",
            location: "",
            date: isoDate(c["isoDateTime"]),
            recommendations: int(c["numRecommends"]),
            pick: bool(c["isHighlighted"]),
            body: plainText(fromCommentHTML: c["body"] as? String ?? ""),
            replyCount: meta.map { int($0["responseCount"]) } ?? replies.count,
            replies: replies)
    }

    // MARK: - Daily Mail

    func dailyMailComments(_ article: URL, limit: Int) async -> CommentThread? {
        guard let id = Self.firstGroup(article.absoluteString, #"article-(\d+)"#) else { return nil }
        var collected: [Comment] = []
        var total = 0
        var cursor: String?
        while collected.count < limit {
            var comps = URLComponents(string: "https://www.dailymail.com/comments/public/assets/articles/\(id)/comments")!
            comps.queryItems = [.init(name: "limit", value: "100"), .init(name: "sort", value: "votes"),
                                .init(name: "order", value: "desc")]
            if let cursor { comps.queryItems?.append(.init(name: "cursor", value: cursor)) }
            guard let url = comps.url, let json = await getJSON(url),
                  let raw = json["data"] as? [[String: Any]], !raw.isEmpty else { break }
            let pagination = json["pagination"] as? [String: Any]
            total = Self.int(pagination?["total"])
            collected += raw.filter { !Self.bool($0["deleted"]) }.map(Self.dailyMailComment)
            cursor = pagination?["nextCursor"] as? String
            if cursor == nil { break }
            updateStatus("Getting reader comments... \(collected.count)")
        }
        guard !collected.isEmpty else { return nil }
        return CommentThread(articleURL: article, total: total, topLevelTotal: max(total, collected.count),
                             comments: Array(collected.prefix(limit)), site: "dailymail.co.uk",
                             pickLabel: "Pinned", likeWord: "net votes", sortNote: "best rated first")
    }

    private static func dailyMailComment(_ c: [String: Any]) -> Comment {
        let r = c["replies"] as? [String: Any]
        let replies = (r?["data"] as? [[String: Any]] ?? []).map(dailyMailComment)
        let user = c["user"] as? [String: Any]
        return Comment(
            name: user?["username"] as? String ?? "Anonymous",
            location: user?["location"] as? String ?? "",
            date: isoDate(c["dateCreated"]),
            recommendations: int(c["voteRating"]),
            pick: c["datePinned"] is String,
            body: plainText(fromCommentHTML: c["message"] as? String ?? ""),
            replyCount: int((r?["pagination"] as? [String: Any])?["total"]),
            replies: replies)
    }

    // MARK: - Fox News (Hedgehog)

    func foxComments(_ article: URL, limit: Int) async -> CommentThread? {
        guard let html = await getText(article),
              let id = Self.firstGroup(html, #"<hedgehog-comment-embed id="([0-9a-f-]{36})""#) else { return nil }
        let api = "https://api.community.fox.com"
        var users: [String: String] = [:]
        var collected: [(id: String, comment: Comment)] = []
        var next = "0"
        while collected.count < max(limit, 200) {
            let enc = next.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? next
            guard let url = URL(string: "\(api)/v2/post/0/\(id)/topics/tree/all/\(enc)"),
                  let json = await getJSON(url),
                  let objects = json["objects"] as? [[String: Any]] else { break }
            for o in objects where o["typename"] as? String == "User" {
                if let uid = o["id"] as? String { users[uid] = (o["name"] ?? o["username"]) as? String }
            }
            // Top level only: a reply names its parentComment.
            let comments = objects.filter { $0["typename"] as? String == "Comment" && !($0["parentComment"] is String) }
            for c in comments where !Self.bool(c["deleted"]) {
                guard let cid = c["id"] as? String else { continue }
                collected.append((cid, Self.foxComment(c, users: users, replies: [], replyCount: 0)))
            }
            let paging = json["paging"] as? [String: Any]
            if Self.bool(paging?["last"]) || comments.isEmpty { break }
            guard let n = paging?["next"] as? String else { break }
            next = n
            updateStatus("Getting reader comments... \(collected.count)")
        }
        guard !collected.isEmpty else { return nil }
        // Fox's own "best" list holds only comments that already have a
        // score (2 of 21 on the test article), so take them all, newest
        // first from the API, and rank by score here.
        collected = Array(collected.enumerated()
            .sorted { ($0.element.comment.recommendations, -$0.offset) > ($1.element.comment.recommendations, -$1.offset) }
            .map(\.element).prefix(limit))

        // Reply counts in one call; replies themselves for the first 25 that have any.
        var replyCounts: [String: Int] = [:]
        if let url = URL(string: "\(api)/v1/content/metrics"),
           let m = await postJSON(url, body: ["value": collected.map(\.id), "withTombstones": true]),
           let objs = m["objects"] as? [[String: Any]] {
            for o in objs { if let i = o["id"] as? String { replyCounts[i] = Self.int(o["comments"]) } }
        }
        var fetched = 0
        var result: [Comment] = []
        for (cid, c) in collected {
            let count = replyCounts[cid] ?? 0
            var replies: [Comment] = []
            if count > 0, fetched < 25,
               let url = URL(string: "\(api)/v2/topics/0/\(cid)/tree/all/0"),
               let json = await getJSON(url), let objects = json["objects"] as? [[String: Any]] {
                fetched += 1
                for o in objects where o["typename"] as? String == "User" {
                    if let uid = o["id"] as? String { users[uid] = (o["name"] ?? o["username"]) as? String }
                }
                replies = objects.filter { $0["typename"] as? String == "Comment" && $0["id"] as? String != cid }
                    .prefix(3).map { Self.foxComment($0, users: users, replies: [], replyCount: 0) }
            }
            result.append(Comment(name: users[c.name] ?? c.name, location: "", date: c.date,
                                  recommendations: c.recommendations, pick: c.pick, body: c.body,
                                  replyCount: count, replies: replies))
        }
        return CommentThread(articleURL: article, total: collected.count + replyCounts.values.reduce(0, +),
                             topLevelTotal: collected.count, comments: result, site: "foxnews.com",
                             pickLabel: "Pinned", likeWord: "points", sortNote: "highest score first")
    }

    /// `name` holds the creator id until users are known; resolved by the caller.
    private static func foxComment(_ c: [String: Any], users: [String: String],
                                   replies: [Comment], replyCount: Int) -> Comment {
        let creator = c["creator"] as? String ?? ""
        return Comment(name: users[creator] ?? creator, location: "", date: isoDate(c["created"]),
                       recommendations: int(c["score"]), pick: bool(c["pinned"]),
                       body: plainText(fromCommentHTML: c["body"] as? String ?? ""),
                       replyCount: replyCount, replies: replies)
    }

    // MARK: - New York Post (OpenWeb / Spot.IM)

    func nyPostComments(_ article: URL, limit: Int) async -> CommentThread? {
        guard let html = await getText(article),
              let spot = Self.firstGroup(html, #""spotId":"(sp_\w+)""#),
              let post = Self.firstGroup(html, #""post_id":(\d+)"#) else { return nil }
        return await openWebComments(article, spot: spot, post: post, limit: limit, site: "nypost.com")
    }

    /// WSJ also runs OpenWeb, but its pages 401 plain clients: read the two
    /// IDs from the page in the built-in browser. The post ID is the article's
    /// `parsely-post-id` (SB…); the URL's short hex suffix finds nothing.
    func wsjComments(_ article: URL, limit: Int) async -> CommentThread? {
        let js = """
            const h = document.documentElement.outerHTML;
            return JSON.stringify({
              spot: (h.match(/sp_[A-Za-z0-9]{6,12}/) || [])[0] || null,
              post: (h.match(/parsely-post-id" content="([^"]+)"/) || [])[1] || null });
            """
        guard let raw = await PageScript.run(article, body: js) as? String,
              let ids = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let spot = ids["spot"] as? String, let post = ids["post"] as? String else { return nil }
        return await openWebComments(article, spot: spot, post: post, limit: limit, site: "wsj.com")
    }

    private func openWebComments(_ article: URL, spot: String, post: String, limit: Int,
                                 site: String) async -> CommentThread? {
        guard let tokenURL = URL(string: "https://api-2-0.spot.im/v1.0.0/guests/token"),
              let token = (await postJSON(tokenURL, body: [String: String](), headers: ["x-spot-id": spot]))?["accessToken"] as? String,
              let readURL = URL(string: "https://api-2-0.spot.im/v1.0.0/conversation/read") else { return nil }
        let headers = ["x-spot-id": spot, "x-post-id": post, "x-access-token": token]
        var collected: [Comment] = []
        var total = 0, topLevel = 0
        var offset = 0
        while collected.count < limit {
            let body: [String: Any] = ["sort_by": "best", "offset": offset, "count": min(50, limit - collected.count),
                                       "depth": 2, "child_count": 3]
            guard let json = await postJSON(readURL, body: body, headers: headers),
                  let conv = json["conversation"] as? [String: Any],
                  let raw = conv["comments"] as? [[String: Any]], !raw.isEmpty else { break }
            let users = conv["users"] as? [String: [String: Any]] ?? [:]
            total = Self.int(conv["messages_count"])
            topLevel = Self.int(conv["comments_count"])
            collected += raw.filter { !Self.bool($0["deleted"]) }.map { Self.spotComment($0, users: users) }
            offset = Self.int(conv["offset"])
            if !Self.bool(conv["has_next"]) { break }
            updateStatus("Getting reader comments... \(collected.count)")
        }
        guard !collected.isEmpty else { return nil }
        return CommentThread(articleURL: article, total: total, topLevelTotal: max(topLevel, collected.count),
                             comments: Array(collected.prefix(limit)), site: site,
                             pickLabel: "Featured", likeWord: "likes", sortNote: "best first")
    }

    private static func spotComment(_ c: [String: Any], users: [String: [String: Any]]) -> Comment {
        let user = users[c["user_id"] as? String ?? ""]
        let text = (c["content"] as? [[String: Any]] ?? [])
            .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
        let replies = (c["replies"] as? [[String: Any]] ?? [])
            .filter { !bool($0["deleted"]) }.map { spotComment($0, users: users) }
        return Comment(
            name: user?["display_name"] as? String ?? c["user_display_name"] as? String ?? "Anonymous",
            location: user?["location"] as? String ?? "",
            date: (c["written_at"] as? Double).map { Date(timeIntervalSince1970: $0) },
            recommendations: int((c["rank"] as? [String: Any])?["ranks_up"]),
            pick: bool(c["featured"]) || bool(c["top_featured"]),
            body: plainText(fromCommentHTML: text),
            replyCount: max(int(c["total_replies_count"]), replies.count),
            replies: replies)
    }

    // MARK: - Ars Technica (Civis forum, HTML)

    func arsComments(_ article: URL, limit: Int) async -> CommentThread? {
        let isThread = article.path.hasPrefix("/civis/threads/")
        var thread: String?
        if isThread {
            thread = Self.firstGroup(article.absoluteString, #"(https://arstechnica\.com/civis/threads/[^/]+\.\d+)"#)
        } else if let html = await getText(article) {
            thread = Self.firstGroup(html, #"(https://arstechnica\.com/civis/threads/[^"/]+\.\d+)/"#)
        }
        guard let thread else { return nil }
        var collected: [Comment] = []
        var total = 0
        var page = 1
        while collected.count < limit, page <= 40 {
            let pagePath = page == 1 ? "/" : "/page-\(page)"
            guard let url = URL(string: thread + pagePath + "?order=vote_score"),
                  let html = await getText(url) else { break }
            if total == 0 { total = Int(Self.firstGroup(html, #"Replies:\s*([\d,]+)"#)?.replacingOccurrences(of: ",", with: "") ?? "") ?? 0 }
            let posts = Self.arsPosts(html)
            if posts.isEmpty { break }
            collected += posts
            guard html.contains("/page-\(page + 1)") else { break }
            page += 1
            updateStatus("Getting reader comments... \(collected.count)")
        }
        guard !collected.isEmpty else { return nil }
        return CommentThread(articleURL: URL(string: thread + "/")!, total: total, topLevelTotal: max(total, collected.count),
                             comments: Array(collected.prefix(limit)), site: "Ars Technica",
                             pickLabel: "", likeWord: "votes", sortNote: "most upvoted first")
    }

    /// Reader posts on one Civis page (the JournalBot post that links the
    /// story is `message--article`, not `message--post`, and is skipped).
    static func arsPosts(_ html: String) -> [Comment] {
        // Class lists come padded with runs of spaces: split on a pattern.
        html.replacingOccurrences(of: #"<article class="message\s+message--post"#, with: "\u{1}",
                                  options: .regularExpression)
            .components(separatedBy: "\u{1}").dropFirst().compactMap { block in
            guard let author = firstGroup(block, #"data-author="([^"]*)""#),
                  let start = block.range(of: "<div class=\"bbWrapper\">") else { return nil }
            var body = String(block[start.upperBound...])
            if let end = body.range(of: "<div class=\"js-selectToQuote") ?? body.range(of: "</article>") {
                body = String(body[..<end.lowerBound])
            }
            // Quoted replies: keep the quote, marked, so the answer has context.
            body = body.replacingOccurrences(of: #"<div class="bbCodeBlock-expandLink.*?</div>"#, with: "",
                                             options: .regularExpression)
            body = body.replacingOccurrences(of: #"<blockquote[^>]*>"#, with: "\n“", options: .regularExpression)
            body = body.replacingOccurrences(of: "</blockquote>", with: "”\n")
            return Comment(
                name: author, location: "",
                // The post's own time carries itemprop="datePublished"; other
                // <time> tags in the block are the author's join date.
                date: isoDate(firstGroup(block, #"<time[^>]*datetime="([^"]+)"[^>]*itemprop="datePublished""#)),
                recommendations: Int(firstGroup(block, #"js-voteCount--total"[^>]*data-score="(-?\d+)""#) ?? "") ?? 0,
                pick: false,
                body: plainText(fromCommentHTML: body),
                replyCount: 0, replies: [])
        }
    }
}
