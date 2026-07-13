# GTFA — Get The F***ing Article

A tiny, one-button macOS app: paste a paper's **DOI or article URL**, get the
**PDF**. It tries open-access sources, publisher endpoints, PubMed Central, and
Sci-Hub, and uses a real browser engine (WebKit) to get past the bot blocks and
JavaScript challenges that defeat ordinary downloaders.

![app icon](Resources/icon_1024.png)

## Why

Getting a PDF from a DOI usually means fighting 403s, Cloudflare challenges, and
"Preparing to download…" walls. GTFA automates the whole fallback chain so you
don't have to.

## Features

- Accepts a bare DOI, a `doi.org` link, or a full publisher URL with tracking
  junk (it extracts the DOI for you).
- Ordered fallback across Sci-Hub, publisher-direct, Unpaywall, OpenAlex,
  PubMed Central, a **WebKit browser tier**, and web search.
- Solves PubMed Central's JavaScript proof-of-work gate automatically via an
  embedded `WKWebView`.
- Validates real PDFs by magic bytes, so you never save a disguised error page.
- No accounts, no dependencies — system frameworks only.

## Download (no build needed)

Grab the latest **`GTFA.app.zip`** from the
[**Releases**](https://github.com/titojankowski/gtfa/releases) page, unzip it,
and drag `GTFA.app` to your Applications folder.

### First launch

The app is free and open-source but **not notarized by Apple**, so the first
time you open it macOS will warn that it's from an unidentified developer. This
is expected. To open it:

- **Right-click** (or Control-click) `GTFA.app` → **Open** → **Open** in the
  dialog. You only need to do this once; afterwards it opens normally.

If macOS says the app is *"damaged and can't be opened"* (this happens with
downloaded, un-notarized apps), clear the quarantine flag once from Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/GTFA.app
```

## Build it yourself

Requires macOS 14+ and the Swift toolchain (Xcode or Command Line Tools).

```bash
./build_app.sh
open dist/GTFA.app
```

To run without bundling:

```bash
swift run
```

## How it works / rebuilding from scratch

[`CLAUDE.md`](CLAUDE.md) is a complete, self-contained specification — an LLM or
a developer can rebuild the entire app from that file alone, including the exact
source-fallback ordering and all the network quirks (science.org's Turnstile,
PMC's proof-of-work, PDF magic-byte validation, the WebView download mechanism).

## A note on access

GTFA aggregates open-access and interlibrary sources plus Sci-Hub. Use it to
retrieve articles you're entitled to read.

## License

MIT — see [`LICENSE`](LICENSE).
