---
name: reverse-thinking
description: Tư duy ngược (inversion / pre-mortem) for Cityiscoding changes. Before calling work done, assume it already failed on the user's iPhone, list how, check each assumption against the real code and logs, then fix what holds. Use for every feature, bug fix, release or "kiểm tra còn sót", and before any commit or push.
metadata:
  author: cityiscoding
  version: "1.0.0"
---

# Reverse thinking (Tư duy ngược)

Start from the failure, not from the plan: "it is a week later and this broke on the iPhone. Why?"

## 1. Invert the goal
Write the request as its opposite: "make X fast" becomes "what makes X slow / hang / lose data?".
Name the user-visible symptom for each cause: frozen UI, silent button, lost history, wrong message, crash, overheating.

## 2. List the assumptions the change depends on
For each, write one line: the assumption, and what would make it false. Typical ones in this app:
- **State and lifecycle:** the VM is running, stopped, mid-start or another VM owns QEMU; the app was relaunched by
  StikDebug / StosDebug; it is in the background with PiP; a saved `VMOpenRequest` is pending.
- **Threads:** the main thread is not blocked (SwiftUI re-render cost, synchronous I/O, `await` on a slow guest); the
  `@MainActor` / `Task.detached` boundaries are correct; there is no reentrancy on a double tap.
- **Data:** files are missing, empty, huge (10k files, 400 messages, 700 MB ISO), or written half-way; a JSON is from
  an older build; a path is on 9p (each lstat ~2 ms).
- **Guest:** the installer prints what we wait for on the serial console; the package names exist in that release;
  the command runs as root; the guest has no SSH key (desktop VMs); the network is slow or down.
- **Device:** thermal state serious; low memory; iOS 26 TXM JIT; no JIT enabler; 5G without airplane mode.
- **User:** they tap twice, leave mid-way, rotate the screen, use Vietnamese or English, cannot see text below the fold.

## 3. Check each assumption against reality
Do not trust memory or names. For each assumption:
- read the actual code path (`graphify query` first, then the exact lines);
- read evidence: `Debug.txt`, `Debug.state`, crash logs, screenshots (pymobiledevice3, see CLAUDE.md);
- mark it **confirmed**, **false** (a bug) or **unknown** (needs a device test, say which).

## 4. Fix, then attack the fix
- Fix every false assumption with the smallest change; add a log line where the failure was silent.
- Re-run step 1 on the fix itself: what does the new code break (another caller, the other VM mode, the
  no-JIT path, the English strings, the regression tests in `Tools/tests`)?
- A button must never "do nothing": every early `return` shows the reason where the user is looking.

## 5. Report honestly
Separate: written, compiled / parsed, tests run, observed on the iPhone. List the remaining **unknown** assumptions
as the next device check, never as done.
