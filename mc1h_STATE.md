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

## Open
- Repo-level skills for Claude Code (find-skills, swiftui-pro, bash-defensive-patterns) need the user to run
  `npx skills add …` themselves (permission classifier denied it for the agent).
- The `origin` remote URL embeds a GitHub token: user should revoke it and use a credential helper.
- OpenWrt (no Node.js), Void (1.17 GB aarch64 ISO, no unattended install), MLL / Tiny Core / SliTaz (x86-only engine)
  not added — evidence above.
