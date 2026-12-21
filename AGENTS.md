# AGENTS.md

Repo-only rules. General workflow and hard rules reach every thread from my personal instructions (`~/.capy/drive/user-mars-pater/AGENTS.md`) and the project Drive instructions (`~/.capy/drive/project-siphon/AGENTS.md`).

## Agent modes

Two modes, never interchangeable:

- **Interactive local** (Antigravity, Claude Code, Codex, anything in my checkout): real workspace, so preserve uncommitted work unless I authorize the exact destructive action — no `git reset --hard`, `git clean -fdx` or discarding `git checkout`/`switch` here. Read [.agents/rules/jolly-hopper-local.md](.agents/rules/jolly-hopper-local.md) first; clients do not auto-load it. Local guidance lives in `.agents/rules/`.
- **Jules:** headless disposable batch runner, reset between tasks. Bootstrap, orchestration, PR workflow and journals live in `.jules/AGENTS.md` and `.jules/*.md`, inside an identified Jules environment only; never infer a clean workspace from this file.

Before editing locally:

```bash
git status --short --branch
git diff --stat
```

## Repository baseline

Siphon: native macOS 15+ yt-dlp/FFmpeg downloader, Swift 6 strict concurrency, SwiftUI/AppKit, Xcode. `origin/main` is canonical.

Read with the area you touch: `ARCHITECTURE.md` (module map, runtime ownership, cancellation, recovery, update exclusion, URL ingress), `DESIGN_LANGUAGE.md` (UI tokens, motion, glass, accessibility), `PRODUCTION_QA.md` (visual QA matrix).

Where things live:

- `Siphon/SiphonApp.swift`: entry, commands, `siphon://` ingress.
- `Siphon/Models/`: `AppState` (+`ExternalDownloadTargetPolicy`), `ProcessLifecycleState`, option localization.
- `Siphon/Services/Download/`: `DownloadManager` (admission, history, recovery) → `DownloadExecutor` (sole owner of active tasks and controllers) → `YtdlpService` (binaries, extraction, site handlers, args) → `YtdlpProcessRunner` (launch, output parsing, process-tree kill); plus `EgressProxyServer` (public-network boundary), `DependencyUpdateCoordinator`.
- `SiphonCore/`: no AppKit/SwiftUI/WebKit and a one-way import — download model, queue, history, recovery store, URL validator, log sanitizer, signposts, defaults keys.
- `Siphon/Services/{Update,Cookies,System,Windows}/`: self-update, cookies, logging/localization/notifications/menu bar/UI-test launch, aux windows; `Siphon/Helpers/siphon-pgrp.c`: process-group helper → `Contents/Helpers/`; `View+Compatibility.swift`: `SiphonTheme`/`SiphonAnimation`; `Siphon/Constants/AccessibilityID.swift`: UI-test IDs; `Siphon/Previews/`: fixture previews.
- `SiphonTests/` hosted XCTest + Swift Testing; `SiphonCoreTests/` fast non-hosted; `SiphonUITests/` XCUITest smoke, launch performance; `SiphonExtension_{Chrome,Firefox,Safari}/`; `server/` isolated Node companion, no root `package.json`.

Guardrails:

- Strings via `LanguageService.s("key")` and its table; no String Catalogs until a second language is planned (`docs/xcode-migration-baseline.md`).
- Managed binaries are pinned in `DependencyChecksums` (`YtdlpService.swift`). Pinned yt-dlp is the Siphon fork on a `ytdlp-<version>` pre-release, so version, URL and SHA-256 bump together; FFmpeg/FFprobe need archive and executable digests per architecture. Never bypass verification and use `resolvedYtdlpBinary`.
- Extensions: no cookies or credentials in deep links, Chrome manifest without `cookies`/`host_permissions`, external targets via `ExternalDownloadTargetPolicy` — CI-enforced.
- Trust boundaries (`ARCHITECTURE.md` normative): release validation is admission control only — the public-network boundary holds at connection time through subprocesses, site resolvers, WebKit and redirects, and user arguments cannot override it; the updater keeps signed manifests and atomic replace/rollback.
- No `allow-unsigned-executable-memory`/`disable-library-validation` in `Siphon/Siphon.entitlements` (CI-enforced).
- Bump set: every `MARKETING_VERSION`/`CURRENT_PROJECT_VERSION` in `project.pbxproj` (`Info.plist` reads them; `scripts/verify_bundle.sh` checks one value per target), `AppState.appVersion`, `ReleaseNotesService.defaultFeatures` (What's New fallback), `README.md` badge, `CHANGELOG.md`, signed manifest after 5.4.5; Homebrew workflow updates `Casks/siphon.rb`.

Freshness, non-destructive:

```bash
git fetch origin main --prune
git rev-parse origin/main
```

Re-check `origin/main` before major decisions and final conclusions; read the commits if it moved, never duplicate work already on the branch.

## Engineering rules

Structured concurrency, explicit ownership, deterministic state, cancellation-safe async, correct actor isolation, Swift-native APIs over reinvention. Lifecycle-sensitive: `Task`, `TaskGroup`, `Process`, `NotificationCenter`, timers, delegates, closures, `MainActor`, observable state, view lifecycle, cancellation, external processes. Download and process code keeps requested cancellation distinct from termination, one owner per task, no orphans, idempotent cleanup, intact accounting. UI work reuses `DESIGN_LANGUAGE.md` components, tokens and motion, with no sleeps as a race fix. No swallowed errors and no secrets or user data in logs.

## Validation

The canonical test command:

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

Plans in `Siphon.xcodeproj/xcshareddata/xctestplans/`: `All` (default), `Unit`, `Integration`, `Smoke`, `UI` (opt-in, pops windows), `Conversion`, `Performance` (opt-in). CI (`.github/workflows/swift.yml`) also runs it with `-configuration TestRelease ENABLE_TESTABILITY=YES`; use it when behavior may differ under optimization. Extension, server or script changes mirror `.github/workflows/scripts.yml`: `node --check` on affected JS, `npm test --prefix server`, `node --test scripts/test_chrome_handoff.js`, `node --test scripts/test_build_and_run.js`, `node scripts/test_capture_original_mp4.js`, `bash -n` per shell script. Version changes: `bash scripts/verify_bundle.sh`.

Native validation needs Xcode/macOS SDKs; without them run scripting checks, report builds/tests as not run (`swiftc -parse` is syntax only). Doc-only changes need link and diff checks.

New tests use Swift Testing (`import Testing`) in `SiphonCoreTests` when only `SiphonCore` is needed; convert XCTest only when already rewriting the file. Reuse `NotificationService.isRunningTests` and `SiphonTests/TestEnvironmentIsolation.swift`. Hosted XCTest runs as `com.marspater.siphon.testing` (`TestDebug`/`TestRelease`), so `UserDefaults.standard` misses the app domain; the observer fails closed under the production identity. Persistence tests keep temp paths and injected stores; never delete `$TMPDIR/SiphonTestsStateBackup.plist` before checking for recoverable data. Running-app coordination: the local rules. Report focused tests, full suites, skipped tests, live downloads and visual/accessibility checks separately; add regression coverage for lifecycle, concurrency, persistence, cancellation and security fixes.

## Change discipline

Minimal and focused: no temp scripts, debug artifacts, unrelated refactors, generated junk or formatting churn; follow repository conventions. Before finalizing locally:

```bash
git status --short
git diff --stat
git diff --check
git grep -nE '^(<<<<<<<|=======|>>>>>>>)( |$)'
```

Concise Conventional Commit messages when committing.
