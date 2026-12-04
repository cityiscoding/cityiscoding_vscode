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
