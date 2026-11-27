import Foundation

/// Hacker News, through the Algolia HN API (hn.algolia.com/api/v1, no key).
///
/// Two ways in: a news.ycombinator.com/item?id=N link is that thread; any
/// other article link is looked up by URL, and the HN discussion of it with
/// the most comments is used. `items/<id>` returns the whole tree at once,
/// children already in HN's own ranking order. Comment scores are not
/// public, so there is no like count; order is HN's.
extension ArticleFetcher {
    static func hnItemID(in input: String) -> String? {
        guard let comps = URLComponents(string: input.trimmingCharacters(in: .whitespaces)),
              let host = comps.host, host.hasSuffix("news.ycombinator.com"),
              let id = comps.queryItems?.first(where: { $0.name == "id" })?.value,
              Int(id) != nil else { return nil }
        return id
    }

    /// The HN story about `article` with the most comments, if any.
    func hnStoryID(discussing article: URL) async -> String? {
        var comps = URLComponents(string: "https://hn.algolia.com/api/v1/search")!
        comps.queryItems = [
            .init(name: "query", value: article.absoluteString),
            .init(name: "restrictSearchableAttributes", value: "url"),
            .init(name: "tags", value: "story"),
            .init(name: "hitsPerPage", value: "20"),
        ]
        guard let url = comps.url,
              let (data, resp) = await request(url, timeout: 15), resp.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hits = json["hits"] as? [[String: Any]] else { return nil }
        let wanted = Self.comparableURL(article)
        let best = hits
            .filter { ($0["url"] as? String).flatMap(URL.init(string:)).map(Self.comparableURL) == wanted }
            .max { Self.int($0["num_comments"]) < Self.int($1["num_comments"]) }
        guard let best, Self.int(best["num_comments"]) > 0 else { return nil }
        return best["objectID"] as? String
    }

    /// host + path, no scheme, www, query or trailing slash: how two links
    /// to the same article are compared.
    static func comparableURL(_ url: URL) -> String {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        var path = url.path
        while path.hasSuffix("/") { path.removeLast() }
        return host + path
    }

    func hnComments(storyID: String, limit: Int) async -> CommentThread? {
        guard let url = URL(string: "https://hn.algolia.com/api/v1/items/\(storyID)"),
              let (data, resp) = await request(url, timeout: 30), resp.statusCode == 200,
              let story = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let children = (story["children"] as? [[String: Any]] ?? []).compactMap(Self.hnComment)
        guard !children.isEmpty else { return nil }
        func count(_ c: Comment) -> Int { 1 + c.replies.reduce(0) { $0 + count($1) } }
        let total = children.reduce(0) { $0 + count($1) }
        let thread = URL(string: "https://news.ycombinator.com/item?id=\(storyID)")!
        return CommentThread(articleURL: thread, total: total, topLevelTotal: children.count,
                             comments: Array(children.prefix(limit)),
                             site: "Hacker News", pickLabel: "", likeWord: "points",
                             sortNote: "in Hacker News's ranking order", heading: "Hacker News discussion")
    }

    /// Deleted and dead comments come back with no author or text: skip them,
    /// but keep their replies (promoted one level) so a thread isn't cut short.
    private static func hnComment(_ c: [String: Any]) -> Comment? {
        let replies = (c["children"] as? [[String: Any]] ?? []).compactMap(hnComment)
        guard let author = c["author"] as? String, let text = c["text"] as? String else {
            return replies.first
        }
        return Comment(
            name: author, location: "",
            date: (c["created_at_i"] as? Double).map { Date(timeIntervalSince1970: $0) }
                ?? (c["created_at_i"] as? Int).map { Date(timeIntervalSince1970: Double($0)) },
            recommendations: 0, pick: false,
            body: plainText(fromCommentHTML: text.replacingOccurrences(of: "<p>", with: "\n\n")),
            replyCount: replies.count, replies: replies)
    }
}
