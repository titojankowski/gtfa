# GTFA — Build Specification

This document is a **complete, self-contained specification** for the GTFA app.
An LLM (or a developer) should be able to rebuild the entire app from this file
alone, without seeing any of the existing source code. Everything needed —
behavior, algorithms, the exact ordering of retrieval strategies, the network
quirks, and the UI — is described here.

---

## 1. What the app is

**GTFA ("Get The F***ing Article")** is a native macOS desktop app. The user
pastes a scientific paper's DOI (or a publisher article URL) and clicks one
button; the app finds and downloads the article's PDF to a folder of the user's
choice. It exists because getting a PDF from a DOI normally means clicking
through several sites to find the free copy.

- **Platform:** macOS 14+ (Sonoma), Apple Silicon and Intel.
- **Language / UI:** Swift + SwiftUI, built as a Swift Package (SPM) executable
  target, then wrapped into a `.app` bundle by a shell script.
- **No dependencies.** Foundation, SwiftUI, WebKit, OSLog only — all system
  frameworks. Do not add third-party packages.
- **Single-window.** No preferences window, no accounts.

---

## 2. Core behavior

Input: a string the user types. Output: a PDF written to disk, or a clear
"not found" message.

### 2.1 Input normalization

Accept anything that contains a DOI and reduce it to a bare DOI:

- A bare DOI: `10.1126/sciadv.adx3012`
- A `doi:` / `DOI:` prefix
- A `https://doi.org/…` or `dx.doi.org` URL
- A **full publisher article URL with tracking query params**, e.g.
  `https://www.science.org/doi/10.1126/sciadv.adx3012?adobe_mc=MCMID%3D…`

Algorithm:
1. Trim whitespace.
2. Regex-extract the first match of `10\.\d{4,9}/[^\s"'<>]+` from the string.
3. Strip anything from the first `?` or `#` onward (query string / fragment).
4. Strip trailing punctuation characters `. , ; ) ]` left over from copy/paste.

The result is the canonical DOI used everywhere below. The output filename is
the DOI with `/` replaced by `_`, plus `.pdf`.

**Article URLs that contain no DOI at all** must also work — many journals
number articles by volume/page rather than by DOI, e.g.
`https://acp.copernicus.org/articles/21/14507/2021/` (Copernicus) or
`https://www.nature.com/articles/s41467-021-24241-2`. Step 2 above finds nothing
in these, and every retrieval source below is keyed by DOI, so without special
handling the whole chain runs against a URL-shaped "DOI" and always reports
"Article not found". When the normalized input is **not** a bare DOI (fails
`^10\.\d{4,9}/\S+$`) but **is** an http(s) URL:

1. Fetch the page. If it is itself a PDF, done.
2. Read `<meta name="citation_pdf_url">` from it — open-access publishers
   advertise the PDF there, so this usually finishes immediately. Escalate to
   the browser engine (§3.3) when plain HTTP yields no usable meta tags.
3. Recover the canonical DOI from `citation_doi` / `DC.Identifier` /
   `prism.doi` / any `doi.org/10.…` link in the markup, then run the normal
   chain with it (so the filename is still DOI-derived).
4. If the page is unreachable — nature.com answers non-browser clients with a
   303 to a consent page — reconstruct the DOI from URL patterns that encode
   it, and **confirm each guess against Crossref**
   (`https://api.crossref.org/works/<doi>/agency`, 200 = real) before using it:
   - `nature.com/articles/<suffix>` → `10.1038/<suffix>`
   - `<journal>.copernicus.org/articles/<vol>/<page>/<year>/` → `10.5194/<journal>-<vol>-<page>-<year>`
5. Only if all of that fails, do **not** run the DOI chain on a URL: the page
   is not a paper the chain can find (a news story, a blog post, a page that
   is gone or paywalled). Fetch it from the web archives instead (§3.5) and
   save the archived page as a PDF. Only when no archive has it, stop with
   "No DOI on that page, and no archived copy…".

