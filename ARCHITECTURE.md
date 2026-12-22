# Siphon Architecture

This document records the runtime ownership boundaries and lifecycle guarantees that are easy to break accidentally in a downloader. It is intentionally narrower than a full code tour.

## Modules and targets

| Target | Kind | Holds |
| --- | --- | --- |
| `Siphon` | App | UI, `AppState`, download execution, yt-dlp integration, the egress proxy, cookies, app updates |
| `SiphonCore` | Static framework | Download model and options, media value types and format ranking, `DownloadQueue`, `QueueRecoveryStore`, `DownloadHistoryStore`, `DownloadURLValidator`, `LogSanitizer`, `Signposts`, `UserDefaultsKeys` |
| `siphon-pgrp` | Command-line tool | Process-group helper, copied into `Contents/Helpers/` |
| `SiphonTests` | Unit tests, hosted in the app | App behaviour, including process, proxy and updater tests |
| `SiphonCoreTests` | Unit tests, not hosted | `SiphonCore` only; runs in parallel |
| `SiphonUITests` | UI tests | Smoke and launch-performance tests against a temporary state root |

Dependencies point one way: the app imports `SiphonCore`, and `SiphonCore` imports only Foundation, Combine and `os`, never AppKit, SwiftUI or WebKit. Core code logs through an injected `CoreLogSink`, which defaults to `CoreLog.unified` and is `LoggerService.coreSink` in the app.

The updater trust root (`UpdateVerifier`), `SecureCookieFile` and `EgressProxyServer` stay in the app on purpose. See `docs/xcode-migration-baseline.md`.

The browser extensions and the `server/` companion service are outside the Xcode project.

## Runtime ownership

```mermaid
flowchart TD
    Browser[Browser extension] --> URL[Custom URL ingress]
    URL --> Validation[External target validation]
    Validation --> AppState[AppState]
    AppState --> AddUI[Add Download UI]
    AppState --> Fast[Fast download]

    SiphonApp --> AppState
    SiphonApp --> DownloadManager

    DownloadManager --> History[Download history]
    DownloadManager --> Queue[DownloadQueue]
    DownloadManager --> Recovery[QueueRecoveryStore]
    DownloadManager --> Executor[DownloadExecutor]
    Executor --> Ytdlp[YtdlpService facade]
    Ytdlp --> Proxy[EgressProxyServer]
    Ytdlp --> Runner[YtdlpProcessRunner]
    Runner --> Pgrp[siphon-pgrp]
    Pgrp --> Tools[yt-dlp / FFmpeg / FFprobe]
    Tools --> Proxy

    AppState --> ReleaseNotes[ReleaseNotesService]
    AppState --> DependencyUpdates[DependencyUpdateCoordinator]
    DependencyUpdates --> Ytdlp

    UpdateChecker --> UpdateDownloader
    UpdateChecker --> UpdateVerifier
    UpdateChecker --> UpdateInstaller
```

`DownloadQueue`, `QueueRecoveryStore` and the history store live in `SiphonCore`. The other boxes are in the app.

### Application state

`AppState` owns application-level presentation state and coordination for release notes and dependency updates. Views and app commands observe that state directly.

`DownloadManager` owns download history, queue admission, durable queue recovery, download lifecycle, and the executor. It does not own release-note or dependency-update presentation state.

### Execution ownership

`DownloadExecutor` is the only writer of active task and process-controller ownership. `DownloadManager` exposes read-only execution state and counts rather than task handles.

Stopping or pausing a download requests cancellation. It does not mean the underlying task or process has finished. Executor ownership remains active until `executeDownload` unwinds and its cleanup runs.

The normal cleanup path releases the queue slot, removes task/controller ownership, releases the reserved output path, cleans owned temporary files when appropriate, and notifies the manager that execution finished.

`YtdlpProcessRunner` launches each tool through `siphon-pgrp`, which makes the tool the leader of its own process group, so cancellation can stop the whole tree without touching Siphon's group. Signals are sent only while the PID still has the start time first recorded for it, so a reused PID is never hit. Because a tool's group outlives a crashed app, startup reaps managed tools that launchd has adopted (`reapOrphanedProcesses`).

### Durable queue recovery

`QueueRecoveryStore` persists active jobs (`.queued`, `.fetching`, `.downloading`, `.processing`) atomically whenever download state, queue order, or job membership changes.

