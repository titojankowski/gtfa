# GTFA — Get The F***ing Article

A tiny, one-button macOS app: paste a paper's **DOI or article URL**, get the
**PDF**. It tries open-access sources, publisher endpoints and PubMed Central,
and opens pages in a real browser engine (WebKit) when a site only works
in a browser.

By default it only uses sources that are free to redistribute the article —
open access, the publisher's own copy, or a copy the author was entitled to
post. Sci-Hub is available but **opt-in**: `--grey-zone` on the CLI, or a
checkbox in the app.

![app icon](Resources/icon_1024.png)

## Why

Getting a PDF from a DOI usually means clicking through several sites to find
the free copy, then waiting on "Preparing to download…" pages. GTFA checks
the usual places in order so you don't have to.

## Features

- Accepts a bare DOI, a `doi.org` link, or a full publisher URL with tracking
  junk (it extracts the DOI for you).
- Ordered fallback across publisher-direct, Unpaywall, OpenAlex,
  PubMed Central, a **WebKit browser tier**, and web search.
- Opens PubMed Central's download page in an embedded browser
  (`WKWebView`), because PMC only serves PDFs to browsers that run its page.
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

To also try Sci-Hub once every legal source has failed:

```bash
gtfa --grey-zone 10.1016/j.atmosres.2013.10.025
```

Without the flag, a paper with no openly licensed copy exits `1` and says so
explicitly, rather than implying the article doesn't exist.

### Web archives (archive.org, archive.is)

GTFA also gets pages from the **Wayback Machine** and **archive.today**:

```bash
gtfa 'https://www.nytimes.com/2008/11/05/us/politics/05campaign.html'   # a page with no DOI: newest archived copy, saved as a PDF
gtfa 'https://web.archive.org/web/2025/https://www.nature.com/articles/s41467-021-24241-2'  # that exact snapshot
gtfa 'https://archive.ph/XXXXX'                                           # an archive.today snapshot
gtfa --archive 10.5194/acp-21-14507-2021                                  # skip the live site, archives only
```

For papers, the Wayback Machine is also a step in the normal chain: it finds
archived copies of publisher PDFs that have moved, died, or gone behind a
wall. GTFA skips archived bot-check pages and picks the newest real capture.

archive.today shows every automated browser a CAPTCHA. The app opens it in a
window for you to tick, then carries on by itself. The CLI says where to open
it and falls back to the Wayback Machine.

When a CAPTCHA is waiting (archive.today, or a Sci-Hub mirror when no
other mirror worked), the app shows a small card in the top-right corner of
the screen with **Solve** and **Skip** buttons, so the check isn't missed
behind other windows.

### Reader comments

```sh
gtfa https://www.nytimes.com/2024/11/06/us/politics/trump-wins-presidency.html --comments
gtfa <article link> --comments 300     # or: --comments all
gtfa "https://news.ycombinator.com/item?id=16582136" --comments
```

Supported: The New York Times, The Washington Post, The Wall Street
Journal, The Guardian, Daily Mail, Fox News, New York Post, Ars Technica and
Hacker News threads. For the Post and WSJ, GTFA opens the article in its
built-in browser to read the comments. For any other link, GTFA saves the
Hacker News discussion of it if there is one. Reddit isn't supported.

This adds the most-recommended reader comments, each with its top replies,
as extra pages after the article (default 100). If the article itself can't
be had, the comments are saved on their own. In the app, tick "Add reader
comments". Many recent pieces have comments turned off; GTFA then says so
and saves just the article.

### On a VPN

VPN exit IPs are shared by many people, so some sites throttle them. On
some VPN servers, the Wayback Machine answers with `429 Too Many
Requests` on every request. GTFA backs off once, then stops asking that site
for the rest of the fetch. If that's why nothing was found, it says so and
names the site. Fixes, best first: exclude GTFA from the VPN (split
tunneling), switch to another VPN server, or turn the VPN off for that fetch.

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

GTFA aggregates open-access and interlibrary sources. Use it to retrieve
articles you're entitled to read.

Sci-Hub sits behind the `--grey-zone` opt-in because it redistributes paywalled
articles without the publisher's permission, which is unlawful in a number of
jurisdictions. Running it last also means a legal copy always wins when one
exists — with it first, you'd get an infringing copy of a paper that was freely
and legally available one tier down.

## License

MIT — see [`LICENSE`](LICENSE).
