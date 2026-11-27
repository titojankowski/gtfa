import Foundation

/// The Washington Post runs Coral (talk.washingtonpost.com/api/graphql).
/// Its article pages and the Coral host both refuse plain clients, so the
/// query runs inside the article page in the built-in browser
/// (`PageScript`), the same request the page's comment panel makes.
///
/// The Post hides like counts (every `reaction.total` is 0), so comments are
/// ordered by replies, most discussed first. Coral tags a staff-featured
/// comment `FEATURED`. Measured 2026-11-26.
extension ArticleFetcher {
    func wapoComments(_ article: URL, limit: Int) async -> CommentThread? {
        let js = """
            const url = location.origin + location.pathname;
            const q = `query($url:String!,$after:Cursor,$first:Int){story(url:$url){
              commentCounts{totalPublished}
              comments(first:$first, orderBy:REPLIES_DESC, after:$after){
                pageInfo{hasNextPage endCursor}
                nodes{body createdAt author{username} replyCount tags{code}
                  replies(first:3){nodes{body createdAt author{username} replyCount tags{code}}}}}}}`;
            let nodes = [], after = null, total = 0;
            while (nodes.length < limit) {
              const r = await fetch('https://talk.washingtonpost.com/api/graphql', {
                method: 'POST', headers: {'content-type': 'application/json'},
                body: JSON.stringify({query: q, variables: {url, after, first: Math.min(50, limit - nodes.length)}})});
              if (!r.ok) break;
              const s = (await r.json())?.data?.story;
              if (!s) break;
              total = s.commentCounts.totalPublished;
              nodes.push(...s.comments.nodes);
              if (!s.comments.pageInfo.hasNextPage) break;
              after = s.comments.pageInfo.endCursor;
            }
            return JSON.stringify({total, nodes});
            """
        updateStatus("Opening the article in the built-in browser for its comments...")
        guard let raw = await PageScript.run(article, body: js, arguments: ["limit": min(limit, 2000)], timeout: 60) as? String,
              let json = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let nodes = json["nodes"] as? [[String: Any]], !nodes.isEmpty else { return nil }
        let total = Self.int(json["total"])
        return CommentThread(articleURL: article, total: total, topLevelTotal: total,
                             comments: nodes.prefix(limit).map(Self.coralComment),
                             site: "washingtonpost.com", pickLabel: "Featured", likeWord: "likes",
                             sortNote: "most replied-to first (the Post hides like counts)")
    }

    private static func coralComment(_ c: [String: Any]) -> Comment {
        let replies = ((c["replies"] as? [String: Any])?["nodes"] as? [[String: Any]] ?? []).map(coralComment)
        let tags = (c["tags"] as? [[String: Any]] ?? []).compactMap { $0["code"] as? String }
        return Comment(
            name: (c["author"] as? [String: Any])?["username"] as? String ?? "Anonymous",
            location: "",
            date: isoDate(c["createdAt"]),
            recommendations: 0,
            pick: tags.contains("FEATURED"),
            body: plainText(fromCommentHTML: c["body"] as? String ?? ""),
            replyCount: int(c["replyCount"]),
            replies: replies)
    }
}