- Active job metadata (URLs, titles, options, progress, scratch directory paths) is encoded and written atomically to `Application Support/Siphon/queue_recovery.json`. Raw cookies, raw user agents, and arbitrary extra arguments are redacted; the validated non-secret browser-source identifier is retained so protected-site recovery does not silently switch browser profiles.
- Scratch paths are accepted only when they point to Siphon-owned `siphon_scratch_*` directories directly under the process temporary directory. Cleanup refuses any unowned path.
- Paused-job history stores the validated scratch path and non-secret browser-source identifier so pause → quit → reopen → resume can continue partial work against the same browser profile across a clean restart. Raw cookies and raw user agents remain ephemeral.
- Terminal shutdown (`DownloadManager.shutdown()`) records `isCleanShutdown = true`, preventing false-positive recovery prompts across clean application exits.
- If the application process terminates abruptly (crash, SIGKILL, power loss), the uncompleted snapshot remains marked as interrupted. On subsequent launch, `DownloadManager.initialize(...)` detects the interrupted jobs and prompts the user in `ContentView` to restore them back to `.queued` state (preserving per-job scratch directories) or discard them cleanly.

### Recovery and partial-job warnings

Recovered jobs whose advanced arguments were removed are held paused until the user re-enters them or explicitly continues without them. A non-secret review marker survives both recovery and history persistence; argument values remain ephemeral. Recovery write failures appear as a non-blocking warning with a retry action and clear after a successful write. Held restored jobs are committed to history before the interrupted snapshot is replaced.

Partially failed playlists retain their completed output paths but enter Failed with a retry action. Playlist retries skip existing files rather than overwriting completed entries, unless the user explicitly chose overwrite. Partial-failure markers survive history restoration, including migration of older completed-with-error records.

Filename collisions are action-required jobs: they appear in Recent (not Queue or its count) until the user chooses overwrite, a new name, or removal, and history trimming never evicts them. They are never admitted for execution until the user chooses.

The queue, the executor and the Add Download sheet share one collision rule (`DownloadQueue.mediaFileCollides`). A video job collides with a file of the same name in any container from `YtdlpService.videoMediaExtensions`, which is also the video half of the media list the downloader recognises. Audio jobs collide only on their exact extension. Active jobs' output reservations block names by the same rule. Reservation keys (`DownloadQueue.reservationKey`) ignore case, canonicalise Unicode and resolve symlinks in the save folder, so a folder and an alias of it share one key.

### Dependency update exclusion

yt-dlp replacement is serialized against download execution:

- an update request is rejected while `DownloadManager.activeExecutionCount` is non-zero;
- `DownloadManager.processQueue()` does not admit new work while `YtdlpService.isUpdating` is true;
- queued work is reconsidered when the dependency update finishes.

This prevents a binary replacement from racing with executor-owned work while still allowing downloads submitted during an update to remain queued.

Siphon runs only the pinned, SHA-256-verified yt-dlp from `DependencyChecksums`. Callers get it from `YtdlpService.resolvedYtdlpBinary` and do not build binary paths themselves.

### Terminal shutdown

`DownloadManager.shutdown()` is terminal for that manager instance. It disables future queue admission before requesting executor cancellation and clearing queue reservations.

Executor task/controller ownership is still released by executor teardown rather than being eagerly deleted by the manager. The terminal queue gate is what makes reservation clearing safe during application shutdown.

### External URL ingress

Browser extensions enter through `SiphonApp.handleIncomingURL`. The custom URL is accepted only for supported Siphon schemes and download hosts, then the target URL is validated by `ExternalDownloadTargetPolicy` before it reaches download code. For external deep-link downloads, Siphon enforces `enforcePublicNetworkBoundary`: yt-dlp runs through a local loopback forward proxy (`EgressProxyServer` via `--proxy`) that intercepts connection attempts and HTTP redirects, resolving hostnames and blocking access to loopback, private, link-local, and multicast ranges with HTTP 403. Siphon's internal metadata fetches (e.g. Finder icon thumbnails) re-apply the public network policy on every redirect via `PublicRedirectPolicy`. Custom user arguments cannot override this proxy configuration for boundary-enforced downloads. Site-specific resolvers inherit the boundary through the `EgressBoundary.proxyURL` task-local that `YtdlpService.fetchInfo` and `download` bind: their yt-dlp runs, `URLSession` requests and WebKit sessions go through the same proxy. The proxy forwards one plain-HTTP request per upstream connection (`Connection: close`), because clients reuse a proxy connection across hosts.

The proxy only sees HTTP(S), so a resolver that builds a stream URL from a site's API response must parse and validate it before yt-dlp runs. It accepts https only, on the site's own CDN host (an exact match, not a substring), with no embedded credentials. Stream URLs reused from cached metadata go through the same check. That check reads the URL only and does not resolve DNS. Downloads the user starts inside Siphon run without the proxy, so for them a hostname that resolves to a private address is not blocked.