Step 3's loose fallback (a `doi.org/10.…` link anywhere in the markup) counts
only when the page links **exactly one** distinct DOI. A Wikipedia article or a
news story links the papers it *cites*; taking the first would save somebody
else's paper in place of the page asked for.

**Archive links** (`web.archive.org/web/<ts>/<url>`, `archive.ph|is|today|li|vn|md|fo/…`)
are handled before any of this: the user chose that copy, so fetch exactly that
snapshot (§3.5), never the live site.

When a PDF is found from a URL with no recoverable DOI, name the file from the
last path components (`articles_21_14507_2021.pdf`).

### 2.2 Retrieval strategy — ordered fallback chain

Try each source in order; the first that yields a **valid PDF** wins. Update a
visible status string before each step so the user sees progress. The ordering
puts fast/free/no-JS sources first and the expensive browser engine last.

**Two classes of source.** Steps 1–7 are the *legal chain*: open access, the
publisher's own copy, or a copy the author was entitled to post. Step 8 is the
*grey zone* and is **off by default** — it runs only when the caller sets
`greyZone` (CLI `--grey-zone`, or the app's checkbox). Two consequences that
are the whole point of the split: a legal copy always wins when one exists, and
nothing arrives from a grey-zone source without someone having chosen it.

When the legal chain is exhausted and `greyZone` is off, set a
`greyZoneWouldHelp` flag so callers can say "no *openly licensed* copy found"
rather than the misleading "article not found", and point at the opt-in.

1. **Publisher-direct (plain HTTP).** For DOIs whose prefix maps to a known
   publisher PDF URL pattern, try it directly. Known patterns:
   - PNAS (`10.1073`): `https://www.pnas.org/doi/pdf/<doi>`
   - AGU/Wiley (`10.1029`): `https://agupubs.onlinelibrary.wiley.com/doi/pdfdirect/<doi>` and `/doi/pdf/<doi>`
   - Wiley (`10.1002`): `https://onlinelibrary.wiley.com/doi/pdfdirect/<doi>`

2. **Landing-page scrape (plain HTTP).** GET `https://doi.org/<doi>` following
   redirects. If it resolves to a PDF, done. Otherwise, in the HTML:
   - Follow a `<meta http-equiv="refresh">` redirect if present. Handle
     `Redirect=` query params and relative URLs.
   - Detect Elsevier/Cell PII pattern `/pii/(S[0-9A-Z]{16})` and guess the
     PDF URL by reformatting the PII (`Sxxxxx-xxxx(xx)xxxxx-x`) into
     `<base>/pdf/<formatted>.pdf`.
   - Look for `<meta name="citation_pdf_url" content="…">` (the Highwire
     standard) and download that.

3. **Unpaywall.** GET `https://api.unpaywall.org/v2/<doi>?email=<contact>`
   (an email is required by their API; use a real contact address). Parse JSON.
   Try `best_oa_location.url_for_pdf`, then every `oa_locations[].url_for_pdf`.
   NOTE: many OA records have `is_oa: true` but `url_for_pdf: null` and only a
   landing `url` — those are handled by the browser tier below, not here.

4. **OpenAlex.** GET `https://api.openalex.org/works/https://doi.org/<doi>`.
   Collect PDF URLs from `best_oa_location.pdf_url`, `primary_location.pdf_url`,
   and every `locations[].pdf_url`; try each.

5. **PubMed Central (plain HTTP).** Resolve the DOI to a PMCID via the NCBI ID
   converter (current endpoint:
   `https://pmc.ncbi.nlm.nih.gov/tools/idconv/api/v1/articles/?tool=<t>&email=<e>&ids=<doi>&format=json`).
   Then fetch the article page `https://pmc.ncbi.nlm.nih.gov/articles/<pmcid>/`
   and read its `citation_pdf_url`. Attempt a plain download (this will usually
   FAIL — see §3.2 — but it's cheap to try).

5b. **Wayback Machine (§3.5).** Ask Crossref where the publisher keeps the
   article (`resource.primary.URL`, and `link[]` entries whose content-type is
   PDF or unspecified), add the step 6.1 publisher PDF patterns, and look each up
   on the Wayback Machine: the landing page first (its archived
   `citation_pdf_url` is the PDF URL most likely captured), then up to six PDF
   URLs. Cheap plain HTTP, so it runs before the browser engine; it rescues
   papers whose live copy moved, died, or sits behind a wall.

6. **Browser-engine tier (the key robustness layer — see §3).** Using a headless
   WKWebView that runs JavaScript and carries real browser cookies/headers:
   1. Known publisher PDF endpoints that 403 plain clients, keyed by DOI prefix:
      - AAAS / Science / Science Advances (`10.1126`): `https://www.science.org/doi/pdf/<doi>?download=true`
      - PNAS (`10.1073`): `https://www.pnas.org/doi/pdf/<doi>?download=true`
      - Wiley/AGU (`10.1002`, `10.1029`): `https://onlinelibrary.wiley.com/doi/pdfdirect/<doi>?download=true`
      - ACS (`10.1021`): `https://pubs.acs.org/doi/pdf/<doi>`
   2. **PMC via the browser** (resolve PMCID as in step 5, get its
      `citation_pdf_url`, download it through the WebView). This solves PMC's
      JavaScript proof-of-work gate and is the single most reliable path for
      recent open-access papers.
   3. **Landing page via the browser:** load `https://doi.org/<doi>` in the
      WebView, let JS run, read the rendered DOM's `citation_pdf_url`, and
      download that PDF through the WebView too.

7. **Web search (weak, last resort).** Scrape a search engine for
   `"<doi>" filetype:pdf`, then, if that fails, look up the title via Crossref
   (`https://api.crossref.org/works/<doi>` → `message.title[0]`) and search
   `"<title>" filetype:pdf`. Only accept results whose URL contains `pdf`.
   (Search-engine HTML scraping is fragile and often blocked; treat as bonus.)

8. **Sci-Hub (GREY ZONE — opt-in only, never reached by default).** Skipped
   entirely unless `greyZone` is set. Try a list of mirrors (`sci-hub.se`,
   `.st`, `.ru`, `.ee`, `.ren`). For each, GET `<mirror>/<doi>`. If the response
   is already a PDF, done. Otherwise parse the HTML for the embedded PDF: look
   for `<iframe id="pdf" src=…>`, `<embed type="application/pdf" src=…>`, any
   `<a href="….pdf">`, or plausible external links (containing `pdf`,
   `article`, or `openalex`). Resolve protocol-relative (`//…`) and
   root-relative (`/…`) URLs against the mirror, then download.
   Also accept the save button's `onclick="location.href='…pdf?download=true'"`
   (slashes arrive as `\/`). **Download with `Referer: <mirror page URL>`.**
   The mirrors share one PDF host (`sci.bban.top`) that sits behind Cloudflare
   and answers a referer-less request with a managed challenge (403, "Just a
   moment…"), so without the header every mirror "finds" the paper and then
   fails to fetch it. If the plain request is still challenged, retry that URL
   once through the browser engine (§3.3), then remember the URL as refused so
   the next mirror pointing at the same host is skipped instead of re-announced.
   `sci-hub.ru` intermittently serves a "проверка на робота" captcha page in
   place of the article; detect it (no PDF link + "captcha"/that phrase), say so
   in the status line, and move to the next mirror.

If every source fails, show "Article not found."

### 2.3 Command-line interface

The same binary doubles as a CLI so other programs can use the fetch chain.
Entry point: a plain `@main` type whose `static func main()` inspects
`CommandLine.arguments` — with no user arguments it calls the SwiftUI
`App.main()`; with arguments it runs headless. Filter out Finder/`open` launch
flags (`-psn_…`, and `-NS…`/`-Apple…` flag+value pairs) so double-clicking the
app never lands in CLI mode.

```
gtfa <doi-or-url> [-o <file-or-directory>] [-q|--quiet] [--grey-zone]
     [-h|--help] [--version]
```

- Runs the identical retrieval chain (§2.2), including the WKWebView browser
  tier — a hidden WKWebView works in a headless CLI process as long as the
  main run loop runs. Implementation: spawn the fetch in a
  `Task { @MainActor in … exit(code) }` and then block in `RunLoop.main.run()`
  (this drives both the main-actor executor and WebKit's delegate callbacks).
- **Output contract:** progress/status lines go to **stderr** (suppressed by
  `-q`); on success the saved file's absolute path is the **only line on
  stdout**. Exit codes: `0` saved, `1` not found, `64` usage error, `74` write
  error.
- `-a` / `--archive` skips the live sources: for a DOI only step 5b runs;
  for a web address only the archives (§3.5) are asked.
- `-c` / `--comments [N|all]` appends reader comments (§3.7), default 100.
- `--grey-zone` (alias `--gray-zone`) opts into the step-8 grey-zone source.
  Default off. On a legal-only miss, print the reason plus a pointer to the
  flag on stderr, so a miss never reads as "this paper does not exist".
- `-o` may be an existing directory (or any path with a trailing `/`) — the
  DOI-derived filename is appended — or an exact file path. Default: current
  directory. Tilde-expand it. Filenames are sanitized as in §4.
- The build script symlinks the app-bundle binary to `/opt/homebrew/bin/gtfa`
  (when that directory exists and is writable) so the CLI is on the PATH.
- Wire status reporting via an optional `onStatus: ((String) -> Void)?`
  callback on `ArticleFetcher`, invoked alongside every status update, so the
  CLI can stream progress without touching the UI layer.

---

## 3. Network realities the implementation MUST handle

These are the non-obvious lessons that make the difference between an app that
works and one that says "not found" on freely-available papers.

### 3.1 Validate PDFs by magic bytes, not Content-Type

Never trust the `Content-Type` header. Publishers and CDNs frequently:
- return an HTML "access denied"/challenge page **with** `Content-Type:
  application/pdf`, and
- return a genuine PDF with a wrong/missing content type.

A file counts as a PDF **iff** its first ~1 KB contains the ASCII signature
`%PDF-`. Require a minimum size (e.g. > 1 KB) too. Apply this check to every
downloaded blob before accepting it, including WebView downloads.

### 3.2 Publisher and repository defenses (why the browser tier exists)

Plain HTTP clients (`URLSession`, curl) are blocked by modern sites; a real
browser engine is not:

- **science.org (AAAS):** returns **HTTP 403 to any non-browser request**,
  including the landing page. It is behind **Cloudflare Turnstile**, an
  *interactive* CAPTCHA. A **headless** WebView **cannot** auto-solve Turnstile.
  So AAAS papers are retrieved via **PMC instead**, not from science.org
  directly. (Optional enhancement: show the WebView in a real window so the
  user can click the Turnstile checkbox once, then capture the download.)
- **PubMed Central:** PDFs are gated behind a **JavaScript proof-of-work**
  challenge (an interstitial titled "Preparing to download…" that loads a
  `pow-*.js` module, computes a token, and only then serves the PDF). A plain
  client only ever receives the interstitial HTML. A real WKWebView runs the JS
  and **passes the challenge automatically** — this is why the browser tier is
  essential and reliable.
- **Google/search:** result HTML is heavily bot-blocked and the scrapeable
  `/url?q=…` link format is largely gone. Do not rely on it.

### 3.3 The WebView PDF-download mechanism

Implement a small `WebViewFetcher` class (`@MainActor`, wraps a hidden
`WKWebView`). Two async entry points:

- `fetchPDF(from: URL, timeout ~45s) -> Data?` — loads the URL. Implement
  `WKNavigationDelegate.decidePolicyFor navigationResponse`: if the response
  MIME is `application/pdf`, return `.download`; otherwise `.allow` (so
  interstitial/challenge pages can load and run their JS). When a response or
  action **becomes a download**, set the `WKDownload`'s delegate to self;
  implement `WKDownloadDelegate` to write to a temp file and read the bytes back
  on `downloadDidFinish`. Validate with the `%PDF-` check.
- `fetchRenderedHTML(from: URL, timeout ~30s) -> String?` — loads the URL,
  waits for `didFinish`, then evaluates `document.documentElement.outerHTML` and
  returns it (used for the landing-page-via-browser step).

Critical details:
- Set a realistic Safari `customUserAgent`.
- Do **not** resolve the PDF fetch on `didFinish` — an interstitial "finishes"
  loading and only *then* redirects to the real PDF. Wait for the download or a
  timeout instead.
- When WebKit converts a navigation into a download it fires
  `didFailProvisionalNavigation` with **"Frame load interrupted"**. This is NOT
  a failure. Guard it: track a `downloadStarted` flag set the moment a download
  begins, and only treat navigation failures as real failures when no download
  has started.
- Guard the continuation against double-resume; enforce the timeout with a
  cancellable task.

### 3.4 General HTTP

- Use a browser-like `User-Agent` for scraping requests; use a
  `GTFA/1.0 (mailto:<contact>)` UA for API calls (Unpaywall, OpenAlex,
  Crossref, NCBI) as those APIs expect a contact.
- ~10–20s timeouts. Follow redirects (URLSession does by default; note the NCBI
  ID converter 301-redirects from its old `www.ncbi.nlm.nih.gov/pmc/utils/idconv`
  path to the new `pmc.ncbi.nlm.nih.gov/tools/idconv` one).
- The `.app` Info.plist must allow arbitrary loads
  (`NSAppTransportSecurity → NSAllowsArbitraryLoads = true`) since it talks to
  many hosts over mixed configs.
- **One shared `URLSession`** for the fetcher (not one per request), with
  `waitsForConnectivity = true` and a 60 s resource timeout, so a VPN
  reconnecting mid-fetch waits instead of failing every request at once.
- **429 handling.** On `429 Too Many Requests`, wait `Retry-After` (default
  3 s; give up if it asks for more than 8 s) and retry once. A host that is
  still 429 joins `rateLimitedHosts` and is not asked again for the rest of
  that fetch (otherwise every Wayback lookup pays its own backoff).

### 3.5 Web archives

**Wayback Machine.** Raw mode `https://web.archive.org/web/<ts>id_/<url>`
returns the archived bytes untouched (an archived PDF arrives as the PDF);
`<ts>` = `29991231` means "newest". But the newest capture is often a bot
wall: for `nature.com/articles/s41467-021-24241-2` the last three captures are
Akamai's 1.2 KB "Client Challenge" page, while the article is a 200 from June
2025. So pick captures with CDX (`/cdx/search/cdx?url=<exact url>&output=json
&filter=statuscode:200&fl=timestamp,digest&limit=-12`, plus `to=<ts>` for a
user-given snapshot; exact-URL queries need no key, wildcard ones do), newest
first, one per digest, skipping any whose HTML `isChallengePage` (add the
marker `<title>Client Challenge</title>`). Fall back to `29991231id_` when CDX
is unavailable. A page that is not a PDF: if it names a `citation_pdf_url`,
fetch that from Wayback; otherwise render `…/web/<ts>if_/<url>` (archived page,
links rewritten so assets load, no Wayback toolbar) in the WebView and print it
to PDF (`WKWebView.pdf(configuration:)` after scrolling to the bottom and back
so lazy images load). Some publishers opt out entirely (theatlantic.com has no
captures at all).

**archive.today** (`archive.ph/newest/<url>` redirects to the newest snapshot,
`archive.ph/<id>` or `archive.ph/<14-digit ts>/<url>`; staying on `/newest/`
means none). It puts a **reCAPTCHA** in front of every automated browser,
even from a home connection, so the headless engine never gets through. With
`interactive` set (the app), show the page in a real window (`ChallengeWindow`,
`makeKeyAndOrderFront`, never `NSApp.activate`), poll the DOM every 1.5 s, and
once the CAPTCHA markers are gone, settle 2 s and print the page. The window
uses the default website data store the hidden engine shares, so the clearance
lasts across later fetches. In the CLI, record the reason (with the URL to open)
and move on to Wayback.

The same window serves **Sci-Hub**: when every mirror fails and at least one
only served a CAPTCHA page, the app shows the first such mirror page; once it
holds a PDF link (or no CAPTCHA), the usual Referer download runs.

While a ChallengeWindow is open, `ChallengeAlert` puts a floating card in the
top-right corner of the screen: a non-activating `NSPanel` at `.statusBar`
level on every Space, with Solve and Skip buttons, plus a Dock bounce if GTFA
isn't frontmost. **Solve** activates GTFA and brings the window forward (the
user clicked, so activating is allowed). **Skip** closes the window. The card
goes away when the window does. It is not a `UNUserNotification`, because Do
Not Disturb hides those.

Order for a web page: archive.today first (it saves the page as a reader saw
it, paywall usually lifted), then Wayback. File name `<host> - <page title>.pdf`.

### 3.6 VPNs

Measured 2026-11-26 on a commercial WireGuard VPN against a home fibre line: the
publishers, APIs and PMC behaved the same (publishers 403 plain clients either
way; the WebView tiers still worked); every request was 0.3–0.8 s slower.
What broke was **IP reputation on shared exit IPs**: web.archive.org answered
some VPN servers with 429 on every request, whatever the User-Agent, and
served others normally. Cloudflare and archive.today
also score VPN exits worse, making interactive challenges more likely. So:

- Detect a VPN by asking the kernel which interface would carry traffic to a
  public IP (UDP `connect` + `getsockname`, match the source address to an
  interface) and checking whether it is a tunnel (`utun`, `ipsec`, `ppp`,
  `tun`, `tap`, `wg`). Not the "primary interface": WireGuard VPNs leave en0 primary
  and routes `0/1` + `128/1` through its utun. Not "any utun is up": macOS
  keeps several, and split tunnels carry only their subnet.
- When a fetch fails with `rateLimitedHosts` non-empty, say which host
  throttled the connection, and, on a VPN, that the shared exit IP is why
  and what to do (switch server, VPN off for this fetch, or exclude GTFA via
  split tunneling). A Cloudflare reason on a VPN gets the same note.

### 3.7 Reader comments

Providers, in this order: NYT (`Comments.swift`); the sites in
`CommentsSites.swift` (Guardian, Daily Mail, Fox News, NY Post, Ars
Technica); a Hacker News item link (`CommentsHN.swift`); then, for any other
web link, the HN discussion of that link with the most comments (Algolia
search by URL). The endpoints and how to find each thread ID are in the
table at the top of `CommentsSites.swift` (all measured 2026-11-26, no
key, no login). Notes:
- Fox's `best` list holds only comments that already have a score, so all
  comments are fetched and ranked by `score` locally.
- NY Post (OpenWeb) needs a guest token: POST `/v1.0.0/guests/token`.
- Ars is HTML. Class lists carry runs of spaces. The post date is the
  `<time>` with `itemprop="datePublished"` (other `<time>` tags in a post
  are the author's join date).
- The Washington Post (Coral, `CommentsWaPo.swift`) and WSJ (OpenWeb) refuse
  plain clients. `PageScript` opens the article in a hidden WKWebView and
  runs the comment request from inside the page, the same request the
  page's own panel makes, with its real origin and cookies. WaPo: a Coral
  GraphQL `story(url:)` query with `REPLIES_DESC`, because like counts are
  hidden (always 0). WSJ: read `sp_…` and `parsely-post-id` from the page,
  then the same OpenWeb path as the NY Post.
- Never spoof an Origin, Referer or crawler user agent from a plain client.
  The permission classifier refuses it, and the in-page route makes it
  unnecessary.
- Reddit is not supported, by decision (2026-11-27). It refuses plain
  clients, and even from inside its own thread page `/….json` answers 403
  (old.reddit.com demands a login). Getting past that would be evasion, not
  reading what the page shows, so don't add it.

The PDF layout is shared. Each thread carries its own heading, pick label,
like word and sort note. Replies nest up to 3 indent levels.

#### NYT

The NYT's comment panel reads from
`https://www.nytimes.com/svc/community/V3/requestHandler?url=<article>&method=get&commentSequence=0&offset=<n>&limit=<≤100>&includeReplies=true&sort=reader&cmd=GetCommentsAll`.
This needs no key and no login. (The keyed public Community API is
retired.)

What it returns, measured 2026-11-26:
- Top-level comments, most recommended first.
- Each comment carries its first 3 replies inline.
- Totals in `totalCommentsFound` and `totalParentCommentsFound`.
- Bodies are light HTML.
- Articles with comments closed or never opened return 0. Many 2025–26 pieces do (`communityCommentsSummary.commentsEnabled: false` in the page).

The article is picked out of the input by regex, so an archive link to an
NYT story works too.

`fetchPDF` = `fetchArticle`, then `addComments`:
- The comments are laid out with TextKit 1 over paginated US Letter pages (name, location, date, recommendations, NYT Pick, body, indented replies, "+ N more replies").
- They are appended with PDFKit.
- If the article fails, the comments are saved alone as `<host>_<slug> - comments.pdf`.

The app has a remembered checkbox (`@AppStorage includeComments`, 100 comments).

---

## 4. User interface (SwiftUI)

A single fixed ~600×550 window, dark themed.

- A rounded dark card containing:
  - Big bold title **"GTFA"** in the accent blue (`RGB ≈ 0.23, 0.56, 0.82`),
    subtitle **"Get The F***ing Article"** in gray.
  - A single text field, placeholder **"Enter DOI, article URL, or archive link"**. Submitting
    (Return) or clicking the button starts the fetch. Disabled while loading.
  - A small unobtrusive checkbox **"Also try Sci-Hub if nothing legal is
    found"**, unchecked at every launch and deliberately NOT persisted, so
    reaching for the grey zone stays a per-fetch decision.
  - A primary button labeled **"Get Article"** (**"Fetching…"** while busy),
    accent-blue, full width.
  - An indeterminate linear `ProgressView` shown only while loading.
  - A status line bound to the fetcher's `status` string. Color it green while
    it contains "Found"/"Downloading"/"Saved:", red for "failed"/"not found"/
    "Error", gray otherwise.
  - A large green checkmark (✓) that appears on success.
- A footer showing **"Saving to: <folder>"** with a **Change** button that opens
  a folder picker (`fileImporter`, folders only). Default folder: the user's
  Downloads directory.

State/architecture:
- An `@Observable @MainActor` class `ArticleFetcher` exposes `status: String`
  and `isLoading: Bool`, plus `func fetchPDF(doi:) async -> (Data, String)?`
  returning the PDF bytes and the suggested filename.
- The view calls `fetchPDF`, and on success writes the data to
  `<downloadFolder>/<sanitized filename>`. Sanitize the filename to
  alphanumerics plus `._- ` and ensure a `.pdf` suffix. Show "Saved: <name>" and
  the checkmark; on failure show "Article not found."

---

## 5. Packaging (build script)

A `build_app.sh` that:
1. `swift build -c release`.
2. Assembles `dist/GTFA.app/Contents/{MacOS,Resources}`.
3. Copies the built binary to `Contents/MacOS/GTFA`.
4. Copies `Resources/AppIcon.icns` into `Contents/Resources/`.
5. Writes `Info.plist` with: `CFBundleName`/`CFBundleDisplayName` = GTFA,
   `CFBundleIdentifier` = `com.gtfa.app`, `CFBundleExecutable` = GTFA,
   `CFBundleIconFile`/`CFBundleIconName` = `AppIcon`, `CFBundlePackageType` =
   `APPL`, `LSMinimumSystemVersion` = 14.0, `NSHighResolutionCapable` = true,
   `NSPrincipalClass` = `NSApplication`, and the ATS arbitrary-loads key from
   §3.4.
6. Ad-hoc code-signs: `codesign --force --deep --sign - dist/GTFA.app`.
7. Stamps `CFBundleVersion` with the build date (`YYYY.MM.DD.HHMM`) and shows it
   in the window footer as `build <stamp>`.
8. **Installs to `/Applications/GTFA.app`** and renames any stale duplicate
   bundle (`../dist/GTFA.app` next to the repo, `~/Applications/GTFA.app`) to
   `.app.retired-<timestamp>`. This is not cosmetic: a January PyInstaller
   bundle kept being launched from Spotlight long after the Swift rewrite, so
   fixes appeared not to work while the CLI on the same machine succeeded.

### App icon

A macOS-style rounded-square ("squircle", corner radius ≈ 22.37% of the tile)
with a **vertical blue gradient** background, a **white article page** bearing a
folded top-right "dog-ear" corner and a few text lines (a blue "title" line plus
gray body lines), and a **green circular download badge** with a white
down-arrow at the lower right. Render at 1024×1024 (supersample for smooth
edges), then produce a standard `.iconset` (16→512 at 1x and 2x) and compile to
`AppIcon.icns` with `iconutil -c icns`.

---

## 6. File layout

```
Package.swift                 // SPM manifest, macOS v14, one executableTarget "GTFA"
Sources/GTFA/
  GTFAApp.swift               // @main entry (GUI vs CLI branch, §2.3) + the App scene
  ContentView.swift           // the UI in §4
  ArticleFetcher.swift        // the retrieval chain §2 + helpers §3
  WebViewFetcher.swift        // the WKWebView PDF/HTML fetcher §3.3
  CLI.swift                   // the headless command-line mode §2.3
  Archives.swift              // Wayback Machine + archive.today §3.5
  NetworkInfo.swift           // VPN detection §3.6
  ChallengeAlert.swift        // floating "solve the CAPTCHA" card §3.5
  Comments.swift              // reader comments: model, PDF, NYT §3.7
  CommentsSites.swift         // Guardian, Daily Mail, Fox, NY Post, Ars §3.7
  CommentsHN.swift            // Hacker News §3.7
  CommentsWaPo.swift          // Washington Post (Coral, in-page) §3.7
  PageScript.swift            // run JS inside a page in hidden WebKit §3.7
Resources/
  AppIcon.icns                // §5 icon
build_app.sh                  // §5 packaging
```

---

## 7. Ethical / scope note

The app aggregates already-existing open-access and interlibrary sources. It is
intended for retrieving articles the user is entitled to read (open access, or
via their own institutional access). Keep the contact emails in API calls real
and honest, respect the APIs' rate expectations, and don't add mass-download or
scraping-at-scale behavior.

**On the grey-zone tier.** Sci-Hub redistributes paywalled articles without the
publisher's permission, which is unlawful in a number of jurisdictions. It is
therefore last in the chain and off unless explicitly requested, and that
default must not be quietly reversed: if it ran first, a user with no interest
in it would receive infringing copies of papers that were freely and legally
available one tier down. Keep it opt-in, keep it last, and keep the opt-in
per-invocation rather than a sticky preference.

