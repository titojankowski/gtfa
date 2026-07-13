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
and drag `GTFA.app` to your Applications folder, then double-click to open.

The app is **signed and notarized by Apple**, so it opens normally — macOS may
show a one-time "downloaded from the internet, are you sure you want to open it?"
prompt; just click **Open**. Requires macOS 14 (Sonoma) or later.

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
