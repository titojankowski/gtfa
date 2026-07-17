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
- **Doubles as a CLI** (`gtfa`) so scripts and other programs can fetch PDFs.

## Command-line use

The app binary is also the `gtfa` command (`build_app.sh` symlinks it into
`/opt/homebrew/bin` when possible):

```bash
gtfa 10.1126/sciadv.adx3012                 # save to current directory
gtfa "https://doi.org/10.1371/..." -o ~/Papers/   # save into a directory
gtfa 10.1073/pnas.2306987120 -o paper.pdf -q      # exact filename, no progress
```

Progress streams to stderr; on success the saved file's absolute path is the
only line on stdout, so it composes cleanly:

```bash
open "$(gtfa -q 10.1126/sciadv.adx3012 -o ~/Downloads/)"
```

Exit codes: `0` saved, `1` not found, `64` usage error, `74` write error.
The CLI runs the full fallback chain including the WebKit browser tier — no
window is shown.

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
