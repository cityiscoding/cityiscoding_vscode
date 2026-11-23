# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

3012 (`com.dev.app3012`) is a native iOS/iPadOS 15.0+ code editor / remote workstation (Swift 5.10, SwiftUI + UIKit, Runestone editor with statically linked Tree-sitter grammars). The README (Vietnamese; translations in `README.*.md`) is the feature reference. The repo also contains two non-iOS components: a Python build/sync relay server and a VS Code companion extension.

## Build & CI

There is no local test suite or linter. The Xcode project is **generated** — `App3012.xcodeproj` is not committed; `project.yml` (XcodeGen) is the source of truth for targets, packages, Info.plist keys, version (`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`) and the Tree-sitter dependency list. Add new Swift files under `Sources/` (picked up automatically) and new Tree-sitter languages/SPM packages via `project.yml`.

Building requires macOS with Xcode 16+; it mirrors `.github/workflows/build-ipa.yml`:

```bash
xcodegen generate
xcodebuild build -project App3012.xcodeproj -scheme App3012 -configuration Release -sdk iphoneos \
  -derivedDataPath build CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
```

Gotchas:
- The `Citadel` (SSH/SFTP) package is a **local path package** at `VendorPackages/Citadel` (gitignored). CI clones Citadel 0.12.1, rewrites its `Package.swift` for iOS 15, and sed-patches `RemotePortForward+Client.swift` (replaces `Task.sleep(for:)` and `withDiscardingTaskGroup` which need newer OS). Without that step `xcodegen`/resolve fails — replicate the CI step to build locally.
- CI (macOS-15) packages `3012-Unsigned.ipa` (ad-hoc signed) and builds the `.vsix` with `python3 Tools/vscode-3012-sync/build_vsix.py <out.vsix>`. Builds ignore `BuildServer/**` and `**.md` changes.
- **Alpine runtime** (`Runtime/`): CI builds the iSH emulator core + `Runtime/bridge/a3012_bridge.c` (pure-C facade) for iphoneos arm64 into `Runtime/dist/ios/*.a` and an Alpine minirootfs converted to iSH fakefs (`Runtime/dist/alpine-rootfs.zip`, bundled as an app resource). `build-ipa.yml` restores this from `actions/cache` (key = hash of `Runtime/{*.lock,bridge,scripts,overlay}`) and only runs `Runtime/scripts/build-runtime.sh` on a miss; the script also runs a macOS-host self-test (`a3012_selftest`) of the bridge against the rootfs. iSH is cloned at the SHA in `Runtime/ish.lock` (not vendored). `alpine-compat.yml` is an informational matrix that runs python/node/git/gcc on the emulator for several Alpine branches. Pushes to `feature/**` build but never publish; releases only come from `main`/`master`.
- `/task_plan.md`, `/BLUEPRINT.md`, `/AGENTS.md` are gitignored local-only files.

## Architecture

All app code is in `Sources/` (single target, ~28k lines), organized as `App/` (entry: `App3012Main.swift`), `Models/`, `Services/`, `Views/{Editor,Panels,Settings,Sidebar,Components}`.

- **Services are the core feature units**, each a mostly self-contained singleton/observable object consumed by the SwiftUI views: `WorkspaceManager` (open files/tabs/project state), `CodeIntelligenceService` (completion/Emmet/ghost text), `CodeFormatterService`, `CodeRunnerService` (zero-config run of 30+ languages, local or via SSH), `SSHWorkspaceService` (Citadel/NIOSSH + SFTP mirroring), `LiveServerService` (Network.framework HTTP+WS on 127.0.0.1:5500 with hot reload), `LocalDaemonService` (keeps app/processes alive in background via silent audio session + background task), `TheosBuildService` / `XtoolBuildService` (Theos `.deb`/`.dylib` tweaks and xtool SwiftPM→`.ipa` including on-device Mach-O `.dylib` injection), `AIAgentService` + `AIProviderClient` (coding agent with diff review), `PCSyncService` (E2E-encrypted sync with the VS Code extension), `GitService`/`GitHubAccountService`, `KeychainVault`.
- **Alpine terminal**: `AlpineRuntimeService` (install rootfs to Application Support, boot kernel once, `startProcess` / `exec` over the C bridge; Documents/Workspace is mounted at `/workspace`, Documents at `/documents`) and `AlpineTerminalView.swift` (`AlpineTerminalSession` owns a SwiftTerm view; `TerminalTabsHost` adds VS Code-style terminal tabs next to the legacy Workstation shell). The legacy Workstation terminal is a Swift-emulated command interpreter, not a real shell. Alpine has no real `apt`; `/usr/local/bin/apt` is a shim over `apk`.
- **Views/Panels** are mostly `*Sheet.swift` modals per feature, wired from the sidebar/command palette; `RunestoneEditorView` wraps the UIKit Runestone editor.
- Localization strings live in `Models/AppLocalization.swift`; UI text and comments are largely Vietnamese.

## Companion components (not part of the iOS build)

- `BuildServer/` — `server/build_server.py` is a **stdlib-only Python 3.10+** server (default port 8787, `/v1/health`, `/v1/builds`): queues zipped Theos projects and builds them in throwaway network-less Docker containers (`image/Dockerfile`), and hosts the zero-knowledge AES-256-GCM WebSocket relay `/v1/sync` plus `/sync.mjs`. Deployed on Ubuntu via `install.sh` (systemd unit, env in `config/3012-build.env.example`). CI (`build-server.yml`) runs a Docker end-to-end test: builds the image, starts the server, submits `samples/HelloTweak`.
- `Tools/vscode-3012-sync/` — VS Code extension (`extension.js`, packaged by `build_vsix.py`) that is the PC end of the PCSync relay. Protocol changes must stay compatible between `PCSyncService.swift`, `extension.js` and `build_server.py`.

## Alpine as the default terminal, storage, perf, keep-alive, JIT

- `TerminalTabsHost` (AlpineTerminalView.swift) is Alpine-only: it auto-opens a session; the legacy Workstation tab is gone from the UI; an SSH tab shows only while connected.
- `AlpineStorage` decides where the rootfs lives (app container / `Documents/Alpine` / a security-scoped folder picked in Files, shareable across re-signed copies). Non-default locations use the shared layout: `<folder>/data`, `meta.db`, and `<folder>/workspace` = Alpine `/workspace` = the projects folder (`WorkspaceManager.documentsDirectory`). Storage can only change before the kernel boots (`canChangeStorage`).
- `AlpineRuntimeService.environmentSummary` (apk/pip/npm listing) is injected into the agent prompt (`terminalPromptSection`).
- Project switching loads off the main thread (`loadCurrentWorkspaceAsync`); the tree is bounded (`eagerTreeLevels`, lazy `node_modules`/build dirs loaded on expand via `loadLazyChildren`), baseline/status scans are capped (`diskTextSnapshot`) and run in the background.
- Keep-alive: silent audio + optional background location (`LocationKeepAlive`, `UIBackgroundModes: location`), also active while Alpine processes run.
- JIT: `JITStatusService` only detects (CS_DEBUGGED / MAP_JIT probe). The single IPA is ad-hoc signed with `Tools/entitlements/3012-jit.entitlements`; `JITStatusService.start()` re-detects on every foreground and asks StikDebug (`stikdebug://enable-jit?bundle-id=&pid=`, per StikJIT INTEGRATION.md; scheme in `LSApplicationQueriesSchemes`) at most twice per launch. iSH has no JIT backend, so the emulator speed is unchanged.
