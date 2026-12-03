# Siphon ⚡️

A high-performance, native macOS media extractor & downloader powered by `yt-dlp` and `FFmpeg`. Engineered with advanced anti-bot bypass mechanisms for Cloudflare, YouTube, and 1,000+ protected video streaming sites.

<div align="center">
  <img src="assets/app_screenshot_dark.png?v=1" alt="Siphon main window in dark mode" width="880" style="border-radius: 12px; box-shadow: 0 10px 30px rgba(0,0,0,0.3);" />
  <img src="assets/app_screenshot.png?v=4" alt="Siphon main window in light mode" width="880" style="border-radius: 12px; box-shadow: 0 10px 30px rgba(0,0,0,0.3);" />
  <p>
    <a href="https://github.com/marspater/jolly-hopper/releases/latest"><img src="https://img.shields.io/badge/version-v5.5.0-6366f1?style=flat&labelColor=18181b&logo=swift&logoColor=white" alt="Version 5.5.0" /></a>
    <a href="https://github.com/marspater/jolly-hopper/releases/latest"><img src="https://img.shields.io/badge/platform-macOS%2015%2B-0284c7?style=flat&labelColor=18181b&logo=apple&logoColor=white" alt="Platform macOS 15+" /></a>
    <a href="https://github.com/marspater/jolly-hopper/blob/main/SUPPORTED_SITES.md"><img src="https://img.shields.io/badge/sites-1000%2B-10b981?style=flat&labelColor=18181b&logo=safari&logoColor=white" alt="Supported Sites" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-8b5cf6?style=flat&labelColor=18181b" alt="License GPL-3.0" /></a>
  </p>
  <p>
    <a href="https://ko-fi.com/marspater"><img src="https://ko-fi.com/img/githubbutton_sm.svg" height="30" alt="Support me on Ko-fi" /></a>
  </p>
</div>

---

## ✨ Highlights & Features

- 💾 **Durable queue recovery**: Queued and running jobs are persisted atomically across state changes so interrupted work can be recovered with one click after unexpected exits or crashes.
- 🔐 **Credential-free browser handoff**: Safari, Chrome-family, and Firefox integrations pass browser identity without putting raw cookies into custom URLs. Session state is scoped to validated origins and private-network deep links are rejected.
- ♻️ **Reliable pause, resume, and cancellation**: Per-download scratch storage preserves resumable partial data, while executor ownership remains intact until process teardown actually finishes.
- 🛡️ **Hardened update trust chain**: App updates are checked against an Ed25519-signed release manifest, dependencies are pinned by SHA-256, and installs keep rollback protection, stale-operation guards, and explicit exclusion between yt-dlp replacement and active downloads.
- 🧱 **Public-network boundary for browser links**: Downloads that arrive from a browser extension run through a local egress proxy that refuses private, loopback, and reserved addresses at connection time, including after redirects.
- 🌐 **Protected-site recovery**: Hardened site-specific extraction keeps browser cookies, user agents, origins, signed streams, and CDN boundaries coherent.
- 💧 **Native macOS presentation**: Liquid Glass surfaces on one Display P3 palette, Geist type throughout, a status strip that only animates while downloading, downloads kept in arrival order with Recent newest first, a layered app icon, and accessible light/dark contrast.
- 🧭 **Explicit runtime ownership**: Download queueing, execution, app-level update state, shutdown, and browser ingress now have documented ownership boundaries and regression coverage.
- 🎯 **Broad extraction & media control**: yt-dlp-backed support for 1,000+ sites, quality/codec presets, playlists, subtitles, SponsorBlock, FFmpeg processing, and fast browser-triggered downloads.

For release-by-release details, see [CHANGELOG.md](CHANGELOG.md).

---

## 💻 Installation

### Homebrew (Recommended) 🍺

Install Siphon from this repository as a custom Homebrew tap:

```bash
brew tap marspater/jolly-hopper https://github.com/marspater/jolly-hopper.git
brew install --cask marspater/jolly-hopper/siphon
```

The explicit repository URL is required because this project repository is not named with Homebrew's `homebrew-` tap prefix.

To update in the future:
```bash
brew update
brew upgrade --cask marspater/jolly-hopper/siphon
```

---

### Manual Installation 📦

1. Download the latest `.dmg` release from the [Releases](https://github.com/marspater/jolly-hopper/releases) page.
2. Drag **Siphon** into your `/Applications` directory.
3. If macOS Gatekeeper alerts on first open:
```bash
xattr -cr /Applications/"Siphon.app"
```

---

### Browser Extensions 🌐

Integrate Siphon directly into your favorite web browser for 1-click video downloads:
- **Chrome / Brave / Edge / Helium**: Navigate to `chrome://extensions`, enable **Developer Mode**, and click **Load Unpacked** pointing to `SiphonExtension_Chrome`.
- **Safari**: Turn on **Show features for web developers** in Safari > Settings > Advanced, then use Develop > Developer Settings > **Add Temporary Extension** and choose `SiphonExtension_Safari`. Safari keeps a temporary extension until it quits.
- **Firefox**: Load `SiphonExtension_Firefox` in `about:debugging#/runtime/this-firefox`.

Extensions hand Siphon only the page URL and which browser to read cookies from, never the cookies themselves. To use **Safari** cookies (for sites that need a signed-in session), grant Siphon **Full Disk Access** in System Settings > Privacy & Security, then relaunch Siphon. Without it, Siphon skips Safari cookies for the rest of the session and downloads without them.

---

## 🛠️ Technical Stack & Architecture

- **Language**: Swift 6.0 (Strict Concurrency & Sendable thread safety), SwiftUI, AppKit
- **Extraction Engine**: Custom `yt-dlp` process coordinator
- **Media Transcoder**: Native `FFmpeg` & `FFprobe` 9.1 (`arm64` / `x86_64`, static builds by [Martin Riedl](https://ffmpeg.martin-riedl.de))
- **Logging & Diagnostics**: Centralized structured `LoggerService` & os_log tracing
- **Target OS**: macOS 15.0 (Sequoia) through macOS 27+

## 🔧 Building from Source

Requires Xcode 26 or later (the macOS 26 SDK for Liquid Glass and the Icon Composer app icon); the app still runs on macOS 15. Open `Siphon.xcodeproj` and run the **Siphon** scheme, or run the test suite from the command line:

```bash
xcodebuild test -project Siphon.xcodeproj -scheme Siphon -testPlan All -destination 'platform=macOS' \
  -configuration TestDebug MACOSX_DEPLOYMENT_TARGET=15.0 \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
```

Siphon downloads its pinned builds of `yt-dlp`, `FFmpeg` and `FFprobe` on first launch and verifies each against its SHA-256 before use. The `yt-dlp` build is the Siphon fork, published as a `ytdlp-<version>` pre-release on this repository's [Releases](https://github.com/marspater/jolly-hopper/releases) page. Contributor and agent rules live in [AGENTS.md](AGENTS.md).

## 🧭 Architecture

Runtime ownership, cancellation guarantees, dependency-update exclusion, and browser-extension ingress are documented in [ARCHITECTURE.md](ARCHITECTURE.md).

## 🎨 Design language

The UI system, motion rules, accessibility expectations, and Liquid Glass policy
are documented in [DESIGN_LANGUAGE.md](DESIGN_LANGUAGE.md).

---

## ⚖️ License

Distributed under the **GNU General Public License v3.0**. See [LICENSE](LICENSE) for details.

Developed & Maintained by **[marspater](https://github.com/marspater)**
