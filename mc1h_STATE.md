# mc1h_STATE — Cursor extension: account switch + model list + patch-mode

## Request (verbatim intent)
1. After a successful key activation, the extension demands "Reload APP" to apply changes → make it apply smoothly.
2. Extension demands switching the Cursor account the user had already signed in to, together with the Cursor model list.
3. New chat with a model the extension offers still reports "model not available" — the extension's **patch mode** is not applied.
4. After source updates: push to `main` with `-f`, and let GitHub Actions rebuild the IPA.

## Build identity
- Repo: `/home/city/3012` (Cityiscoding iOS app), Theos/XcodeGen project (`project.yml`), Swift 5.10, iOS app.
- Base commit at start: `e39dd01` "Make Cursor patch-mode usable and stop 300-model picker lag".
- Branch: `main`, in sync with `origin/main` at start.
- CI: `.github/workflows/build-ipa.yml` — triggers on push to `main` (paths-ignore `**.md`), runs on `macos-15`.

## Root causes found (measured from the source)
1. **`storage.json` in the guest was never valid JSON.** The guest script wrote it with
   `printf '{\n  "telemetry.machineId": ...'` — dash's `printf` does **not** expand `\n` in the format string, so the
   file contained literal `\n` sequences and no JSON parser could read it. Every write to it (patch flags included)
   silently failed. → Now written by a Python helper (`/tmp/3012-cursor-storage.py`).
2. **The patch-mode flag was only seeded in `settings.json` + `globalState`.** A Cursor plugin reads it from its own
   storage (`globalStorage/storage.json`, `state.vscdb` → `ItemTable` / `cursorDiskKV`). → Now seeded in all three.
3. **An empty model list was treated as "no models".** A provider that fills its list after the patch or after the
   account switch returned `[]` once and was never retried → the picker said the model does not exist.
   → Now retried with backoff (400 ms … 12 s) and refreshed again 1.5 s after an auth change.
4. **`supportsMultipleAccounts` was read from the wrong place.** The host read `rec.options.supportsMultipleAccounts`
   (the 4th argument of `registerAuthenticationProvider`), but VS Code puts it on the **provider object**. With it
   `false`, `chooseAccount` returned the single existing account and never consulted the known account.
5. **The account switch always went through a native picker.** The app never told the host which account the user is
   signed in to, so the switch stalled behind a dialog. → The app now pushes `knownAccounts` (from the guest's Cursor
   user-data, or the Cursor CLI identity) and the host selects it directly.
6. **"Reload the app to apply the changes"** was not an auto-answered prompt → the user had to confirm a restart.
   → Now auto-answered: the host refreshes accounts/models and asks for a host restart (no app relaunch).

## Changes
- `Sources/Services/ExtensionHostScript.swift` (host v29 → v30)
  - `seedPatchModeStorage()` / `seedPatchModeGlobal()` — patch-mode flag into the plugin's own `globalStorage`.
  - `refreshLmModelsNow()` — retry an empty model list (backoff 400/900/1800/3500/7000/12000 ms).
  - `fireAuth()` — a second model refresh 1.5 s after the auth change.
  - `chooseAccount()` — reads `supportsMultipleAccounts` from the provider object; picks the known account.
  - `knownAccounts` map + `knownAccounts` inbox message + `'*'` wildcard provider.
  - `autoAnswerCursorPrompt()` — new `reload-app` category.
- `Sources/Services/ExtensionManagerService.swift`
  - `pushKnownAccounts(to:)`, `signedInCursorAccount()`, `cachedGuestCursorAccount`, `refreshGuestCursorAccount()`.
  - `refreshAllExtensionModels()` — pushes the known account, then a second `lmRefresh` after 2.5 s.
  - `switchExtensionAccount()` — reads the guest account first, then switches.
  - `handleHostLine` — `activated` pushes the known account.
- `Sources/Services/ExtensionEnvironmentUpdater.swift`
  - guest script: `storage.json` written by Python (valid JSON) + patch flags + `state.vscdb` rows.
  - `cursorSignedInAccount()` — reads the signed-in Cursor account from the guest's Cursor user-data.

## Checks (all run on this host)
- `Tools/check_host_behaviour.py` — 4/4 PASS: model retry, account switch uses the known account,
  reload-app prompt auto-answered, patch-mode storage seeded.
- `Tools/check_guest_patch_script.py` — PASS: guest script runs, `storage.json` valid JSON with the flags,
  `state.vscdb` rows present, `__WB_HOOK_OK__` / `__CURSOR_UD_OK__`.
- `Tools/check_patch_mode_seed.py` — PASS.
- `node --check` on the extracted host script — OK. `sh -n` on the extracted guest script — OK.
- **No Swift toolchain here** → the Swift build is not verified locally; GitHub Actions does it.

## Status
- [x] Investigate
- [x] Implement host v30
- [x] Implement Swift orchestration
- [x] Isolated checks
- [ ] Commit + push to `main` with `-f`
- [ ] GitHub Actions IPA build (triggered by the push)
