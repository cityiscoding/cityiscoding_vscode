# mc1h_STATE — VM toolchain install fixes + lighter terminal Linux

(The previous task in this file — Cursor extension patch-mode, host v30 — is in git history: `git log -p mc1h_STATE.md`.)

## Request (2026-12-02)
1. The app lags because of heavy guest images: find lighter no-GUI Linux images that still give the agent shell every
   library it needs. User listed: OpenWrt armsr/armv8, Minimal Linux Live, Tiny Core (Core/CorePure64), SliTaz base,
   Alpine (Virtual & Tiny Cloud), Void base.
2. "Cài gói" (toolchain install) reports a network loss / `apk add lỗi (mã 255)` although the network is fine (Ubuntu 24.04
   Minimal VM, screenshots). Fix it, and make the package sets fit each OS.

## Root causes (from the source)
- `AlpineProvisioner.install` classified any output containing `dns` as "Mất kết nối mạng" → `Setting up bind9-dnsutils`
  (Alpine `bind-tools` mapped to Debian/Ubuntu) was enough.
- `mã 255` is the app's own code for a lost SSH channel (`VMGuestSSH.swift` 246/290/463). The install ran attached to one SSH
  exec channel for up to 3 h, so a dropped connection / app in background failed it (and could kill apt half way).
- Package names were Alpine names translated by the guest `apk` shim; Debian 13 has no `ruff`/`nim`, Ubuntu 24.04 no `ruff`.

## Evidence on distros (fetched 2026-12-02)
- Engine is aarch64 only (`Engine/qemu/embed.sh` QEMU_ARCHS=aarch64). MLL / Tiny Core / SliTaz are x86-only → cannot boot.
- Alpine latest-stable 3.24.4: alpine-virt ISO 93 MB (app already uses it), standard 395 MB.
  Cloud: generic_alpine-3.24.1-aarch64-uefi-tiny-r0.qcow2 161 MB, -cloudinit- 228 MB (old app pattern no longer matched).
- tiny-cloud 3.4.2 (read from the apk): NoCloud via LABEL=cidata; users/ssh keys/write_files/runcmd; runcmd entry run with
  `sh -c "<entry>"` → argv-list runcmd ran nothing → Alpine user-data now uses a string.
- OpenWrt 25.12.6 armsr/armv8: ext4-combined-efi.img.gz, apk; python3/git/gcc/kmod-fs-9p present, NO Node.js in any feed.
- Void live/current 20250202: aarch64 base ISO 1.17 GB; ROOTFS tarball 46 MB but no unattended install path.

## Changes
- NEW `Sources/Services/ToolchainCatalog.swift`: `AlpineProvisionProfile` + `AlpineToolGroup` (moved), `ToolchainSystem`,
  per-OS package lists (Alpine / Debian / Ubuntu), `ToolchainJob` (detached guest job script, launch/poll scripts, parsers).
  "Gọn" no longer pulls clang/lld/gdb/cmake (new group `cpp` = "C / C++ nâng cao" is "Cân bằng"; `build` = gcc/make).
- `AlpineProvisioner.swift`: groups per system; installed check with dpkg-query on apt systems; install = ToolchainJob,
  detached + polled in the VM (SSH loss only pauses polling, 15 min limit), attached on iSH; precise error text.
- `AlpineProvisionSheet.swift`: "Không có trên hệ thống này" wording.
- `LinuxDistroCatalog.swift`: `alpineTiny` (not selectable until boot-tested), alpineCloud pattern fixed, Alpine runcmd string.
- CI: `Tools/ci/toolchain-regression/main.swift` (stub apk/apt; mutation-checked), scriptgen `toolchain-launch|toolchain-poll`,
  PATTERN in `distro`; `guest_boot_test.py` `check_toolchain` in `verify`, pattern images, guest `alpine-tiny`;
  `linux-guests.yml` regression step + scriptgen compile line + path trigger.
- Project tooling earlier this session: graphify hooks (`.claude/`), `.gitignore` graphify-out.

## Local tooling (outside the repo): /home/city/.cache/cityiscoding-dev
- swift 6.1.2 (`swift/…/usr/bin`), QEMU 10.0.13 extracted from Debian debs (`bin/qemu-system-aarch64` wrapper),
  package indexes (`pkgidx/names.json`), `build/guest_boot_test_local.py` (AAVMF path patched), `build/scriptgen*`.

## Request 2 (2026-12-02): "tích hợp auto skill, find skill" + push everything to GitHub, branch `main`
- App agent: NEW `Sources/Services/SkillRegistry.swift` (skills.sh search = `npx skills find` endpoint + ranking;
  GitHub install of one skill folder into `.claude/skills/<skill>` or the global folder, staging + hidden `.x.bak`).
  `AgentSkillLibrary`: built-in `find-skills` (adapted from vercel-labs/skills, MIT), triggered by "skill"/"kỹ năng";
  scan skips hidden folders; `findSkills` / `installSkill`. Commands `/find-skills`, `/add-skill` (catalog + runner).
  autoskills 0.4.1 only cleans its own marked CLAUDE.md section (read from the package) — `/autoskills` kept as is.