The proxy rejects bare carriage returns and Unicode header separators, resolves each target once, validates every returned numeric address, and connects to that validated snapshot. The boundary applies to the executable at the resolved yt-dlp path, whatever the file is called, and to any executable whose name starts with `yt-dlp`. Thumbnail fetches also use the public-network proxy, including view tasks outside a download's task-local scope; Finder icons reuse the thumbnail already downloaded by the service. Proxy shutdown retires its cached URLSession, and the route cache has a fixed size limit.

Fast-download deep links hand their sanitized browser identifier and user agent straight to the job; only the Add Download sheet path stores deep-link state in `AppState`, and its external-target marker is cleared when the sheet closes, not when credentials are consumed.

Raw cookies are never accepted through the custom URL. Browser source identifiers and user agents are sanitized, and browser-session state is scoped to the validated target origin (scheme, hostname, and effective port). Playlist expansion across known HTTPS YouTube aliases preserves browser identity, while raw cookies remain restricted to the original exact origin; mixed or unrelated origins receive no session. Chrome, Firefox, and Safari handoff cleanup stores per-tab deadlines in session storage and uses alarms, so service-worker suspension does not lose pending helper tabs; tabs navigated to another page are retained.

### App update trust

Releases newer than `UpdateChecker.lastUnsignedRelease` must carry `release-manifest.json` and `release-manifest.json.sig`, signed offline with the Ed25519 key whose public half is pinned in `UpdateManifestVerifier`. Create both with `swift scripts/sign-release-manifest.swift sign <key> <version> <assets>` and upload them with the release assets; a release without them is refused rather than verified by checksum alone. Installer assets are named `Siphon-v<version>.dmg` and `Siphon-v<version>.zip` (optionally with an architecture suffix; see `UpdateChecker.installerAsset`), and the Homebrew cask is built from the DMG. Each `Title: description` line of the GitHub release body becomes a What's New card, so keep other lines free of colons or link to `CHANGELOG.md` instead.

### App update installation

Update installation captures an immutable release candidate before its first asynchronous fetch. Manifest and checksum verification use only that candidate; update checks and repeated installations are excluded while preparation or installation is active.

The installer copies and verifies a complete replacement beside the installed app, then exchanges the two directory names using `renameatx_np(RENAME_SWAP)`. Both replacement and rollback are single filesystem operations. A process interruption leaves a complete old or new app at the installed path and the other complete bundle at the sibling backup path. Unsupported exchanges fail with the original app intact; there is no delete-and-copy fallback. A rollback failure retains the original backup and reports its path. A successful update retains the running process's old bundle as a hidden backup until restart; the restart alert opens the new app instead of merely dismissing. Restart (after an update or from the Full Disk Access settings) pauses running and queued jobs, so they survive with their partial data instead of being stopped like a Quit, and a helper opens the new instance only after the old process has exited and written its history and recovery state. On startup, when no other app instance is running, cleanup keeps the newest recovery bundle and removes older updater-named sibling bundles with the same bundle identifier. If two app processes overlap, cleanup waits for the other process's termination notification. The verifier also requires a regular, executable Mach-O main binary for this architecture, a bundle version equal to the release version, and a valid or absent (never damaged) signature. Symlinks, unrelated bundles, and the running bundle are excluded, and cleanup is serialized with bundle replacement. Abrupt interruptions may also leave a hidden backup for recovery; this does not promise storage durability after a hardware or filesystem failure.

## YtdlpService boundary

`YtdlpService` remains the public facade for extraction, site-specific handling, dependency paths, and download orchestration. Splitting its site/runtime responsibilities is deliberately postponed; callers should continue to depend on the facade rather than reaching into implementation details.

WebKit-backed resolvers run one session per site at a time (`withExclusiveWebKitSession`), and each egress route has its own website data store, because a store's proxy applies to the whole store.

## Logging

`LoggerService` sanitizes every message before it reaches the in-memory buffer, the log file or `os.Logger`, and core code uses the same `LogSanitizer`. The `os.Logger` output is public so Console can show it, which is why raw messages must never go to it. `Signposts` and `MergeSignpost` mark pipeline intervals for Instruments with static names only, never URLs or titles.

## Validation

The canonical macOS test command is:

```bash
xcodebuild test \
  -project Siphon.xcodeproj \
  -scheme Siphon \
  -testPlan All \
  -destination 'platform=macOS' \
  -configuration TestDebug \
  MACOSX_DEPLOYMENT_TARGET=15.0 \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO
```

The other test plans and the scripting checks are listed in `AGENTS.md`.
