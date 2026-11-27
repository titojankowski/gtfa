import Foundation

/// Headless command-line mode. The same binary that backs GTFA.app doubles as
/// a CLI (`gtfa <doi>`) so scripts and other programs can fetch PDFs. With no
/// user arguments the binary launches the normal SwiftUI app instead.
///
/// Contract for callers: progress goes to stderr, the saved file's absolute
/// path is the only line on stdout, and the exit code is 0 (saved), 1 (not
/// found), 64 (usage error), or 74 (could not write the file).
enum CLI {
    static let version = "1.0"

    /// Arguments that mean "run as a CLI". Finder and `open` launch the app
    /// with no arguments, or with `-psn_…` / `-NS…` flag pairs — ignore those
    /// so double-clicking the app never lands in CLI mode.
    static func userArguments(_ raw: [String]) -> [String] {
        var out: [String] = []
        var skipValue = false
        for arg in raw.dropFirst() {
            if skipValue { skipValue = false; continue }
            if arg.hasPrefix("-psn_") { continue }
            if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") { skipValue = true; continue }
            out.append(arg)
        }
        return out
    }

    static func run(_ args: [String]) -> Never {

        var input: String?
        var output: String?
        var quiet = false
        var greyZone = false
        var archiveOnly = false
        var comments = 0

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "-h", "--help":
                print(usage)
                exit(0)
            case "--version":
                print("gtfa \(version)")
                exit(0)
            case "-q", "--quiet":
                quiet = true
            case "-a", "--archive":
                archiveOnly = true
            case "--grey-zone", "--gray-zone":
                greyZone = true
            case "-c", "--comments":
                // Optional count right after: a number, or "all".
                comments = 100
                if i + 1 < args.count {
                    let next = args[i + 1].lowercased()
                    if next == "all" { comments = Int.max; i += 1 }
                    else if let n = Int(next), n > 0 { comments = n; i += 1 }
                }
            case "-o", "--output":
                i += 1
                guard i < args.count else { failUsage("missing value for \(arg)") }
                output = args[i]
            default:
                guard !arg.hasPrefix("-") else { failUsage("unknown option: \(arg)") }
                guard input == nil else { failUsage("unexpected extra argument: \(arg)") }
                input = arg
            }
            i += 1
        }
        guard let input else { failUsage("no DOI or article URL given") }

        // The fetch must run on the main actor (WKWebView), and WebKit needs a
        // running main run loop to deliver its delegate callbacks. exit() in
        // the task is what ends the process.
        Task { @MainActor in
            exit(await fetch(input: input, output: output, quiet: quiet,
                             greyZone: greyZone, archiveOnly: archiveOnly, comments: comments))
        }
        RunLoop.main.run()
        exit(70) // unreachable
    }

    // MARK: - Fetch

    @MainActor
    private static func fetch(input: String, output: String?, quiet: Bool,
                              greyZone: Bool, archiveOnly: Bool, comments: Int) async -> Int32 {
        let fetcher = ArticleFetcher()
        fetcher.greyZone = greyZone
        fetcher.archiveOnly = archiveOnly
        fetcher.commentsLimit = comments
        if !quiet {
            fetcher.onStatus = { message in
                FileHandle.standardError.write(Data((message + "\n").utf8))
            }
        }

        guard let (data, filename) = await fetcher.fetchPDF(doi: input) else {
            var message = fetcher.notFoundReason ?? "Article not found"
            // Don't let a legal-only miss read as "this paper doesn't exist".
            if fetcher.greyZoneWouldHelp {
                message += "\nNo openly licensed copy found. Re-run with --grey-zone to"
                    + " also try Sci-Hub, which redistributes paywalled articles without"
                    + " the publisher's permission."
            }
            FileHandle.standardError.write(Data((message + "\n").utf8))
            return 1
        }

        let dest = destination(output: output, filename: filename)
        do {
            try FileManager.default.createDirectory(
                at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest)
        } catch {
            FileHandle.standardError.write(
                Data("Error writing \(dest.path): \(error.localizedDescription)\n".utf8))
            return 74
        }

        print(dest.path)
        return 0
    }

    /// Resolve where to save: default is the current directory with the
    /// DOI-derived filename; `-o` may name a directory (existing, or given
    /// with a trailing slash) or an exact file path.
    private static func destination(output: String?, filename: String) -> URL {
        let safeName = sanitize(filename)
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

        guard let output else {
            return cwd.appendingPathComponent(safeName)
        }

        let expanded = NSString(string: output).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, relativeTo: cwd).standardizedFileURL

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        if (exists && isDir.boolValue) || output.hasSuffix("/") {
            return url.appendingPathComponent(safeName)
        }
        return url
    }

    /// Same policy as the app UI: alphanumerics plus `._- `, and a .pdf suffix.
    private static func sanitize(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._- "))
        var safe = String(name.unicodeScalars.filter { allowed.contains($0) })
        if safe.isEmpty { safe = "article" }
        if !safe.lowercased().hasSuffix(".pdf") { safe += ".pdf" }
        return safe
    }

    // MARK: - Usage

    static let subcommandUsage = ""

    static let usage = """
        GTFA — Get The F***ing Article
        Usage: gtfa <doi-or-url> [-o <file-or-directory>] [-q] [--archive] [--comments [N|all]] [--grey-zone]\(subcommandUsage)

        Finds and downloads the PDF for a DOI or publisher article URL, trying
        the same source chain as the GTFA app: publisher-direct, landing page,
        Unpaywall, PMC, OpenAlex, the Wayback Machine, headless browser
        engine, web search. Prints the saved file's path to stdout on success.

        Web archives: a web address with no DOI (a news story, a page that is
        gone or paywalled) is fetched from archive.today or the Wayback Machine
        and saved as a PDF of the page. An archive link (web.archive.org/web/…,
        archive.ph/…) is fetched as that exact snapshot. archive.today always
        asks automated browsers for a CAPTCHA; the GTFA app shows it to you to
        solve, the CLI tells you where to open it.

        By default only those sources are used — open access, the publisher's
        own copy, or a copy the author was entitled to post.

        Options:
          -o, --output <path>   Destination file or directory (default: current directory)
          -q, --quiet           Suppress progress messages (they go to stderr)
          -a, --archive         Skip the live site: get the newest copy from the
                                web archives only
          -c, --comments [N|all]
                                Add reader comments after the article, most
                                recommended first, with their top replies
                                (default 100). NYT, Washington Post, WSJ, Guardian,
                                Daily Mail, Fox News,
                                NY Post, Ars Technica, Hacker News; other links get
                                their Hacker News discussion if there is one.
                                Saved on their own if the article can't be had.
              --grey-zone       Also try Sci-Hub after every legal source has
                                failed. Sci-Hub redistributes paywalled articles
                                without the publisher's permission; that may be
                                unlawful where you are. Off unless you pass this.
          -h, --help            Show this help
              --version         Show version

        Exit codes: 0 saved, 1 not found, 64 usage error, 74 write error
        """

    static func failUsage(_ message: String) -> Never {
        FileHandle.standardError.write(Data("gtfa: \(message)\n\n\(usage)\n".utf8))
        exit(64)
    }
}