- `Tools/ci/skills-regression/main.swift` (offline fixtures; `--live` = real skills.sh search + GitHub install) in CI.
- Repo-level skills (`npx skills add … -a claude-code` into this repo's .claude/skills) was DENIED by the Claude Code
  permission classifier → left to the user (command in the final report). autoskills --dry-run here detects only Bash.

## Checks
- [x] toolchain regression passes; mutation (old `dns` rule) makes it fail.
- [x] all 263 catalog names exist in the arm64 indexes (Alpine virtual: openssh-client, clang, lld, clang-extra-tools).
- [x] Linux typecheck of AlpineProvisioner.swift, AgentSkillLibrary.swift (BM25 line annotated: HEAD fails the same way
      on Linux only), and the new runner cases, against API stubs.
- [x] skills regression passes offline and `--live` (search "swiftui", install vercel-labs/skills@find-skills).
- [x] local boot alpine-tiny: PASS after 34 min (configured 22 min, hooks, 9p, restart, toolchain job ok twice) →
      alpineTiny selectable + in the CI matrix.
- [x] local boot ubuntu-minimal: PASS after 57 min (toolchain job ok 446 s, after restart 54 s).
- [x] Pushed to `main` (fast-forward 0f7e348..9447d59). CI on 9447d59: "Build Cityiscoding Unsigned IPA" success
      (release v6.0.0-b147); "Linux guests" success — regressions incl. toolchain + skills, real boots of alpine,
      alpine-tiny, dietpi, debian13, ubuntu-minimal (each runs check_toolchain).

## Request 3 (2026-12-03): review everything for smoothness, push to `main`, build IPA 7.0 (token use allowed)
Evidence-based changes (static analysis; no device run here):
- QEMUEngine: QEMU thread QoS USER_INTERACTIVE → USER_INITIATED (since b378986; vCPU threads on the UI's class).
- VirtualMachineService.consoleTail no longer @Published (only read internally; IDEShell observes the service).
- WorkspaceManager.updateActiveContent: disk write stays per keystroke; external-folder copy, sync event, live reload
  and diff decoration are debounced (450 ms) and flushed on save / tab close / workspace switch.
- CodeIntelligenceService: buffer identifiers cached (1.5 s, length jump, head change) instead of a 75K regex pass
  per keystroke; regex compiled once.
- ExtensionManagerService.hostLog: lines batched, published at most 4×/s (was one publish per host line).
- Version 7.0.0 (build 30) in project.yml and the Swift fallbacks.
- Repo skills installed by the user (find-skills, swiftui-pro, bash-defensive-patterns + skills-lock.json) committed.
Checks: Linux harnesses for the edited functions (identifier cache, batched log 501 lines → 2 publishes), regressions.

## Request 4 (2026-12-03): terminal Linux list — drop Debian 13; add OpenWrt, MLL, Tiny Core, SliTaz, Void "working stably";
## remove "UTM" from the system; install more ISOs; then push `main` + build IPA (token use allowed)
- Done: Debian 13 out of `selectable` (kept in `all` for existing VMs) and out of the CI matrix.
- Done: "UTM" removed from every UI string and Swift comment (0 left in Sources) and from build-ipa step names.
  Kept on purpose: Engine/qemu (utm.lock, embed.sh download the engine; SHA-256 pinned), docs/qemu-plan.md, AGENT.md,
  and the QEMU GPL-2.0 source pointer (SOURCE.txt) — licence obligation.
- Plan "more ISOs": one generic helper-installer kind — boot the alpine-virt ISO (already used), run a per-distro script
  that downloads the official image/rootfs, writes /dev/vda, grows it, chroots (same aarch64) to add openssh, 9p kmods,
  tools; then reboot from disk (same flow as the Alpine installer). Targets: OpenWrt armsr/armv8 (stable from
  downloads.openwrt.org/.versions.json; 25.12.x uses apk; no Node.js), Void aarch64 glibc (ROOTFS 46 MB + xbps).
  Hooks need per-OS branches (openwrt: real apk, /etc/init.d/sshd; void: runit `sv`, xbps). Provisioner systems too.
- Not feasible on this engine: MLL, Tiny Core, SliTaz (x86-only; engine aarch64-only, no TCI for x86; MLL has no
  SSH/package manager).
- Network note: from this host the Fastly CDNs (dl-cdn.alpinelinux.org, downloads.openwrt.org, repo-default.voidlinux.org,
  raw.githubusercontent.com) time out since ~11:20 (IPv4 too); api.github.com works → local boot tests impossible,
  CI (GitHub runners) does them. User: push ONLY to `main` (no other branches).
- Implemented (not selectable yet): LinuxDistro.Kind.helperInstaller, families openwrt/void, catalog `openwrt`
  (openwrt-armsr) and `voidLinux` (void-glibc), GuestScripts.helperInstall (+ OpenWrt busybox lacks mountpoint/nohup/
  base64/pkill → coreutils-nohup/-base64, mount-utils, procps-ng-pkill; hooks define a mountpoint fallback),
  hooks: apt helpers/shims only where apt-get exists, reload_sshd via /etc/init.d/sshd or `sv hup`, base tools via xbps.
  ToolchainSystem .openwrt (apk, names checked vs 25.12 index) / .void (xbps, names NOT checked); job xbps branch;
  AlpineNodeCompat: Void → xbps nodejs, OpenWrt → clear "no Node.js". CI: guests openwrt, void (CHECKS_OPENWRT/VOID).
- CI c8b4e9f: IPA ok; ubuntu-minimal, dietpi ok; alpine + alpine-tiny FAILED (my `command -v apt-get` test: Alpine has an
  apt-get shim → use dpkg); openwrt + void FAILED at `mount /dev/vda2` (live ISO: ext4/vfat modules not loaded → modprobe,
  mount -t). Both got through DHCP, download, checksum, partitioning.
## Request 5 (2026-12-03): faster VM restart after reopening the app, faster package installs, per Linux type
- Screenshot bug: provisioner stuck "Đang kết nối lại máy ảo" 0 %: VMGuestSSH.run trims \n → empty log chunk lost the \n
  after __LOG → parsePoll nil → treated as unreachable, never saw done. Fix: poll prints `\n__TC_END__`; parser uses it.
  Regression parses trimmed answers (mutation with the old parser hangs/fails).
- Restart: hooks fast path (A3012_HOOKS_ID = FNV-1a of the hooks; /var/lib/3012/hooks.id written at the end of a full
  run) → later boots only mount shares + per-boot pieces. One-time boot tuning (background, marker boot-tuned-v1):
  systemd: mask *-wait-online, disable snapd + timers, cloud-init.disabled, GRUB_TIMEOUT=0 + quiet (update-grub);
  GRUB-based OpenRC: GRUB_TIMEOUT=0. OpenWrt install: grub timeout 0; Void install: GRUB_TIMEOUT=0 + quiet.
- Installs: apt sources trimmed (Ubuntu main+universe, no backports; marker apt-sources-v1), man-db auto-update off,
  NEEDRESTART_SUSPEND; apk index kept (update at most every 6 h, no --no-cache); Node.js tarball in parallel on apt.

- CI 24e9a66→8aae02c→e38e9d4→95164de: OpenWrt/Void install + hooks + toolchain pass; fixes: 9p module by name or
  modules.d, kernel test per name, xbps "ERROR: Package 'x' not found", checks print a label per step;
  last failure was the test only: OpenSSH prints `MaxSessions 64` (mixed case) from `sshd -T` → grep -qi.
## Request 6 (2026-12-03): graphify builds itself when agents (Claude Code, Cursor…) change code; smarter auto/find skill
- User interrupted the manual /graphify run (docs chunk); temp files removed. Repo: Claude Code already has a
  PostToolUse hook (.claude/hooks/graphify-update.sh). Cursor hooks NOT added: cursor.com/docs/* redirected to
  docs.grok.com (2026-12-03), schema unverified.
- App: GraphContext.swift (graph.json → nodes matching the request + direct links with file/line; vmScript installs
  uv (static musl, GitHub, sha256 checked) + `uv tool install --python-preference system graphifyy`, compilers only if
  no wheel, then `graphify update .` — verified locally: update builds from scratch and prunes deleted files without
  --force). ProjectMapService: noteEdited from editor saves, API agent edits, Cursor/Copilot edits, Claude Code run end
  → `graphify update` 12 s after edits settle, only while the VM is connected, 6 h back-off after a failure; first
  build automatic; graph section replaces the GRAPH_REPORT excerpt. Claude Code (VM) gets it via --append-system-prompt.
- Skills: ProjectStack.swift (manifests → tags); BM25 + 0.6 × stack score (prompt must match a little); one
  stack-skill excerpt for requests that share no words (Vietnamese); suggestions from skills.sh (name must contain the
  tag, ≥1K installs, not named after another tag); curated official skills auto-installed into
  .cityiscoding/auto-skills (gitignored, toggle). Shared-context cap was 2000 chars for every section → skills 12K,
  map 6K. SkillRegistry.install now finds a skill by its SKILL.md `name:` (vercel-react-best-practices lives in
  skills/react-best-practices).
- Checks: Linux typecheck with stubs (ProjectMapService, AgentSkillLibrary, GraphContext, ProjectStack, SkillRegistry);
  harness: stack, ranking, graph query on this repo (7.8 MB, 6037 nodes, 0.67 s load, ~6 ms query), live curated install
  (~45 s); skills regression extended (mutants fail); scriptgen graphify parses in dash/busybox. Guest test runs graphify
  in every boot job as a reported (non-failing) check.

## Request 7 (2026-12-03): graphify / auto skill / find skill for THIS repository (not the app)
- 0fdc3a0 (app features) stays on main unless the user asks for `git revert 0fdc3a0`.
- Evidence: skills CLI 1.10.0 source → Cursor, Codex, GitHub Copilot read `.agents/skills`, Claude Code
  `.claude/skills`. autoskills 0.4.1 --dry-run on this repo detects only Bash and proposes web-frontend skills → not used.
  graphify 0.9.125: `cursor install` writes .cursor/rules/graphify.mdc; rebuilds take a lock; graph.json is compact.
- d12c08e: skills restored into .agents/skills (byte-identical to the old copies) + .claude/skills symlinks;
  swift-concurrency-pro added (reviewed; Swift 6.2 advice vs project Swift 5.10 noted in CLAUDE.md);
  hooks: agent-bootstrap.sh (SessionStart startup|clear), skill-router.py (UserPromptSubmit, .agents/skill-triggers.json),
  graphify-update.sh builds a missing graph in the background; .vscode/tasks.json `graphify watch` on folder open;
  .cursor/rules/skills.mdc; Tools/agents/setup.sh; CLAUDE.md "Graph upkeep" + "Skills".
- Checks: router on 7 prompts + broken input; fresh clone → bootstrap installs git hooks, graph built in ~40 s,
  second run silent; graphify watch rebuilt after new files; setup.sh parses. Cursor docs unreachable
  (cursor.com/docs → docs.grok.com), so no Cursor hooks file.

## Open
- Repo-level skills for Claude Code (find-skills, swiftui-pro, bash-defensive-patterns) need the user to run
  `npx skills add …` themselves (permission classifier denied it for the agent).
- The `origin` remote URL embeds a GitHub token: user should revoke it and use a credential helper.
- OpenWrt (no Node.js), Void (1.17 GB aarch64 ISO, no unattended install), MLL / Tiny Core / SliTaz (x86-only engine)
  not added — evidence above.

## Request 8 (2026-12-03): 9 app improvements, then push `main` + IPA 8.0 (token use allowed earlier; main only)
Items: (1) faster VM restart + package installs, (2) VM switch keeps terminal data / shares, (3) Claude browser login,
(4) drop Cursor's own auto-update toggle + check the updater, (5) faster Linux setup ("tắt dịch vụ nền nặng"),
(6) Copilot chat error + ChatGPT agent (login, multi-account, and free without login), (7) PiP shows progress and does
not slow the app, (8) faster GitHub clone + automatic file list refresh without lag, (9) smoother buttons/bars/drag.
Evidence: user's Debug.txt session 6F4314BC: "disable background services" 13:33:11 → 13:37:52 (4m41s); apt 3m46s.
Done (uncommitted, branch fix/vm-stability-debug-log == main 2fa6d62):
- (6) CopilotOutput reads `{"type":"result","exitCode":0}` as `.finished` (was appended as text and became the error
  card when the SSH channel's code was non-zero); success when CLI says exitCode 0; auth failure with status 0 caught.
- (6) ChatGPT: CodexOutput.swift (pure parser) + CodexCLIService.swift (official openai/codex rust-v0.173.0 musl build,
  SHA-256 from the API digest, `codex login --device-auth`, `codex login status`, `codex exec --json --ephemeral
  --skip-git-repo-check --sandbox danger-full-access|read-only -C dir -`), AgentAccountKind.codex (CODEX_HOME),
  AIAPIFormat.codexCLI, ChatGPTSection UI, updater kind .codex, AgentStopInfo "Codex" 401. Free: preset
  "chatgpt-free" = Pollinations anonymous `openai-fast` (verified answers 2026-12-03), never fails over to paid.
  Docs checked: developers.openai.com/codex/auth.md + noninteractive.md (2026-12-03).
- (2) closeForMachineSwitch saves the tabs and keeps that record (it wrote an empty list before); restored tabs take
  the new distro name; bash history appended after each command (histappend + history -a).
- (3) Claude login polls time out after 25 s (were 600 s → screen stuck at "(0 s)"), live clock in the UI,
  failure shows the CLI's own last lines + exit code.
- (4) removed "Tự động cập nhật Cursor CLI mỗi ngày" + dead updateIfStale; updater reruns on VM connect (debounced
  20 s), when the agent finishes, hourly. Sources verified today: cursor 2026.12.02-8b70b6c, claude 2.1.335, copilot v1.0.119.
- (5) one `systemctl mask` + `systemctl stop --no-block` for all heavy units (and boot-tune disable without --now).
- (1) apt-heal v2 picks the fastest Ubuntu ports mirror once (parallel InRelease fetch; 8 mirrors verified 200);
  falls back to ports.ubuntu.com when the chosen one fails. Tested locally: 0.6 s, idempotent, offline = no change.
- Tests: Tools/ci/agent-output-regression (Copilot result line, Codex events/login/status/release) passes locally.
  CodexCLIService typechecks against stubs (scratchpad/tc).
- (7) PiP: Snapshot-driven frames (redraw only on change, 5 s keep-alive), CoreText drawing on a render queue,
  pages Tiến trình / Terminal / Agent via skip buttons, ⏸ freezes; terminal tail re-read only on outputRevision.
- (8) clone `--depth 1` + verify (pack cmp + update-index/diff-files with core.fileMode=false) + background
  `fetch --unshallow` whose packs are cmp-checked before .git/shallow goes (tested locally on octocat/Spoon-Knife);
  explorer auto refresh: WorkspaceTreeWatcher (vnode DispatchSources ≤64 folders, 0.7 s quiet) → off-main rebuild,
  publish only when different; also on app activation.
- (9) IDE root view no longer observes AIAgentService / runner / timeline / daemon (ObservedRunLabel); terminal PTY
  resize debounced 150 ms; split drags round to points, persist on drag end.
- (1) aptTuning shared by hooks and the cloud first boot (trimmed sources before the first apt update).
- Version 8.0.0 build 31. Commit 1f167ff pushed to main (2fa6d62..1f167ff); local main fast-forwarded.
Not verified on a device: everything UI / VM-side above; Codex device-code output format is from the docs, the
parser has a fallback for the browser flow. CI on 1f167ff: "Build Cityiscoding Unsigned IPA" success (run 47127986703), "Linux guests (boot test)" success
(run 47127986778: regressions + 6 distro boots). Release v8.0.0-b157 has Cityiscoding-Unsigned.ipa
(66755031 bytes, sha256 8a9c7cda448800906759967b13fc16e89bd9839da1dae57cc3e7b93f7565e7a5).

## Request 9 (2026-12-03): ChatGPT agent no answer + login error, Claude login, faster clone into /root, smoother UI; push `main` + IPA
Screenshots #32-#36 were not delivered to the agent; evidence = source, user's Debug (2).txt (build 31: Available 4043 MiB,
guest 1536, reserve 512), live probes.
- ChatGPT free (Pollinations Classic), measured 2026-12-03: anonymous requests are queued and answered in one piece;
  first byte 17 s (500 chars), 44-46 s (6-12.5K chars); >16,000 chars → HTTP 413 (budget already 14K). The app aborted
  Classic after 25 s without output → every agent turn failed. Now 120 s (`AIFreeModelCatalog.classicFirstOutputSeconds`)
  + wait hint in the status line.
- Codex CLI (source rust-v0.173.0 read via API; running the binary locally was denied by the permission classifier):
  device-code request 404 → "device code login is not enabled…"; browser flow prints the authorize URL with
  redirect_uri http://127.0.0.1:1455/auth/callback. Sign-in job (`CodexCLIService.loginScript`, detached) falls back to
  `BROWSER=true codex login` after the device code is refused (marker __CODEX_BROWSER__), "Đăng nhập qua trình duyệt"
  button; `login status` "API key configured" = signed in. Install: detached job + poll; GitHub API retried with the
  signed-in GitHub token (anonymous 60/h per NAT address), reason shown.
- Claude login: no longer killed 180 s after CLI start without a URL; poll reads CPU ticks of the login session
  (`loginCPUProbe`, one cat + awk) — fails only after 3 min with no output AND no CPU; message no longer blames RAM.
- RAM: `VirtualMachineConfig.autoMemory` (default true, decode-missing true): at start guest = (available − reserve −
  1024) in 256 MB steps, capped by device max, never under distro min, runtime only. 6 GB device in the log: 1536 → 2304.
  Toggle in the VM editor; list shows "RAM tự động (≥ N MB)".
- Clone (`FastGitClone.swift`): GitHub API branch → sha; in parallel native zipball/<sha> unpack (iPhone storage = /root)
  and VM `git fetch --depth 1` (no checkout) on VM disk; .git tar-copied to the project (packs cmp), `read-tree HEAD`,
  ls-tree; native SHA-1 per blob (CryptoKit Insecure.SHA1), exec bits set; mismatches → `git checkout HEAD
  --pathspec-from-file`; background: update-index --refresh, unshallow, pack copy. Falls back to the classic clone.
  Folder copies use FileManager.copyItem (APFS clone) before read+atomic write.
- UI: AgentDot pulse and status-line shimmer are Core Animation loops (were 10 Hz TimelineViews re-running body while
  streaming); glyph 5 Hz, meter 1 Hz.
- Version 8.1.0 (build 32).
Checks: Linux typecheck (stubs) CodexCLIService/CodexOutput/FastGitClone/AIFreeModelCatalog; agent-output regression
extended + passes; Codex login script with a fake CLI (ok / refused→browser / timeout no fallback / direct browser);
fast-clone scripts end-to-end in dash on octocat/Spoon-Knife with damaged files (restored, status clean, history
deepened, temp removed); GitTreeCheck symlink + exec-bit case; Claude CPU probe in dash + busybox awk.
Not verified on a device: everything VM/UI-side above.

## Request 10 (2026-12-04) — 8.2.0 (build 33)
Asked: git lag on big projects + professional wording for "Bật git thật" + smarter sync (deleted project still shown,
Git tab lag); agents stopping mid-task / "ask mode"; create GitHub Codespaces in-app with its terminal; Claude Safari
login still failing; Cursor-like code-update view; full review; push to main, CI without a from-scratch rebuild.
Evidence: user Debug.txt (build 32: Auto RAM 1536→2048, Available 3794 MiB, "fast clone unavailable: không đọc được
nhánh qua GitHub API"); screenshots were not delivered to the agent.
- Git lag causes found: `GitService.refreshStatus` read every text file (≤512 KB) of the folder + decoded the meta JSON
  on the MainActor, also for ~ (projects folder) and for real repos; `resetDiffBaselineToCurrentDisk` read up to 48 MB
  on main after "adopt"; `deleteItem` enumerated/read a deleted project and removed it synchronously.
  Now: scan + meta decode + compare in `Task.detached` (`scanLocalChanges`), coalesced per root, capped 6000 files /
  48 MB (`localScanTruncated`), heavy dirs ignored; skipped for ~ and missing roots; Git tab of a real repo refreshes
  only `VMGitService` (`refreshGitTab`). Baseline reset async with token. Delete = rename into tmp + background erase;
  deleting a project keeps no "D" ghosts; open root vanishing → `closeDeletedWorkspace` (tabs cleared first, switch to
  projects folder). Projects card in Git tab: context-menu "Xoá dự án".
- VMGitService.refresh: status to a temp file, at most `GitParsing.statusLineCap` (1500) lines sent + `__TOTAL__`,
  parsed off main, coalesced, `GitParsing.heavyExcludeLines` writes .git/info/exclude once (+ core.untrackedCache).
  Adopt renamed "Kết nối kho Git" (`VMGitService.adoptTitle`). Change list is a LazyVStack, shows total.
- FastGitClone.resolve: API (401 → retried anonymously) then smart-HTTP info/refs (`GitRefAdvertisement.parse`,
  checked against live octocat/Spoon-Knife = git ls-remote); failure text names both HTTP statuses. Zip download falls
  back to codeload.github.com.
- Agent: silence-stop/cut-off → auto `continueTask()` up to 2× per request; prose-only replies nudged up to 3× in a row
  (reset after a real step), fenced code for an action request gets an explicit "write it with <file_edit>" nudge;
  small endpoints (<3000 B system budget) keep a compact guide with edit + run tools.
- Claude login: `script` exit status was always 0 → CLI status now via login.rc; silent exit prints a diagnosis
  (claude --version, RAM, OOM line, script binary); end report maps 126/127/132/134/137/139/143; "thiếu RAM" guess
  removed. New "Đăng nhập trong Terminal (mở Safari)": runs `claude auth login` in a real terminal tab (xdg-open shim
  → Safari + loopback bridge) and polls status 10 min.
- Diffs: `AgentDiffEngine.parseUnified` (whole-file rewrite hunks re-diffed line by line, CRLF-only noted) drawn with
  AgentDiffView for tool outputs (Copilot edit detailedContent) and the Git panel's per-file diff.
- Codespaces: machine types (`/repos/{slug}/codespaces/machines`), create with idle_timeout 30, wait for Available,
  "Tạo codespace và mở terminal"; Terminal on a stopped codespace starts it first.
- CI: build-ipa.yml already restores DerivedData/SPM/runtime/QEMU caches (restore-keys survive the project.yml bump).
Checks: Linux run of AgentDiffEngine.parseUnified cases, GitParsing snapshot + adopt script `sh -n`, exclude snippet in
dash (idempotent, hides .npm), VM status script in dash, login.sh with fake CLIs (SIGILL → exit:132; silent exit 3 →
diagnosis), info/refs parser vs live GitHub. Not verified on a device: all UI/VM behaviour above.

## Request 11 (2026-12-04) — 8.3.0 (build 34), not pushed yet
Asked: remove "Đăng nhập bằng tài khoản Claude" (terminal login works); clone still slow (newest techniques); easier
Codespaces with a ready repo list, "running an old codespace gives no response"; better system log for diagnosis.
Evidence: user Debug.txt (build 33: Auto RAM 1536→2304, available 4029 MiB, clone line redacted, background → memory
warning → next launch "previous session incomplete"; build 32 "fast clone unavailable"); OS 26.2.0, 5636 MiB device.
- Clone: `NativeGitClone.swift` — git protocol v2 fetch (stateless POST git-upload-pack, side-band), pack v2 parse with
  OFS/REF deltas resolved in parallel (≤4 workers), idx v2 byte-identical to `git index-pack`, safe checkout
  (O_EXCL|O_NOFOLLOW, .git name checks), DIRC v2 index with real stat data and racy-git safe mtime; staged in tmp and
  moved into place. `FastGitClone.runNative` (no VM needed) is now the first path in `GitService.performClone`, then the
  VM fast path, the classic VM clone, the zip copy; every path logs its time / reason. History follows in background
  (`NativeGit.deepen`, Low Data Mode respected). Clone holds a background task. Folder name validated (isSafeName).
- Codespaces: per-codespace `activity`/`rowError` (no global busy drop), start → poll to Available (re-sends start),
  stop/delete states, list follows settling states every 5 s while the sheet is open, one tap "Bật & mở terminal"
  starts the VM too; repo list from `GitHubAccountService.repositories` with search + manual owner/repo; clone from the
  sheet goes through GitService (native clone). API failures logged by label + HTTP status only.
- Claude: VM sign-in is only `signInInTerminal` (VM start, install, `claude auth login; echo $? > /tmp/marker`, polled
  every 5 s for 10 min, exit code reported). Paste-code UI removed for the VM (quick section, agent card, advanced
  sheet, account rows); kept, relabelled, only for a remote SSH host (terminal tab is the VM, not that host).
- Log: targeted scrub (URL → scheme://host, path → …/last, credentials/token shapes/e-mail/32+ runs → [redacted],
  multiline joined with ⏎, cut at 1000 chars), repeat collapsing, 8-char session id, ms timestamps; device summary;
  `AppHealthMonitor`: main-thread hang ≥2 s (start + end), memory every 30 s (logged on ±128 MiB or <300 MiB available),
  thermal / low-power, foreground/background moves with memory; last state kept for "previous session incomplete
  (last seen …)". Provisioning logs start/result instead of every request; one line per agent request.
- CI: linux-guests.yml step "Check the app's own git clone against git" (Tools/ci/native-git-regression).
Checks run: native git regression (offline, ofs+ref packs vs git: fsck, ls-files, stat, status, idx bytes, parser in
random pieces, corrupt pack) passed; online scratch check (Spoon-Knife + deepen = upstream 3 commits; git/git 4981
objects in ~15 s) passed on rerun (first run aborted in Linux Foundation URLSession `_MultiHandle` teardown, a Linux
corelibs path); log regression (new expectations) passed. Not compiled here: the iOS-only files (SwiftUI/UIKit).
Not verified on a device: everything UI / VM / network on iOS.
Next: ask before commit/push; then CI build of the IPA (cache restore keeps it incremental).
Result (2026-12-04): committed 3e62d4d, pushed to main (user approved). Build IPA run 47283624909 success (DerivedData
restored, app build 5 min) → release v8.3.0-b160 (Cityiscoding-Unsigned.ipa, .vsix, SHA256SUMS). Linux guests run
47283624879: regressions job success (incl. the new native git step); boots dietpi, openwrt, void, ubuntu-minimal,
alpine success; alpine-tiny failed at "Fingerprint the guest scripts": upstream rename, not this change.
Alpine rename (evidence: dl-cdn index pages and image .yaml, 2026-12-04): cloud images are named
`generic_alpine-X-aarch64-uefi-{tiny,cloudinit}-rN.qcow2` up to 3.24.1, `alpine-X-aarch64-{tiny,cloudinit}-rN.qcow2` from
3.24.2 (yaml `firmware: limine`, qcow2 for nocloud/oci). The app's pattern kept matching 3.24.1 in latest-stable; Alpine
3.25.0 (published 2026-12-04 01:33 UTC) moved latest-stable, which has no old name → the app's "Alpine Tiny" (and hidden
alpine-cloud) find nothing for a new download (a cached image is still used). Prepared, not applied:
scratchpad fix-alpine/alpine-rename.patch (both names, `LinuxDistro.isOlder` compares from the first digit, the same in
the CI helper; sizes 139/207 MB); its pattern check on the real 3.25 and 3.24 indexes passed. Local boot of
alpine-3.25.0-aarch64-tiny-r0 (QEMU 10.0.13 TCG + AAVMF, the CI harness with local firmware paths, scriptgen from the
patched catalog): UEFI → Limine 12.11.3 → Linux 7.3.7-1-virt, "Welcome to Alpine Linux 3.25"; configured from the app's
seed in 3 min; hooks, key login + 5 fresh connections, toolchain job, idempotent hooks, checks-ok, 9p round trip all ok,
again after QEMU restarted as a new process. graphify (report-only) still running after 25 min on the first boot (local
TCG); run stopped during the second boot's graphify step (/tmp is tmpfs, 89% full), so no formal PASS line.
Fixing needs the user's go-ahead (new commit + push).

## Request 12 (2026-12-04) — 8.3.1 (build 35): Alpine cloud image rename
User approved: apply the prepared fix, bump to 8.3.1 / 35, commit, push to main, follow the IPA build and alpine-tiny.
- LinuxDistroCatalog: alpineTiny / alpineCloud patterns accept both names
  (`(?:generic_)?alpine-X-aarch64-(?:uefi-)?{tiny,cloudinit}-rN.qcow2`); `LinuxDistro.isOlder` orders names from the
  first digit (version, not prefix) for `newestFile`; sizes 139 / 207 MB. VirtualMachineService.cachedCloudImage uses
  `isOlder` (a cached 3.24.1 image still matches; the newest version wins). guest_boot_test.pattern_image: same order.
Checks: pattern check on the real 3.25 + 3.24 index pages (3.25.0 tiny/cloudinit; 3.24.4 over 3.24.1 in a mixed folder;
old pattern finds nothing on 3.25) passed; scriptgen hooks/graphify parse; fingerprints of alpine, dietpi,
ubuntu-minimal, alpine-tiny, openwrt, void computed. VirtualMachineService.swift not compiled here (iOS-only).
Result: committed 1fa4d28, pushed to main. Build IPA run 47299493777 success (DerivedData restored, app build 2 min) →
release v8.3.1-b161. Linux guests run 47299493760 success: regressions + real boots of dietpi, ubuntu-minimal, openwrt,
alpine, alpine-tiny (alpine-3.25.0 tiny, configured in 1 min, Alpine Linux v3.25 checks-ok), void.
Seen, not fixed (pre-existing, also in run 47155942136 on 3.24.1): graphify install fails on Alpine guests (tiny and ISO):
tree-sitter builds from source and the guest has no `cc`; Void builds it in 157 s. CI warns that actions/*@v4 run on
Node.js 20 (deprecated, forced to Node 24). alpine-tiny's PASS notice is past GitHub's 10-notices-per-step cap (step
conclusion is the signal).

## Request 13 (2026-12-04) — done: 977a151 (8.4.0 / build 36) on main, CI passed: "hoàn thiện" the three open items + "graphify cần được tự động cài ở tất cả terminal linux"
Items: (1) graphify must install (automatically) on every terminal Linux; (2) Auto RAM vs iOS background kills;
(3) CI actions @v4 → versions on Node 24. Ask before commit/push. Version bumped to 8.4.0 / build 36 (project.yml).
Evidence (1): CI run 47299493760 graphify: ok on dietpi (399 s), ubuntu-minimal (117 s), void (157 s); fails on
musl guests alpine, alpine-tiny, openwrt. graphifyy 0.9.126 (requires >=3.11.5,<3.15) on aarch64-musl: 13 pins have
no musllinux aarch64 wheel on PyPI: tree-sitter 0.25.2 (per-Python) and grammars cpp 0.23.4, groovy 0.1.2, java 0.23.5,
json 0.24.8, julia 0.23.1, kotlin 1.1.0, objc 3.0.2, php 0.23.11, ruby 0.23.1, typescript 0.23.2, verilog 1.0.3,
zig 1.1.2. Grammar sdists lack src/tree_sitter/parser.h (compiling in the guest cannot work); tags v<version> exist
(groovy: amaanq/tree-sitter-groovy). uv reads --python-version 3.11 as 3.11.0 (picks graphifyy 0.9.112): resolve per
CPython at the lowest accepted patch (3.11.5, 3.12.0, 3.13.0, 3.14.0); numpy/networkx pins differ 3.11 vs 3.14.
Done (1):
- Tools/ci/graphify_wheels.py: `plan` (uv pip compile per CPython 3.11-3.14, per-Python musl wheel coverage, sources =
  sdist then GitHub tag archive, compares with the published manifest → build=true|false) and `manifest`
  (`graphifyy V` / `wheel sha256 file name==ver` / `exclude name ver` / `failed name ver`).
- Tools/ci/graphify-wheels-build.sh: in quay.io/pypa/musllinux_1_2_aarch64, sdist then tag archive, version must equal
  the pin, non-abi3 wheels for every CPython 3.11-3.14, auditwheel repair, a package lands whole or not at all.
- .github/workflows/graphify-wheels.yml: workflow_call + dispatch(force) + weekly; ubuntu-24.04-arm; publishes (main
  only) to prerelease `graphify-musl-wheels` (--latest=false): wheels first, manifest last, stale assets deleted.
  linux-guests.yml calls it (job permissions contents: write); boot `needs` it with `if: !cancelled()`.
  build-ipa ignores the new workflow file. Repo is public (API 200 without auth) → VMs download without a token.
- GraphContext: `installScript` (install only, silent when installed) + `vmScript` = installScript + update.
  musl: manifest + SHA-256-checked wheels, `uv tool install --no-build --find-links W [--overrides never-marker
  excludes] graphifyy==V`; without the manifest `uv tool install --no-build graphifyy`; never builds on musl.
  glibc: unchanged (PyPI, then devtools + build). scriptgen `graphify-install` prints installScript.
- Automatic install: ProjectMapService.installGraphifyIfNeeded (autoGraphify setting, VM connected, quick
  `command -v graphify || exit 1` check — ash/dash answer 127 — then installScript, 40 min, note + diagnostics log,
  6 h backoff after failure); AlpineProvisioner.runIfNeeded → installGraphifyInBackground (after the packages, not
  while a run is going, same Wi-Fi-only rule) and again when a usable network returns. Toggle label now says it installs.
- guest_boot_test.check_graphify: graphify-install (as the app after boot), again (must be silent, exit 0), then build +
  update; notice says "from the prebuilt musl wheels". Fingerprint includes the graphify-install script.
Done (2): Auto RAM grows at most to backgroundSafeMB (35 % of physical RAM − reserve, 256-aligned); Debug.txt case
(5636 MiB phone, 1536 configured) stays 1536 instead of 2304; preflight log + settings footnote show the limit.
Done (3): checkout@v7, cache@v6 (+restore/save), upload-artifact@v7 in all workflows.
Local checks (2026-12-04): plan run → 13 to build, all with sdist + tag archive; build script run locally (glibc x86_64,
fake auditwheel, cc wrapper for uv's clang-built CPython flag): tree-sitter from sdist (cp312, cp313), groovy/zig fail on
parser.h from sdist then build abi3 from the tag; manifest ok; uv pip compile --no-build --find-links (fake musl
aarch64 wheels) resolves on 3.11.5 and 3.14, fails without them, drops zig with the override; install script against a
local stand-in release (musl branch forced): exit 0 in 176 s, verilog excluded, `failed` line ignored, second run
silent; update script builds the graph (verilog file skipped with graphify's warning). scriptgen (Swift 6.1.2) builds;
both scripts parse in dash, busybox sh, bash; skills regression passes; workflows parse (PyYAML) with the new wiring;
all 6 guest fingerprints compute. Not run: iOS compile (CI IPA build), the arm64 wheel job, real musl guests.
Next checks after push: graphify-wheels job (arm64) builds + publishes; linux-guests notices for alpine, alpine-tiny,
openwrt say "installed from the prebuilt musl wheels"; IPA build passes.
CI on 977a151 (2026-12-04): IPA build success → release v8.4.0-b162 (still "latest"); Build Server success; Linux guests
run 47317619652 success. graphify-wheels job (arm64, 2.5 min) built all 13 → prerelease graphify-musl-wheels:
manifest-aarch64.txt (graphifyy 0.9.126, tree-sitter 0.25.2 cp311-cp314, 12 grammars cp39-abi3 musllinux_1_2_aarch64,
no excludes), 17 assets, 3.8 MB. Guests (all PASS): graphify installed from the prebuilt musl wheels on alpine 55 s,
alpine-tiny 40 s, openwrt 56 s; void 108 s, ubuntu-minimal 51 s, dietpi 301 s (no python3 in the CI image: uv's CPython
3.15; uv ignores graphifyy's <3.15 cap, still 0.9.126); second install run silent everywhere; build + update ok.
Node.js 20 deprecation annotation gone. Pre-existing (also with checkout@v4, not changed): "git failed with exit code
128" on every job — the index holds gitlink .claude/worktrees/improvements-8 (160000) without .gitmodules.
Not observed: the app on an iPhone (automatic install after boot, Auto RAM limit in the log / settings).

## Request 14 (2026-12-04) — 8.5.0 (build 37), shipped (a489e51)
Request (verbatim summary): read the code with /graphify, then: (1) key bar "^V" → the word "dán"; (2) PiP is lost when
the user switches apps: fix it, make it smooth/optimized and operable; (3) codespace project folder list in the explorer
with updates; after a codespace connects, a list of its terminals that updates when the codespace is stopped; several
codespaces per repo; (4) VS Code / Cursor desktop-like layout (file list + editor + terminal at once), better rotation,
fit every iOS screen ratio. Debug.txt (build 36, iPhone15,3, iOS 26.2) was pasted: no PiP lines at all; ~10 quick
foreground/background cycles 13:06–13:07; app never relaunched (no jetsam); footprint ~2.06 GB; codespace start 64 s.
Findings (source):
- PiP: `didBecomeActive` stops PiP on every activation (also Control Center / alerts / app switcher peek); after a
  return, re-arming waits 2 s, so leaving within 2 s (log: "background after 1 s on screen") finds no fresh frames;
  automatic start from inline is not guaranteed for sample-buffer sources (hidden 160x90 layer at alpha 0.01). No PiP
  logging; the audio session is activated once and never again after an interruption; LocalDaemonService resets the
  category (mode default) when it starts its silent loop.
- Codespaces: "Đã dừng… 0:58" next to an "Đang chạy" badge = URLSession served GitHub's cached single-codespace GET
  (GitHub sends Cache-Control max-age=60) while the list URL was fresher → cachePolicy must ignore the local cache.
  Codespace tabs are titled "<distro> N" (runInNewTab → newSession). Explorer only shows local folders.
- Layout: explorer is always an overlay drawer with a dim backdrop (LeftExplorerDrawer in a second GeometryReader in
  MainIDEWorkspaceView.body), right AI panel docks at width >= 680, activity rail only for regular size class.
Added mid-task (same day): (5) every agent must recognise every skill available in the system; improve the integrated
skill management; (6) finally optimise the app's UI and the system. After all 6: push everything to GitHub `main`;
the user allowed using the token without asking again (no confirmation needed for this commit/push). Reading: "hệ
thống" = the app (same request series). Still never commit .agents/skills/*, .claude/mcp.json, .claude/worktrees/*,
untracked .claude/skills/* links.
Plan / status:
- [x] 1 paste key (AlpineTerminalView: PASTE key, title DÁN, doc.on.clipboard, teal)
- [x] 2 PiP: AppPiPService rewritten (window kept across app switches, closeOnReturn opt-in, arm at once, one-tap
  PiP button on the terminal tab bar, silent keep-alive while open in background, pages per terminal tab + agent,
  restore opens the shown tab via .cityiscodingPiPRestore, CVPixelBufferPool, full "pip" logging). Parse ok.
- [x] 3 codespaces. New files: Services/CodespaceSync.swift (helper `cityiscoding-cs` shell|exec with OSC 777
  begin/end markers wrapped for tmux passthrough, ControlMaster exec; list/fetch/push/rename/delete/mkdir scripts;
  CodespaceListing/Manifest/SyncPlan/MarkerScanner), Services/CodespaceWorkspaceService.swift (copy in
  Documents/_Codespaces/<name>/<repo>, serial chain, presence check before every send: never starts a stopped
  codespace, localDeletes while stopped, conflicts kept local, periodic 20 s→300 s, stops 30 min after last use),
  Views/Sidebar/CodespaceWorkspaceBanner.swift. CodespacesService: cachePolicy reloadIgnoringLocalCacheData,
  prepareGuest/exec/presence/watchInUse/checkInUse/appBecameActive, stop/delete close the codespace's tabs,
  create(displayName:). Terminal tabs: session.codespace/plainTitle, scanner in onOutput, cloud chip, "+" menu
  Codespace section. CodespacesSheet: grouped by repo, "Tạo thêm", name field, "Dự án" button, tab count.
  App: notifications cityiscodingShowTerminal / cityiscodingOpenCodespaceProject; mutation hook; root change;
  scene active. LinuxStorageLayout: _Codespaces skipped.
  Checks run: shell scripts in dash/busybox/bash (syntax + functional with stub gh/ssh, GNU and busybox find),
  real tmux 3.5a passthrough of the markers (client attached), Swift plan/scanner unit checks, type-check of the
  three services with stubs (swiftc 6.1.2 -swift-version 5: 0 errors/warnings), end-to-end harness 25/25
  (scratchpad e2e/, Documents redirected via user-dirs.dirs; NOTE: corelibs ignores $HOME for documentDirectory —
  an early run created /home/city/Documents, removed; harness now aborts unless Documents is in the sandbox).
- [x] 4 layout: Views/Components/IDELayoutPlan.swift (pure: rail when regular or landscape; explorer docks from
  700 pt; editor ≥ 300 pt; agent side-by-side only if it fits, else drawer; status bar only with rail and height
  ≥ 500). CityiscodingApp: explorerDrawer(docked:canDock:) shared by the docked column and the drawer, resize handle
  (12 pt, saved on drag end, double tap = 260), @AppStorage 3012.layout.dockExplorer, windowSize/windowWasWide closes
  the docked explorer when rotating to a narrow window, rightAISplitSection(maxWidth:). LeftExplorerDrawer: isDocked
  + onToggleDock (pin button), every close after an action → dismissIfFloating() (X still closes). Checks: layout
  unit test over 320–1400 pt (scratchpad layout/), parse ok.
- [x] 5 skills: Services/AgentSkillBridge.swift (SkillAgent, documented folders per CLI with sources, VM script:
  prune dangling links → adopt real skills from the VM disk ($CLAUDE_CONFIG_DIR/skills, accounts/*) into
  ~/.agents/skills → link every personal skill into ~/.agents/skills, ~/.claude/skills, /var/lib/cityiscoding-home/
  .claude/skills, accounts/claude-*/skills, accounts/cursor-*/.agents/skills; linkProjectSkill = npx-skills layout).
  AgentSkillLibrary: SkillFolder list (all agents' project + home folders), LibrarySkill scope/folder/readers,
  collect(), syncAgents (once per VM + on change, never boots the VM), claudeCodeReads/agentsSeeing, project
  installs/learn → .agents/skills + .claude/skills link, delete/copyToGlobal/update/saveQuickCommand.
  Views/Panels/AgentSkillsSheet.swift (manager: agents status + relink, project/global/built-in lists, detail
  editor, quick "/" commands with save-as-SKILL.md, skills.sh search/install, stack suggestions) replaces the old
  "/" skill sheet; /skills opens it (.cityiscodingShowSkills); settings link. claudePrompt injects only skills
  Claude Code cannot read; syncs before a VM run. Checks: bridge script in dash/busybox/bash (fake VM, 3 runs,
  idempotent, prune), linkProjectSkill, type-check (stubs; the old bm25 idf line needs splitting on Linux only),
  21 library checks in a sandbox (Documents redirected, guard refuses otherwise).
- [x] 6 UI/system pass: evidence from Debug.txt: every "memory warning" came 5-60 s after "scene phase: background"
  (builds 31-33), and later sessions start "previous session incomplete". On a memory warning the app now drops
  rebuildable caches (URLCache, parsed graphify graph → re-read by the next ensureFresh, skill ranking tokens,
  parsed diffs) and logs memory 1 s later ("caches released"). Docked explorer stays open when the rail opens
  Extensions/Settings. Typing still republishes WorkspaceManager.openTabs per keystroke (pre-existing): the docked
  explorer's FileTreeView re-flattens expanded rows each time (LazyVStack renders only visible rows) — noted, not
  changed.
- [x] version 8.5.0 / build 37 (project.yml), all 23 changed Swift files parse, graphify update (no diff left).
- Not mine, left untouched and NOT staged: working-tree deletions of .cursor/rules/graphify.mdc and
  .cursor/rules/skills.mdc (appeared during the session), .claude/mcp.json, .claude/worktrees/improvements-8.
- [x] Pushed to main: da97382 (8.5.0) → CI failed: AgentSkillsSheet.swift `if` around ToolbarItem needs iOS 16
  (ToolbarContentBuilder.buildIf) → a489e51 moves it inside the item → CI "Build Cityiscoding Unsigned IPA" run
  47361126256 success; no new warnings in the changed files (3, same as 8.4.0). Not run: the app on a device.
  Lesson: no `if` directly inside `.toolbar {}` while the target is iOS 15.
checks, commit + push main, CI watch, Telegram.

## Request 15 (2026-12-04) — 8.6.0 (build 38), shipped
Request (verbatim): "Tốc độ khởi động ứng dụng còn quá chậm và bị màn hình đen mất khoảng 10 giây mới hiện giao
diện. Và khi tôi ấn kết nối với skikdebug, hoặc stos debug thành công và chuyển qua app Cityiscoding thì bị đơ không
hiển thị gì sau đó thì bị văng app. Hãy tìm nguyên nhân và khắc phục tình trạng này" + mid-task: "Cải tiến hệ thống để
hỗ trợ không JIT và có JIT đều có thể hoạt động với hiệu xuất tối ưu nhất, hệ thống mượt mà nhất và không lỗi .Sau
khi khắc phục tôi muốn kiểm tra lại toàn bộ hệ thống và chức năng để đảm bảo mọi chức năng đều ổn định mượt mà không lỗi."
No new Debug.txt / crash log supplied. Old log (builds 31-36): JIT VM started ~1 s after returning from StikDebug
(builds 31, 36), launches fast except build 32 (8 s from "launch" to first scene event).
Evidence (StikDebug/StikDebug StikDebug/Scripts/universal.js, header "last updated 2026-29-03", read 2026-12-04):
- brk #0x69 → JIT26HandleBrk0x69: x0 = 0xE0000069, PC+4, region NOT prepared, no detach.
- brk with an immediate not in legacyCommands (e.g. Swift trap brk #1): "Skipping breakpoint", PC not advanced, `c`
  → re-traps forever = app frozen while attached. No auto-detach, no stop limit.
- brk #0xf00d x16: 0 detach, 1 prepare region, 2 JIT26NewBreakpoints = eval(script at x0, length x1) — length is
  sent DECIMAL in the hex `m` packet (reads parseInt(dec,16) bytes); hexToAscii stops at the first NUL.
- tid/x0/x1/x16/pc are top-level `let`s (visible to eval'd code and to legacyCommands handlers); eval is caught.
- StikJIT INTEGRATION.md documents only x16 = 0 / 1.
Root cause (JIT): prepareForQEMU treated any attached debugger as Cityiscoding's own script when the app had
requested one in the last minute (scriptRequestedAt) → if StikDebug/StosDebug attached universal.js instead (connect
from its own UI, per-app script), QEMU's brk #0x69 got 0xE0000069 and ran from an unprepared region (crash), and any
trap under universal.js freezes the app.
Done (8.6.0 / build 38):
- [x] JIT handshake: Bridge/a3012_jit.c/.h marker global (+ address/read/clear) and a3012_jit26_detach (x16=0);
  StikDebugJITScript.source(markerAddress:nonce:pid:) writes the request nonce with `M` right after vAttach (only into
  the requesting pid) and clears it before every `D`; relaunch script carries no marker (answers x16=2 instead).
  JITStatusService: requestNonce per request, ownScriptAttached, attachedScriptServesQEMU (wait 3 s for the mark,
  else adoption probe with crash guard: adopted / refused → detach (x16=0) / noAnswer), never starts JIT under an
  unverified script (automatic mode falls back to no-JIT with a message); releaseDebuggerIfUnneeded when the no-JIT
  engine starts or JIT arrives while a no-JIT VM runs; auto request waits 1.5 s after launch, skips while a VM start
  is in flight or a VM already runs; "jit" records in Debug.txt. Adoption buffer padded for universal.js's decimal
  length (215 B script → 533 B read).
- [x] Launch: AIAgentService history read off-main (placeholder chat, merge, nothing saved before it is in), saves
  coalesced (0.7 s) and encoded off-main, flushed on resign/background; PCSyncService queues edits only with a target
  (key / LAN / WAN / live session), outbox read/written off-main, snapshot + flush wait for the saved outbox, an
  undeliverable outbox is dropped (logged); extension host files written off-main (workbench layout/hook now
  nonisolated); VM auto-start + engine preload wait until the app is active (+0.3 s).
- [x] Hardening: SIGPIPE ignored from launch; stdout/stderr copies to the original fds non-blocking, given up on error
  (a debugger-opened pipe nobody reads could block every printing thread). Hang monitor pings from +0.5 s.
- [x] Diagnostics: LaunchTiming (process start → app code, → first screen, → active, slow inits ≥ 50 ms: workspace,
  agent, PC Sync, extensions, storage migration; debugger-attached flag) one line per launch.
Checks run: node simulation of both scripts against a fake debugserver incl. the real universal.js (sha256
e9828331a815c10c2077df6c66c2a974dfec235d03231aba4e50044c6015ea14): 19/19 (scratchpad jitsim/); Swift type-check +
run of StikDebugJITScript with C stubs (14/14, tc3/); LaunchTiming type-check + run with stand-ins (tc4/); arm64
object of a3012_jit.c: mov x16,#2|#0; brk #0xf00d; ret; parse of every changed Swift file. Not run: the app on a
device (no device here); CI compile pending.
Not changed (noted): every keystroke republishes WorkspaceManager.openTabs (root view + docked explorer re-evaluate);
TCI/JIT QEMU arguments reviewed, no evidence-based change (cortex-a76, MTTCG, tb-size 128 MB under the script).
Enabler evidence (read 2026-12-04, main branches):
- StikDebug/StikDebug: UI connect = debugApp(withBundleID:) → process_control_launch_app(start_suspended = true):
  a NEW suspended process, then the script. Without a script for the app (none assigned; AutoScriptAssignments lists
  only named apps, not Cityiscoding) runDebugServerCommand sends vAttach then D: nothing stays attached. URL request:
  script-data / scriptData / script_data, pid preferred over bundle id (debugApp(withPID:)).
- stossy11/StosDebug (pushed 2026-04-01): scripts/universal.js is byte-identical to StikDebug's (same sha256);
  Scripts.getScriptFromName("Cityiscoding") → universal (UI connect and URL without script); URL host enableJIT,
  keys bundleId / appName / pid / relaunchApp / forcePID / script (EnableJIT); with relaunchApp=false
  DeviceManager.startDebugApp takes its `else if let bundleID` branch (launch suspended, kill_existing false, PID
  from that call): whether that returns the running PID is unverified (device check).
- Known limit, not changed: a manually assigned legacy.js / classic.js (UTM script) steps over only brk #0x69 and
  re-traps forever on the adoption call (brk #0xf00d) → one freeze, then the 12 h crash guard and its message.
  A signal-based script check was rejected: it needs a handler next to QEMU's / iSH's, untestable without a device.
Launch-time review of 8.5.0 additions: Codespaces hooks return unless a codespace project is in use; PiP start only
registers observers (controller + audio session 2 s after active, only with auto-PiP on); skill library has no launch
work (custom skills = one small UserDefaults decode). SkillRegistry.install: URL(string:)! → throws badResponse.
Commits: 4a49b3d (8.6.0 main change; its iOS run was superseded), e7ef9fb (preload helper moved into
MainIDEWorkspaceView where `Self.` is used; SkillRegistry) → CI failure "multiple global actor attributes" (helper
inserted between openInitialVM and its @MainActor), 57ec9e8 fix.
CI: iOS build 57ec9e8 success (run 47381126802) → release v8.6.0-b167 (Cityiscoding-Unsigned.ipa, vsix, SHA256SUMS);
Linux guests boot test e7ef9fb success (run 47379390498: 6 guests + control/log/display regressions; 57ec9e8 is
outside its paths). 4a49b3d guests run: openwrt failed at "Install QEMU and the AArch64 firmware" (runner step),
then cancelled by the next push.
[x] Telegram, report. Next: user's device run (cold launch, JIT by request, connect from StikDebug / StosDebug UI,
no-JIT VM, PC Sync, chat history) and their Debug.txt ("launch timing", "jit" lines) + any .ips.

## Request (2026-12-05): frozen black screen after switching back from StikDebug / StosDebug (8.6.0 build 38)
User's Debug.txt (iPhone15,3, iOS 26.2): "asking StikDebug to attach with Cityiscoding's script" → "background after
29 s" → nothing more; next session "previous session incomplete (last seen … in background)" 3.5 min later. Twice.
Root cause (source + simulation, not seen on a device): StikDebugJITScript handed every non-brk stop back with
`vCont;S<sig>:<tid>` = single STEP of that thread, every other thread suspended (debugserver
SetDefaultThreadActionIfNeeded(eStateStopped)); `resume()` kept the step's T05 as the next stop → step again, up to
20000 rounds × 2 round trips while the main thread never ran. Any signal while attached (XNU stops a traced process even
for an ignored SIGPIPE), a late SIGSTOP, T00, or EXC_BAD_ACCESS (re-faults → "freeze then crash") triggers it.
universal.js also sends S but discards the step reply and sends `c`. Which signal hit on the device: unknown.
Enabler flows (read 2026-12-05): StikDebug RunJSView.runScript → resumeTargetApp() (process_control_launch_app
kill_existing=false: foregrounds Cityiscoding) BEFORE evaluateScript, script runs with StikDebug in background
(DebugKeepAliveLease); after the script: raw 0x03 then D. StosDebug: no resume, vAttach while Cityiscoding is suspended
in background → SIGSTOP taken when the user switches back, StosDebug (then background) must answer.
Changes (8.6.1, build 39):
- StikDebugJITScript body: never steps; signal → `vCont;C<sig>:<tid>;c` (no tid: `C<sig>`); SIGSTOP / non-brk T05 /
  T00 → `c`; 0x91–0x95 (Mach exception) → detach (crash normally); same stop 51× or > 2000 stops → detach; empty
  reply 3× or E reply → detach; brk only for T05 at a brk insn. Detach writes a Report word (tag 0xC1, reason, cause,
  last signal, signals, continued, prepared) at REPORT_ADDR (header const; source(markerAddress:reportAddress:nonce:pid:)).
  StikDebugJITScript.Report decodes + names signals/exceptions.
- Bridge a3012_jit.c/.h: a3012_jit_script_report + a3012_jit_report_address / a3012_jit_report_take (atomic exchange).
- JITStatusService: noteDebuggerState (logs attach/detach, from refresh() and requestEnable()); releaseWhenIdle: own /
  adopted script asked to detach 60 s after it is seen attached unless VM startInFlight (then re-armed);
  collectScriptReport (refresh() and VirtualMachineService.setJITStartPending(false)); noteReturn on
  willEnterForeground (≤ 10 min after a request or attached); autoRequestIfNeeded returns on TXM (usesScript).
- LocalDaemonManagerSheet: auto-request toggle hidden on TXM. AppDiagnosticLog: F_SETNOSIGPIPE on the original
  stdout/stderr fds (Darwin only).
- CI: Tools/ci/jit-script-regression (main.swift prints the app's script / report summary; test.mjs fake debugserver,
  12 scenarios) + step in linux-guests.yml regressions job + path trigger for StikDebugJITScript.swift.
Checks run: test.mjs new script 12/12; 8.6.0 script through the same fake fails 8/12 with 20000 steps and threads left
suspended (fidelity check, scratchpad jit/old/); swiftc 6.1.2 -swift-version 5 typecheck of JITStatusService +
StikDebugJITScript + AppDiagnosticLog with UIKit/Darwin stand-ins (tc-jit/): 0 errors; VirtualMachineService with the
old stub set: no error at the changed lines (other errors = Linux/stub gaps); parse of LocalDaemonManagerSheet; gcc
-fsyntax-only a3012_jit.c. Not run: iOS compile (CI), device test.
Next: commit (Sources, Tools/ci/jit-script-regression, linux-guests.yml, project.yml; not CLAUDE.md / mc1h_STATE.md /
.agents), push to main only with the user's OK, then the user's device run: request JIT, switch back from StikDebug
and from StosDebug; Debug.txt lines "back in Cityiscoding…", "debugger attached/detached", "Cityiscoding's JIT script
detached: …".
Shipped: commit 156738f pushed to main (fast-forward from 4fe1e22, user's OK via question). CI: Build Cityiscoding
Unsigned IPA success (run 47400646811) → release v8.6.1-b168 (IPA, vsix, SHA256SUMS); Linux guests success (run
47400648043): regressions step 12 "Check the iOS 26 JIT script against a simulated debugserver" success, 6 guest boots
success. [x] Telegram, report. Next: device run by the user (see "Next" above).

## Request (2026-12-05, later): still a black screen when Cityiscoding asks for JIT (8.6.1); fine when opened from the
## enabler; fine on 7.0.0. Find the exact cause, fix, push to `main` without asking (granted, project GitHub token OK)
Evidence (8.6.1 Debug.txt, scratchpad debug861.txt): sessions 882366D8 and E15246BC end at "asking StikDebug to attach
with Cityiscoding's script" + "background"; no "back in Cityiscoding" line; next launch "previous session incomplete".
Same-day 8.4.0 (build 36) request came back ("foreground after 3 s") and started the JIT VM. The request URL is the same
in 7.0.0 and 8.6.1; StikDebug foregrounds the app (resumeTargetApp) BEFORE it runs the script.
Root cause (by elimination; mechanism not seen on a device): 8.6.0 (4a49b3d) added a marker write (`M` packet + log)
between `vAttach` and the first `c`; the app is stopped from `vAttach` until `c`, while it is being brought back on
screen. 7.0.0-8.5.0 sent `c` as the very next packet. Second freeze path in 8.6.1: the 60 s idle release (brk #0xf00d
x16=0) can hit an enabler that iOS has suspended in the background.
Changes (8.6.2, build 40):
- StikDebugJITScript: `Mode.serveQEMU` (7.0.0 prologue: get_pid, log, vAttach, declarations, `c`; report written only
  at detach, gated by REPORT_ADDR != 0 and pid == EXPECTED_PID) and `Mode.attachOnly` (vAttach, D). API
  source(mode:reportAddress:pid:) / base64(mode:reportAddress:pid:). Marker gone (also from the C bridge).
- JITStatusService: own script = first attach seen while a VM start waits for its own request (scriptRequestedAt only
  during that wait, ≤ scriptAttachWait 180 s); attachFollowsRequest cleared on detach or when the script's report is
  collected (noteDebuggerState collects first). requestEnable(forVMStart:) picks the mode; buttons/daemon → attach-only.
  releaseWhenIdle / idle timer removed. requestForVirtualMachine returns once CS_DEBUGGED.
- VirtualMachineService: defer releases the script when a start ends before QEMU ran; setJITStartPending(false) also
  releases; applyCPUMode skips the second request on TXM. VMSetupView button only while JIT is off.
- CI test: source <qemu|attach-only> <report> <pid>; 13 scenarios; asserts the packet after vAttach is `c` (or `D`
  for attach-only); report only at detach.
Checks: test.mjs 13/13; negative control (8.6.1 script through the new test) fails 11/13 on "packet after vAttach";
swiftc 6.1.2 -swift-version 5 typecheck JITStatusService + StikDebugJITScript (tc-jit stubs) 0 errors; VirtualMachineService
no error on changed lines (rest = Darwin-only APIs on Linux); gcc -fsyntax-only a3012_jit.c OK.

### 2026-12-06: history comparison asked ("Các phiên bản 5. 4. đều không bị như vậy"; old builds on GitHub Actions)
- Releases → commits: 5.5.0-b128 a54c807 · 6.0.0-b147 9447d59 · 7.0.0-b156 2fa6d62 · 8.0.0 1f167ff · 8.1.0 4326b5e ·
  8.2.0 fa00792 · 8.3.0 3e62d4d · 8.3.1 1fa4d28 · 8.4.0 977a151 · 8.5.0-b164 a489e51 · 8.6.0-b167 57ec9e8 · 8.6.1-b168 156738f.
  No 4.x tag exists (tags start at v5.5.0-b1, 76b9d6b, 2026-11-23); the JIT script exists since 5001d7f (5.5.0).
- Toolchain ruled out: every release build b128…b168 used Xcode 26.3 (17C529), runner image 20261111.635 (job logs).
  UIBackgroundModes [audio, location] in every release since 5.5.0. Entitlements file unchanged.
- Evidence: in every failing session lastSeen stays at the "background" time for 1.5–3.5 min although 8.6.x's
  AppHealthMonitor calls remember() every 30 s (sampleMemory, also in background) → the whole process did not run
  (debugger stop or task suspension), not just a blocked main thread. 8.6.0's hang monitor uses no signals.
- StikDebug pid flow (src JITEnableContext.runDebugServerCommand / RunJSView.runScript): QStartNoAckMode, heartbeat,
  then callback on a .background-QoS thread: resumeTargetApp() (process_control_launch_app start_suspended=false,
  kill_existing=false) BEFORE evaluateScript; after the script: semaphore, raw 0x03, usleep(500), D. send_command has
  no special handling for `M`.
- Workflow wf_2c01aac4-e86 (4 lenses: jit-flow, lifecycle, evidence, built-ipas) running.
- Review fixes applied meanwhile: release moved from setJITStartPending(false) (stderr lines reach it before brk #0x69)
  to engineDidExit; a3012_jit_traced() re-check before both brk calls (+ AdoptAnswer.detached); scriptRequestedAt
  consumed at the attach, kept on timeout (600 s window), late attach released when no start is in flight; a button
  during a start's wait re-asks with the QEMU script; relaunchWithJIT(forVMStart:) (extension patch → attach-only);
  noteReturn remember()+flush(); test scenario "right pid, no report address" (14/14).

## Request (2026-12-06, evening) — 8.6.3 (build 41): JIT via StikDebug / StosDebug still freezes; leaving + PiP return hangs
Request (verbatim): "Hãy cải tiến để khắc phục tình trạng mở JIT bằng stikdebug và stokdebug bị đơ. Và khi thoát ứng dụng
mở lại bằng PIP thì củng bị treo không thoát app được. Hãy tham khảo cách tích hợp JIT của ứng dụng mã nguồn mở có trên
github UTM để khắc phục." + 8.6.2 Debug.txt (build 40, iPhone15,3, iOS 26.2).
Log evidence: StikDebug pid requests (9BBF4A2C attach-only, 472922D8 VM-start script, A03857CA attach-only): process never
heard from again (no foreground line). StosDebug requests always produced a NEW process within 0.4-3.7 s (42D2137A→B6D8EB1E,
B6D8EB1E→DB24BB8F); DB24BB8F "debugger attached at launch" → probe adopted → QEMU + QMP up = the only working JIT start;
then "background after 8 s" and no line at all for 10 s (no PiP start / no 3 s auto-start check) → whole process stopped
or killed; next launch "previous session incomplete". Log writes are synchronous per line (not buffered).
UTM evidence (utmapp/UTM v5.0.9-2 = the engine's pinned release, commit 3d4b8d8): Platform/Main.swift settles JIT once in
main() before UI (ptrace child / entitlement / CS_DEBUGGED); UTM never opens StikDebug itself. StikDebug (63713ea,
2026-11-20): AutoScriptAssignments "UTM" → legacy.js (vAttach, `c` loop dropping other stops, brk #0x69 → prepare, pc+4,
D). URL with pid → debugApp(withPID:) + resumeTargetApp (launch_app kill_existing=false, start_suspended=false) before the
script; without pid → debugApp(withBundleID:) = launch_app start_suspended=true (new process), no resume.
StosDebug (4af27fd, 2026-04-02): pid + relaunchApp=false → `else if let bundleID` → launch_app start_suspended=true → new
process (matches the log); `script` query decoded via URLComponents.queryItems (percent-decoded) → custom script runs.
Changes (commit 866b1a9, pushed to main with the user's OK; CI IPA run 47667801483 success → release v8.6.3-b170):
- JITStatusService: on TXM every request = launchWithJIT: URL without pid (StikDebug bundle-id + script-data, StosDebug
  bundleId + appName + script), LaunchIntent {at, forVMStart, enabler} in UserDefaults (3012.jit.launchIntent, 300 s),
  VMOpenRequest saved from resumeAfterRelaunch (VirtualMachineService.start sets it), sessions persisted, saveNow, then
  _exit (0.7 s after save, 4 s cap); one launch per process. forVMStart forced when a VM is installed (new process
  auto-starts it). New process: adoptLaunchIntent before refresh → attached at launch = own script (scriptRequestedAt),
  30 s launch grace, then release when no start came (only while active); no debugger at launch → first VM start
  returns a problem instead of relaunching again (loop guard), later starts may ask again.
  noteLeaving (willResignActive): debugger attached → log + remember; own/adopted script released unless a VM start is
  in flight or in launch grace. confirmDetachedAfterQEMU: P_TRACED must clear within 8 s after QEMU start, else log +
  release. relaunchWithJIT uses launchWithJIT. Non-TXM keeps the pid attach (no script).
- VirtualMachineService: resumeAfterRelaunch before prepareForQEMU; confirmDetachedAfterQEMU after engine start.
- project.yml 8.6.3 / 41.
Checks: swiftc 6.1.2 -swift-version 5 typecheck JITStatusService + StikDebugJITScript + VMOpenRequest with stubs (scratchpad
tc/): 0 errors; harness: stale intent ignored + cleared; first start after a launch without debugger returns the message
(no relaunch); second start asks again. Not run: iOS compile (CI), device. Script source unchanged (CI test still valid).
Not established: why the StikDebug pid attach stops the app; why DB24BB8F stopped at background (debugger state then not
logged — now logged by noteLeaving / confirmDetachedAfterQEMU).

## Request (2026-12-06, night) — 8.6.4 (build 42): JIT on during terminal setup; leave app → PiP → tap PiP's "back to the app" → app hangs
Request (verbatim): "Trong lúc thiết lập termnal và tôi đã bật JIT thành công. Nếu người dùng thoát app và PIP hiện lên sau
đó tôi ấn vào PIP nút phóng to để trở lại ứng dụng thì bị treo. Hãy tìm những công nghệ kỹ thuật mới để khắc phục vấn đề
này để đảm bảo ứng dụng và hệ thống hoạt động mượt mà" + "Tiếp tục". No new Debug.txt supplied.
Findings (source):
- UnixSocketStream: every console read (≤16 KB) was its own DispatchQueue.main.async block, unbounded; consoleReceived
  re-stripped ANSI, rebuilt consoleTail, fed SwiftTerm (VMConsoleView in the setup fullScreenCover) per chunk, also in
  the background behind PiP → main-queue backlog the restore tap had to wait for (mechanism by reading; not observed).
- AVAudioSession setCategory/setActive + AVAudioPlayer.play on the main thread in PiP (didBecomeActive → armIfNeeded,
  willResignActive, keep-alive) and LocalDaemonService (willEnterForeground → syncKeepAliveState).
- Several didBecomeActive / scenePhase .active handlers fire together on the return (updater, PC Sync, Codespaces).
Changes (commit cf119c1 on main, user OK; CI IPA run 47672398097 success → release v8.6.4-b171):
- UnixSocketStream: reads (64 KB) collect under a lock, at most one main hop pending; console pendingLimit 1 MiB
  (oldest dropped, counted), QMP unlimited.
- VirtualMachineService: console views not fed in the background; held queue (newest 128 KiB, log line + dim note with the
  skipped size), drawn after didBecomeActive in 16 KB slices one per main-loop turn, later bytes queued behind (order kept);
  consoleTail from the last 4 KB of a chunk; held queue reset on VM start / first listener. VMConsoleView history 128 KiB.
- AppPiPService: PiPAudio (serial queue "3012.pip.audio") owns session config + silent keep-alive player; log
  "app active X s after the window's back button" (warning > 2 s). LocalDaemonService keep-alive through PiPAudio
  (anyPlayback: keeps PiP's movie mode), restart after interruption.
- CityiscodingApp scenePhase .active: PC Sync / Codespaces 1.2 s later if still active; AgentAutoUpdater 3 s later.
- project.yml 8.6.4 / 42.
Checks: socket harness (real AF_UNIX socket, main hop sleeps 20 ms): 8 MiB → 3 hops, all bytes in order (QMP); console
limit 1 MiB: received + dropped = sent. (EOF/close not reported by Linux dispatch: unchanged code path, Darwin-only.)
Console-hold harness: background 400 KB → 0 feeds; return → 128 KiB newest in 11 slices + note, 5 KB arriving
mid-drain appended in order, last byte correct. PiPAudio typecheck with AVFoundation stubs 0 errors; -parse of all 6
changed files ok. Not run: iOS compile (CI), device.

## 8.6.5 / build 43 — faster VM image downloads + background download (2026-12-07)
Request: "Tốc độ tải các tệp iso còn quá chậm…" + "Cải tiến luôn hỗ trợ tải xuống chạy nền khi người dùng thoát app".
User authorized pushing to main without asking (2026-12-07).
- SegmentedDownloader.swift (new, Foundation-only): probe Range bytes=0-0 (206 + Content-Range total, final URL after
  redirect, ETag/Last-Modified validator); 8 connections (own ephemeral URLSession each), 8 MiB pieces, pwrite into
  preallocated .part; If-Range; 206 start checked; retry 5x backoff; hasher thread follows contiguous prefix (pread);
  resume via <part>.state (total, chunk, validator, done[]); 200/no-size → one plain stream. Board owners:
  nobody/foreground/background/done. enterBackground(): pause, cancel fetchers, hand all unfinished pieces to PieceHandoff;
  enterForeground(): cancel handoff, pieces back to foreground. handoffFinished/Dropped static (live registry by path;
  no live run → write into .state).
- BackgroundPieceService.swift (new): background URLSession "com.cityiscoding.vm-download", isDiscretionary false,
  sessionSendsLaunchEvents; downloadTask per piece (taskDescription = JSON piece+job), 206 + start check, writePiece
  into .part, handoffFinished; pending flag in UserDefaults; urlSessionDidFinishEvents → completion handler.
- CityiscodingApp: CityiscodingAppDelegate (@UIApplicationDelegateAdaptor) handleEventsForBackgroundURLSession;
  activateIfPending at launch after VirtualMachineService.shared.
- VirtualMachineService.fetchVerified → segmentedDownload (progress %, MB, MB/s, connections, ETA; observers
  didEnterBackground → handOffInBackground (UIKit bg task) / willEnterForeground → enterForeground; log line
  "download: X MB in s (MB/s), n connection(s), resumed, host"); digest mismatch after resume → discard + once again.
  CryptoStreamingDigest (SHA256/512 by length) replaces DownloadProgress.
Checks (Linux harness, local throttled Python server 4 MiB/s per connection, 48 MiB): 1 conn 12.1 s 4.0 MiB/s;
8 conns 2.0 s 23.8 MiB/s; no-range server 1 stream ok; 302 redirect ok; cancel → state kept → resumed 24 MiB, digest ok;
dead server → error. Hand-off (fake handoff): back to foreground ok, stays in background ok (10 pieces), app ended →
state file → reopened 0.1 s resumed whole, digest + bytes identical. Type-check with UIKit stubs: 0 errors in changed
code. Not run: iOS compile (CI), real background URLSession on device, real-network speed.

## 8.6.6 / build 44 — download writes + PiP restoration (2026-12-07)
- Request: improve slow ISO download; fix freeze expanding PiP during JIT-enabled VM setup; auto-push main.
- Evidence: supplied build43 log Alpine 101.9MB/171.2s, eight connections; JIT detach and QMP successful, last line background. No stack or restore callback evidence, so root cause not proven.
- Commit 4fcc8bb pushed normal fast-forward to main.
- Downloader: header-only cancellable Range probe; bounded 256KiB disk writes instead of write per callback; successful tail flush and failed/cancelled tail discard.
- PiP: restore completion passed through proxy to main-actor UI preparation, completes next main turn; no synchronous scene activation wait. Pause frame production during restore, coalesce pending forced frame, respect renderer readiness, defer rearm. Lifecycle diagnostics added.
- Console: separate immediate installer/control listeners from rendering listeners. VMGuestSetup opts out of rendering hold. Buffer UI during inactive too, pace large foreground/backlog chunks at 4KiB/16ms.
- Tests: Tools/tests/segmented_downloader_regression.py six cases pass, including byte equality/resume/retry/cancel/header-only fallback/buffering. Tools/tests/pip_restore_regression.py callback ordering and pause pass with AVKit stand-ins. Tools/tests/console_replay_regression.py control delivery in background, UI hold, ordered replay, live interleaving, large active burst pass with UIKit stand-ins. Swift frontend parse passed four changed Swift files, downloader Linux typecheck through harness. Not full local iOS compile.
- graphify update . completed. Runtime/** Engine/qemu/** and unrelated local changes not staged.
- IPA CI polling background task bu0vsoxdh pending. No real iPhone or actual network speed measurement.
- Apple docs consulted: AVKit restoration delegate and AVSampleBufferVideoRenderer readiness. No source establishes a PiP-specific deadlock on this device. Newest SDK-only APIs not adopted; Swift5/iOS15 kept.
- Additional JIT regression: compiled StikDebugJITScript.swift with Tools/ci/jit-script-regression/main.swift; all fourteen packet-order/continue/detach scenarios passed. Initial invocation without binary only printed usage, then corrected command passed. These mocks do not reproduce device PiP freeze.
- Final IPA outcome: workflow 47729792028 completed success for exact commit 4fcc8bb323b891c76b4ae967c2d61f7e228e742e. Release v8.6.6-b173 published with Cityiscoding-Unsigned.ipa, cityiscoding-vscode-sync.vsix and SHA256SUMS.txt. iPhone integration and real-network speed remain untested.

## 8.6.7 / build 45 — restore legacy PiP policy (2026-12-07)
- User: PiP restore button and plain multitasking return still freeze after successful VM install, releases 4–7 did not. Explicitly asks restore old PiP config and YouTube-like return. Screenshots confirm native restore-full-screen button, not resizing.
- Historical baseline verified v6.0.0-b147 and v7.0.0-b156 AppPiPService files have identical SHA256 ae9832f75661f5114e48e715e467869813209aa0684b7d5e82484cc8096214b1.
- Restored close-on-active, two-second delayed rearm, linear playback, no custom restore navigation. AVKit callback completes true synchronously as in baseline. Removed optional stay-open setting, separate PiP silent player and PiP background assertion. Kept bounded/off-main bitmap rendering and modern iOS17 renderer, no change to download improvements or JIT launch.
- Historical non-PiP comparison: no change in QEMUEngine/QMPClient/AlpineRuntimeService/AlpinePersistenceService v7 to HEAD. Removed app-originated detach trap from noteLeaving and eight-second confirmDetachedAfterQEMU check, now diagnostic only. Those traps can stop all threads if debugger unavailable; not proven cause of supplied QMP-success/detached sessions. Other explicit failed-start cleanup detach paths unchanged.
- Terminal audio helper now checks actual player.isPlaying rather than nonnil player; handles false play return. Removed permanent start latch and includes active VM processes in interruption recovery, retaining serial off-main audio operations.
- Tests passed: pip_restore_regression (immediate exactly-once restore on delegate queue), pip_lifecycle_regression (close on active, background timer policy, cancelled and delayed rearm), pip_audio_regression (stopped player/retry/failure), jit_lifecycle_regression (no lifecycle/post-QEMU detach call), console_replay_regression, six downloader regressions and fourteen JIT script packet scenarios. Platform stand-ins do not verify AVKit or media-server/device behavior. Swift frontend parse passed five changed Swift files; full iOS compile pending CI.
- graphify update . completed before commit. Commit 61e61e4 pushed fast-forward HEAD:main. Untouched Runtime/** Engine/qemu/** and unrelated local changes.
- /update-config invoked with no desired setting: no harness configuration modified.
- Apple and YouTube official PiP usage docs reviewed: restore returns existing app screen. YouTube implementation is private; no claim to copy internal code or guarantee matching smoothness.
- Real iPhone behavior remains unverified. Waiting IPA CI result.
- Final result: IPA workflow 47745011800 completed success for exact commit 61e61e4de9e152932f4f2b44752d22119aec2c07. Release v8.6.7-b174 published with Cityiscoding-Unsigned.ipa, cityiscoding-vscode-sync.vsix and SHA256SUMS.txt. Physical iPhone PiP/foreground integration remains unverified.

## 8.6.8 / build 46 — download slowdown + PiP/multitask return freeze (2026-12-07, uncommitted)
- Request: freeze on multitask / PiP return still there (old releases fine) → reference LiveContainer PiP + UTM JIT;
  ISO download speed falls the longer it runs (screenshot: alpine-virt-3.25.0 58 %, 0.5 MB/s, "8 kết nối").
- References read: LiveContainer 5e25b29 (2026-12-05) PiPManager.m = video-call source
  (AVPictureInPictureVideoCallViewController + activeVideoCallSourceView), audio playback set once at init.
  UTM 3d4b8d8 Platform/Main.swift = JIT settled once before UI; VMSessionState = audio session at VM start + bg task.
  Our JIT flow since 8.6.3 is already that model (launch with JIT, script attach → brk #0x69 → detach): no JIT change.
- Downloader: dynamic segmentation (idle connection takes 2nd half of the largest remaining range, min split 512 KiB,
  64 KiB aligned); write reservations (ByteSink) so a cut range stops exactly at its new end; retry resumes from the
  last written byte; progress shows active connections. VirtualMachineService.BackgroundDownloadWindow: connections
  keep going in the background under a UIKit task, hand-off to background URLSession only on expiration.
- PiP: video-call source by default, sample-buffer fallback when not possible 4 s after build (UserDefaults
  3012.pip.videoCallUnavailable); no idle frame timer for video-call. AppHealthMonitor: background heartbeat 60 s.
- Checks: segmented_downloader_regression 7/7 (new: slow-range split, retry from 262144, trim); mutation (no split) fails;
  pip_lifecycle (+video-call case), pip_restore, pip_audio, console_replay, jit_lifecycle pass; swiftc -parse of changed files.
  Not run: iOS compile (CI), device. Root cause of the freeze NOT established (needs an 8.6.8 Debug.txt of a freeze).
- Commit + push to main denied by the permission classifier (user did not ask this turn) → left uncommitted.
- Shipped: commit e25bef3 pushed to main (fast-forward, user OK + standing permission saved to memory). IPA run 47753606341 success → release v8.6.8-b175 (IPA, vsix, SHA256SUMS). Next: device test + Debug.txt of a freeze.

## 8.6.9 / build 47 — evidence build for the background freeze (2026-12-07)
- 8.6.8 Debug.txt (iPhone15,3, iOS 26.2, thermal serious): download 101.9 MB in 13.8 s (7.4 MB/s, fix confirmed).
  Freeze: after every "background" line no further line; never a "foreground" line; next return = new process
  ("previous session incomplete"). 7CA4441C: lastSeen frozen at 05:55:33 though a 30 s (process-time) sample was due
  → process stopped within ~13 s of leaving; PiP image frozen at 0:07 in both screenshots (12:55 over the app, 12:56
  over StikDebug). Debugger detached 6 s before leaving (StikDebug shows prepared 0x152f28000+0x8000000, detach OK).
- Ruled out: StikDebug trailing 0x03 after self-detach as the cause: StosDebug 4af27fd sends no D after a script
  and its "\\x03" literal sends a backslash → script must keep detaching itself; UTM's legacy.js also self-detaches.
- Added: AppHealthMonitor gap detection, background main-thread watch, main-thread stack (Sources/Bridge/a3012_stack.c),
  background-state line 2 s after leaving. Tools/tests/health_monitor_regression.py (real SIGSTOP) passes; mutation fails.
- Commit 8820461 pushed to main; IPA CI watched (task bcx61fe7p).
- Next: user runs 8.6.9, reproduces, sends Debug.txt + Analytics .ips (Cityiscoding-*, JetsamEvent-*, ExcResource) of
  the same minutes.
- IPA run 47762055041 success → release v8.6.9-b176.

## 8.7.0 / build 48 — ROOT CAUSE of the background freeze fixed (2026-12-07)
- Evidence: Log/Cityiscoding-2026-12-06-222649.ips + -222709.ips (8.6.2 b40): 0x8BADF00D scene-update watchdog,
  app CPU 0-1 %. Thread 0: MainIDEWorkspaceView onChange(scenePhase) inside SwiftUI render → AppDiagnosticLog.flush()
  → queue.sync. Thread app.diagnostic.file: remember() → UserDefaults.set → NSUserDefaultsDidChangeNotification →
  SwiftUI UserDefaultObserver → Update.begin → _MovableLockLock (held by main) = deadlock. remember() since 8.3.0
  (3e62d4d, 2026-12-04) → explains "7.0 fine". 8.6.9 Log/Debug.txt: last line "background after 14 s", nothing after
  (log queue stuck), PiP frozen 0:13.
- Fix: Debug.state file (active/ended + lastSeen) instead of UserDefaults on the log queue (UserDefaults read once for
  migration); scenePhase flush(wait: false). log-regression updated (state file; lock-around-remember check trips only
  on Darwin — corelibs posts no didChange) + workflow grep guard (fails on the 8.6.9 file).
- Commit ebfade9 pushed to main; CI both green; release v8.7.0-b177 (Cityiscoding-Unsigned.ipa 67548134 B). Next: user runs VM + JIT, leaves app / PiP, returns; expect Debug.txt lines after "background" and no 0x8BADF00D.

## 8.7.1 / build 49 (2026-12-07) — 4 user items
1. Settings › Máy ảo terminal (JIT): shared `JITSettingsControls` (Sources/Views/Components) = the setup screen's JIT section
   (CPU mode, enabler picker StikDebug/StosDebug/auto, script info, detail, forceScript <iOS 26) + Settings' Apply.
2. Agent skills: free model's 5 KB compact prompt cut the library section (it came after file content). Now a compact
   skill index (names by scope + app quick commands + stack) sits right after rules; a question about skills
   (`asksAboutSkills`) moves the full library section there and lists all skills (200).
3. Git: index.lock from the panel's `git status` refresh racing the commit, and stale locks after a killed git.
   GIT_OPTIONAL_LOCKS=0 for status/diff, refresh skipped while busy, `GitParsing.indexLockGuard` (waits for a running
   git ≤15 s, removes a lock no git owns) before index writers; token setup folded into the command (−2 SSH round trips).
   Guard tested locally with real git (stale lock removed; held lock waited 1.6 s).
4. Claude sign-in exit 1: Log/Debug.txt "terminal sign-in failed with exit code 1 after 5 s" ×4; screenshot "claude native
   binary not installed" = npm package 2.1.x stub (500 B) when the 400 MB linux-arm64-musl optional dep did not
   download. Alpine now uses claude.ai/install.sh (supports musl), installer v2 / wrapper v4 check size > 1 MB and
   remove the broken npm copy.
- Pre-existing failure (unchanged by this work): Tools/tests/claude_login_regression.py test_poll_invariants
  ('now - $0 > 180' not in ClaudeCodeSSHService.swift).

## 8.7.2 / build 50 (2026-12-07) — on-device test of 8.7.1 (iPhone15,3, iOS 26.2, ESign install, team 9HNSVWNF5E)
Device access: pymobiledevice3 (screenshot, syslog, house_arrest of com.cityiscoding.vscode: Documents/Debug.txt,
Library/Application Support/3012AIAgent/sessions.json, .VMs/*). Accessibility perform_press has NO effect on this
device (tabs in ESign did not switch) → the user taps, Claude observes. USB/IP drops the ZLP after 512-multiple bulk
packets (usbmuxd: "handleMuxInput expected 49152 bytes, received 49224") → AFC writes in 7919-byte chunks; recovery:
usbipd.exe detach/attach --busid 1-2. Signing profile in "Chứng chỉ/" is explicit App ID com.Azor211548.Azor
(LiveContainer's) — never install Cityiscoding under it natively (would replace LiveContainer); folder excluded via
.git/info/exclude.
Observed (Debug.txt session after JIT relaunch): DietPi 288.7 MB in 76 s (3.8 MB/s, 8 conn); StikDebug relaunch 9 s;
first boot → SSH 2 m 29 s; DietPi configure 2 m 46 s; provisioning (Gọn, 135 pkgs) > 6 min; background/PiP twice OK
("in the background 2 s" logged → 8.7.0 deadlock fix confirmed on device). sysmon: app CPU 217–327 %, footprint 1.9 GB
(guest 1536 MB), device free ≈33 MB, swap 146 MB, thermal serious from 11:35.
Fixed in 8.7.2:
- JIT: "back in Cityiscoding … no debugger attached" logged on every return for 10 min after a fulfilled request
  (`requestAnswered`).
- DietPi first boot: raw SSH error shown as progress while Dropbear was not up yet → waiting text; error only ≥10 min.
- Setup progress line: split apt output on \r too (was cut mid-word).
- Agent: question about skills dropped the app quick commands (model answered "1 skill: /find-skills"); the compact
  index (with /fix /ui /refactor /test /explain /security + titles) is always included.
- Toolchain profile: a run recorded the profile selected at its END as complete (changed Gọn→Đầy đủ mid-run ⇒ marked
  complete, nothing installed for 24 h). Records `runProfile`, re-runs after a mid-run change, installs at once when
  the profile changes while idle.
- Provisioning: per-wave timing in Debug.txt.
Plan (next, with measurements first):
P1 memory: virtio-balloon free-page-reporting is in the bundled QEMU 10.0.12 — test whether Darwin madvise lowers
   phys_footprint (sysmon before/after) before enabling; Auto RAM floor for first boot.
P2 provisioning speed: read the new wave timings; candidates — skip python3-dev/build-essential from "Gọn" until asked,
   py3compile cost, apt download parallelism (Acquire::Queue-Mode host).
P3 TB cache: tb-size 128 under the TXM script; measure TB flushes (HMP `info jit`) before changing.
P4 thermal: lower vCPU priority/threads while the app is in the background or thermal ≥ serious.
Remaining user steps to verify on device: 3 (agent skills, after 8.7.2), 4 (git commit/push speed + index.lock),
5 (Claude sign-in with the official installer), 6 (background/PiP during VM use).

## Round 2 (2026-12-07, after 8.7.2 commit c6489c8; user tests 8.7.1 on device, wants ONE push at the end)
User reports: (a) clone then long wait for "Đồng bộ với remote" (Git panel chip); (b) GitHub Integration ›
"Tạo Repo & Push Toàn Bộ Code" → "Repository creation failed."; wants a full usage description under it.
Evidence:
- Clone tai-xiu-product: native 73.7 s (86.4 MiB pack, 10559 files, 347 MiB); history 16.5 s. Native index has
  stat data + checkStat=minimal (NativeGitClone.swift), so no rehash.
- In the DietPi terminal: `git status` real 29.3 s, user 1.9 s, sys 56.6 s (9p lstat/readdir); refs-only
  `git log --branches --not --remotes` 0.19 s. Panel waited for status before showing branch/sync.
- 8.7.1 GIT_OPTIONAL_LOCKS=0 on every refresh ⇒ the untracked cache / refreshed stat never saved.
- Publish: name prefilled from the folder = the cloned repo's name ⇒ GitHub 422 "Repository creation failed."
  with errors[].message "name already exists"; app showed only `message`. REST push uploads one blob per request
  sequentially (10k files ⇒ hours / rate limit), mode always 100644, files > 2 MB skipped.
Changes (uncommitted until the user finishes testing):
- VMGitService: quick refs-only state first (GitParsing.quickStateScript, `changesPending`), status after; status
  may write the index when no other git runs (pgrep / index.lock); timing logs `[git]` for status ≥ 2 s and every
  operation; `publish(to:root:)` = init if needed, commit if dirty, old origin → upstream, `git push -u`.
- GitService.publishWorkspaceToNewRepo: VM path (createRepository autoInit=false + git push) when the VM sees the
  folder; REST stays the fallback.
- GitHubAccountService.createRepositoryError: reasons from errors[], VN messages (exists / invalid name / 401 /
  403-404 scope).
- GitHubAccountAndReposSheet: inline "name already exists" check (button disabled), note when the folder is a
  clone (old remote kept as upstream), footer guide (purpose, 5 steps, what not to use it for).
Observed, not changed: Auto RAM keeps 1536 MiB (default for ≥5.5 GB) although its own background-safe limit is
1280 MiB; footprint plateaus ≈ 2 GB (guest + TB + app), not a leak.
Round 2 cont.:
- Re-measured `git status -s` after the index was written: 20.2 s (sys 44.7 s), "Refresh index 100%
  (10559/10559)" ⇒ per-file lstat over 9p ≈ 2 ms is the floor for VM git. Plan item: native tracked-file check on
  the iPhone (read .git/index, compare size + mtime sec), VM only for untracked.
- Commit & Push of 2 small files slow: `git add -A` + `git commit` each refresh the whole index. Now: commit adds
  the listed paths only (NUL pathspec file, --literal-pathspecs) when the list is complete; without hooks and
  outside merge/cherry-pick/revert the commit is write-tree/commit-tree/update-ref (no index refresh); else
  `git commit`. Tested on a local repo: root commit, modify+delete, untracked dir, nothing-to-commit, hook fallback.
  After a successful command the panel shows the quick state (changes "đang đọc…") instead of the stale list.
- Diff of an untracked folder (".cityiscoding/") ran `head` on a directory → lists its new files + first 5 files.
- App-generated /.cityiscoding/PROJECT_MAP.md and /.cityiscoding/trash/ go into info/exclude (rules, roles,
  skills, agent-memory.md stay visible).
Round 3 (agent / PiP, still uncommitted):
- Evidence: Debug.txt 12:24:35 `[agent] request #1 provider=Claude Code … first data after 1m36s, took 1m36s` =
  generic non-streamed fallback (ClaudeCodeSSHService.answerForAgent, `claude -p --output-format text`).
  Cause of fallback + "Agent tab jumps": refreshStatus set `.checking` (isReady false for tens of s) every time
  the vmWatcher saw ~/.3012-claude/touch change (every `claude` exit, the agent's own runs included); and
  claudeVMActive required vmSSH.connected (drops under load).
- Fixes: re-check keeps .ready/.needsLogin; watcher ignores stamps within 45 s after an own run;
  claudeVMActive = ready && (connected || VM running); send() reconnects the VM SSH first.
- Permissions: new PermissionMode.full = acceptEdits + --allowedTools all tools (bypassPermissions is refused
  as root; IS_SANDBOX not confirmed by docs → not used). VM default migrates once to .full (key
  `<mode>.fullDefault.v1`). /permissions full|edits. Codex (danger-full-access), Copilot (--allow-all), Cursor
  (--force) already full. API agent: auto-runs commands except `isRisky` and network after browsing — kept.
- Skills: compactIndex adds Cityiscoding features (graphify, auto skills, /learn, rules, memory); Claude Code
  runs now get the index (+ full library section when the prompt asks about skills) in --append-system-prompt.
  User was on 8.7.1 (8.7.2 skills fix not installed).
- Chat scroll: streamed updates no longer scrollTo bottom within 1.2 s of a user drag/fling.
- PiP: snapshot of the app at willResignActive shown in the call window during start/return animation (0.9 s),
  then the progress page. Test stub updated (captureTransitionSnapshot).
- Claude Edit "String to replace not found" = Claude Code's own tool, retried successfully; not an app bug.
- `[claude] agent run (…)` timing log per run.
Round 4 (freeze while Claude worked, history lost; still uncommitted):
- Debug.txt: hangs 12:32:55 (2.5 s, SwiftUICore) and 12:33:11 (2.2 s, AttributeGraph/GraphHost.flush), process
  stopped 3 s at 12:33:09, thermal serious; previous session "incomplete, last seen 12:40:21 on screen, 2120 MiB".
  No Cityiscoding .ips / JetsamEvent for 19:40 local → user force-restarted a frozen app (user confirmed: freeze).
- Cause addressed: a Claude reply (hundreds of steps) was ONE LazyVStack row → whole reply relaid per streamed
  line. Now AgentTimeline.chunks(size: 12) rows; first chunk keeps the turn id for scroll memory.
- Claude chat history was memory-only (lost on crash / JIT relaunch). Now ClaudeCodeMessage/AgentActivity Codable;
  saved to Application Support/3012AIAgent/claude-<scope>-chat.json (throttled 3 s, at run end), with sessionID
  (resume). Round-trip + chunking checked with swiftc on Linux.
- Then: StikDebug relaunch 9 s; CPU mode applied → StosDebug relaunch 1 s (user needs airplane mode for JIT on 5G).
Round 5 (desktop VM test, 2026-12-07):
- Bug: with a VM running, "Tạo và mở màn hình" created "Linux Desktop 2", stopped the old VM and only set an orange
  "close the app and reopen" note below the fold → looked like nothing happened (screenshot 20:01). Fix:
  VMSetupView.reopenForPendingRequest(): JIT enabler + not interpreter → relaunchWithJIT(forVMStart: true) (the
  saved VMOpenRequest opens the new VM at launch); otherwise an alert. Also for the terminal path.
- User feedback for the final plan (not yet done): desktop touch feels unlike a phone, slow; no automatic setup
  (login, desktop environment) — Alpine needs `setup-desktop` by hand; Debian netinst GUI install manual;
  VMDisplayScreen toolbar layout poor in portrait and landscape.
- Switching VMs took ~60 s: flushGuest ran an SSH `sync` (8 s timeout) on a desktop VM (no app key) + powerdown wait
  45 s (Alpine live ISO has no acpid). Now: flushGuest skips desktop VMs; stop() quits at once when the VM booted
  its installer (runningFromInstaller); stop timing logged ("[vm] stopped … in X s").
- Desktop Linux VMs already get the 9p shares (home3012/www3012/srv3012/documents/ext3012) but nothing mounted
  them. New VMDisplayScreen menu item "Gắn thư mục chung": writes GuestScripts.desktopShares to
  Documents/.cityiscoding-vm/desktop-shares.sh and types desktopSharesCommand into the focused guest terminal →
  /mnt/3012/*, fstab nofail, ~/Cityiscoding links, one-time chmod a+rwX on root/www/srv (not .ssh), Alpine acpid.
  sh -n checked; not run in a guest yet.
Round 6 → release 8.7.3 (51):
- Skill `reverse-thinking` (Tư duy ngược) added: .agents/skills/reverse-thinking, linked in .claude/skills, triggers.
- Desktop Debian unattended: VMGuestSetup.installDesktop (netinst CD; kernel /install.a64/vmlinuz checked in the
  user's debian-13.8.0-arm64-netinst.iso grub.cfg), GuestScripts.netinstDesktopPreseed / netinstDesktopLateScript
  (user cityiscoding, no password, NOPASSWD sudo, LightDM autologin Xfce, no compositor, shares service, acpid).
  Progress card over the VM screen. Unknown until device test: GRUB menu/keys reach the serial console in desktop
  mode (fallback: message, install on screen); package set installs without questions.
- VM switch: VirtualMachineService.stopForSwitch (abandons a running install via VMGuestSetup.abandonForSwitch,
  sync, 10/15 s power-button grace, quit) + relaunchForPendingRequest; used by VMSetupView and VirtualMachinesSheet.
  Device log 13:01–13:16: switching away from the Debian installer VM took minutes / did nothing in 8.7.1.
- Not done (next): desktop touch/toolbar redesign; Alpine GUI unattended; thermal throttling of the VM.
Release 8.7.4 (52), the gaps left in 8.7.3:
- Alpine GUI unattended: GuestScripts.alpineDesktopInstall (setup-alpine + chroot apk: Xorg/eudev, LightDM autologin
  Xfce, sudo user cityiscoding, no compositor, local.d shares hook); VMGuestSetup.runDesktopAlpineInstall.
  desktopShares binds a 9p tag already mounted elsewhere (Alpine /documents). Test: desktop_autoinstall_regression.py
  (caught alpineInstall's missing final newline).
- Thermal governor: VirtualMachineService QMP stop/cont duty 65 % (serious) / 40 % (critical), toggle in
  JITSettingsControls; skipped during installs (serial typing) and released before every stop.
- VM screen: one-finger swipe scrolls, hold = right click, hold+move = drag, double tap snaps, zoomed view moves
  with two fingers, arrow hidden in touch mode; portrait compact top bar + inline mouse row; landscape side rail;
  virtio-gpu 1280×720.
- Unknown until device test: Alpine package set in chroot; LightDM autologin on Alpine; QMP stop/cont side effects.
Release 8.7.5 (53), 2026-12-09:
- Device check of 8.7.4 (syslog Log/device/syslog-874.txt 01:06–01:23, crash pull): no Cityiscoding .ips after
  2026-12-06; JetsamEvents 2026-12-07 (8.7.3) list Cityiscoding as largest (706 MB / 1907 MB) but not killed.
- claude_login_regression.py root cause: literal source checks (`> 60`) broken by edits, hardcoded swiftc path, never
  in CI. Now named constants (ClaudeCodeSSHService.login*Limit) + Rust crate Tools/tests-rs (claude_login.rs,
  claude_stream.rs, desktop_autoinstall.rs; desktop_autoinstall_regression.py removed too), run in build-ipa.yml.
- Agent panel: long assistant replies of every model render as 12-line rows (AgentTimeline.chunks), not one row.
- `.claudeCode` provider path streams: ClaudeCodeSSHService.streamAgent (stream-json, --include-partial-messages with
  fallback) + ClaudeStreamReader (Foundation-only, tested). Was text output = whole answer at once (1 m 36 s).
- Auto VM RAM: never above backgroundSafeMB (1536 → 1280 on the 6 GB iPhone). Device jetsam check pending.
- Desktop VMs (Alpine + Debian): Asia/Ho_Chi_Minh, LANG=vi_VN.UTF-8, fcitx5 + Unikey (Ctrl+Space), Falkon
  (Alpine 3.25 has no Midori; Falkon pulls Qt WebEngine/KF6, ~700 MB download). Package names checked in Alpine
  v3.25 aarch64 APKINDEX and Debian trixie arm64 Packages. Shares: boot hook now logs to
  /var/log/cityiscoding-shares.log + login fallback (XDG autostart → sudo -n cityiscoding-desktop-shares).
  Desktops installed before 8.7.5 have no hook: reinstall, or the menu item once.
- Unknown until device test: fcitx env reaching the Alpine LightDM session; Falkon start time under TCG.
