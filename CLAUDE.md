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
choice. It exists because getting a PDF from a DOI normally means fighting
paywalls, bot blocks, and login walls.

- **Platform:** macOS 14+ (Sonoma), Apple Silicon and Intel.
- **Language / UI:** Swift + SwiftUI, built as a Swift Package (SPM) executable
  target, then wrapped into a `.app` bundle by a shell script.
- **No dependencies.** Foundation, SwiftUI, WebKit, OSLog only — all system
  frameworks. Do not add third-party packages.
- **Single-window, single-purpose.** No preferences window, no accounts.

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

### 2.2 Retrieval strategy — ordered fallback chain

Try each source in order; the first that yields a **valid PDF** wins. Update a
visible status string before each step so the user sees progress. The ordering
puts fast/free/no-JS sources first and the expensive browser engine last.

1. **Sci-Hub.** Try a list of mirrors (`sci-hub.se`, `.st`, `.ru`, `.ee`,
   `.ren`). For each, GET `<mirror>/<doi>`. If the response is already a PDF,
   done. Otherwise parse the HTML for the embedded PDF: look for
   `<iframe id="pdf" src=…>`, `<embed type="application/pdf" src=…>`, any
   `<a href="….pdf">`, or plausible external links (containing `pdf`,
   `article`, or `openalex`). Resolve protocol-relative (`//…`) and
   root-relative (`/…`) URLs against the mirror, then download.

2. **Publisher-direct (plain HTTP).** For DOIs whose prefix maps to a known
   publisher PDF URL pattern, try it directly. Known patterns:
   - PNAS (`10.1073`): `https://www.pnas.org/doi/pdf/<doi>`
   - AGU/Wiley (`10.1029`): `https://agupubs.onlinelibrary.wiley.com/doi/pdfdirect/<doi>` and `/doi/pdf/<doi>`
   - Wiley (`10.1002`): `https://onlinelibrary.wiley.com/doi/pdfdirect/<doi>`

3. **Landing-page scrape (plain HTTP).** GET `https://doi.org/<doi>` following
   redirects. If it resolves to a PDF, done. Otherwise, in the HTML:
   - Follow a `<meta http-equiv="refresh">` redirect if present. Handle
     `Redirect=` query params and relative URLs.
   - Detect Elsevier/Cell PII pattern `/pii/(S[0-9A-Z]{16})` and guess the
     PDF URL by reformatting the PII (`Sxxxxx-xxxx(xx)xxxxx-x`) into
     `<base>/pdf/<formatted>.pdf`.
   - Look for `<meta name="citation_pdf_url" content="…">` (the Highwire
     standard) and download that.

4. **Unpaywall.** GET `https://api.unpaywall.org/v2/<doi>?email=<contact>`
   (an email is required by their API; use a real contact address). Parse JSON.
   Try `best_oa_location.url_for_pdf`, then every `oa_locations[].url_for_pdf`.
   NOTE: many OA records have `is_oa: true` but `url_for_pdf: null` and only a
   landing `url` — those are handled by the browser tier below, not here.

5. **OpenAlex.** GET `https://api.openalex.org/works/https://doi.org/<doi>`.
   Collect PDF URLs from `best_oa_location.pdf_url`, `primary_location.pdf_url`,
   and every `locations[].pdf_url`; try each.

6. **PubMed Central (plain HTTP).** Resolve the DOI to a PMCID via the NCBI ID
   converter (current endpoint:
   `https://pmc.ncbi.nlm.nih.gov/tools/idconv/api/v1/articles/?tool=<t>&email=<e>&ids=<doi>&format=json`).
   Then fetch the article page `https://pmc.ncbi.nlm.nih.gov/articles/<pmcid>/`
   and read its `citation_pdf_url`. Attempt a plain download (this will usually
   FAIL — see §3.2 — but it's cheap to try).

7. **Browser-engine tier (the key robustness layer — see §3).** Using a headless
   WKWebView that runs JavaScript and carries real browser cookies/headers:
   1. Known publisher PDF endpoints that 403 plain clients, keyed by DOI prefix:
      - AAAS / Science / Science Advances (`10.1126`): `https://www.science.org/doi/pdf/<doi>?download=true`
      - PNAS (`10.1073`): `https://www.pnas.org/doi/pdf/<doi>?download=true`
      - Wiley/AGU (`10.1002`, `10.1029`): `https://onlinelibrary.wiley.com/doi/pdfdirect/<doi>?download=true`
      - ACS (`10.1021`): `https://pubs.acs.org/doi/pdf/<doi>`
   2. **PMC via the browser** (resolve PMCID as in step 6, get its
      `citation_pdf_url`, download it through the WebView). This solves PMC's
      JavaScript proof-of-work gate and is the single most reliable path for
      recent open-access papers.
   3. **Landing page via the browser:** load `https://doi.org/<doi>` in the
      WebView, let JS run, read the rendered DOM's `citation_pdf_url`, and
      download that PDF through the WebView too.

8. **Web search (weak, last resort).** Scrape a search engine for
   `"<doi>" filetype:pdf`, then, if that fails, look up the title via Crossref
   (`https://api.crossref.org/works/<doi>` → `message.title[0]`) and search
   `"<title>" filetype:pdf`. Only accept results whose URL contains `pdf`.
   (Search-engine HTML scraping is fragile and often blocked; treat as bonus.)

If every source fails, show "Article not found."

### 2.3 Command-line interface

The same binary doubles as a CLI so other programs can use the fetch chain.
Entry point: a plain `@main` type whose `static func main()` inspects
`CommandLine.arguments` — with no user arguments it calls the SwiftUI
`App.main()`; with arguments it runs headless. Filter out Finder/`open` launch
flags (`-psn_…`, and `-NS…`/`-Apple…` flag+value pairs) so double-clicking the
app never lands in CLI mode.

```
gtfa <doi-or-url> [-o <file-or-directory>] [-q|--quiet] [-h|--help] [--version]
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

---

## 4. User interface (SwiftUI)

A single fixed-size window, ~600×550, dark themed.

- A rounded dark card containing:
  - Big bold title **"GTFA"** in the accent blue (`RGB ≈ 0.23, 0.56, 0.82`),
    subtitle **"Get The F***ing Article"** in gray.
  - A single text field, placeholder **"Enter DOI or article URL"**. Submitting
    (Return) or clicking the button starts the fetch. Disabled while loading.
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
6. (Recommended) ad-hoc code-sign: `codesign --force --deep --sign - dist/GTFA.app`.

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
Resources/
  AppIcon.icns                // §5 icon
build_app.sh                  // §5 packaging
```

---

## 7. Ethical / scope note

The app aggregates already-existing open-access and interlibrary sources plus
Sci-Hub. It is intended for retrieving articles the user is entitled to read
(open access, or via their own institutional access). Keep the contact emails in
API calls real and honest, respect the APIs' rate expectations, and don't add
mass-download or scraping-at-scale behavior.
