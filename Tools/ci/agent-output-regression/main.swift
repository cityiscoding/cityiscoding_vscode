// Regression: what the agent CLIs print is read as the answer, tools and status, never shown as an error.
//   swiftc -swift-version 5 Sources/Services/CopilotOutput.swift Sources/Services/CodexOutput.swift \
//          Tools/ci/agent-output-regression/main.swift -o agent-output-test && ./agent-output-test
import Foundation

var failures = 0
func check(_ ok: Bool, _ label: String) {
    if ok { print("ok   \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

// Copilot: the closing `result` line (seen on Copilot CLI 1.0.x) is an event, not text, and carries the exit code.
var copilot = CopilotOutput.EventReader()
let delta = copilot.read(#"{"type":"assistant.message_delta","data":{"messageId":"m1","deltaContent":"Chào bạn!"}}"#)
check(delta == [.text("Chào bạn!")], "copilot delta is text")
let result = copilot.read(#"{"type":"result","timestamp":"2026-12-03T10:32:12.083Z","sessionId":"cb18","exitCode":0,"usage":{"premiumRequests":1}}"#)
check(result == [.finished(exitCode: 0)], "copilot result line is the finish event")
check(copilot.reportedExitCode == 0, "copilot result exit code kept")
check(copilot.read("plain text") == nil, "copilot plain line stays text")

// Codex: `codex exec --json` (sample from developers.openai.com/codex/noninteractive).
var codex = CodexOutput.EventReader()
check(codex.read(#"{"type":"thread.started","thread_id":"0199a213"}"#) == [], "codex thread.started skipped")
check(codex.read(#"{"type":"turn.started"}"#) == [], "codex turn.started skipped")
check(codex.read(#"{"type":"item.started","item":{"id":"item_1","type":"command_execution","command":"bash -lc ls","status":"in_progress"}}"#)
      == [.toolStart(id: "item_1", name: "shell", detail: "bash -lc ls", writes: false)], "codex command start")
check(codex.read(#"{"type":"item.completed","item":{"id":"item_1","type":"command_execution","command":"bash -lc ls","aggregated_output":"docs\n","exit_code":0,"status":"completed"}}"#)
      == [.toolEnd(id: "item_1", failed: false, output: "docs\n")], "codex command end once")
check(codex.read(#"{"type":"item.completed","item":{"id":"item_2","type":"file_change","changes":[{"path":"a.swift","kind":"update"}],"status":"completed"}}"#)
      == [.toolStart(id: "item_2", name: "edit", detail: "update a.swift", writes: true), .toolEnd(id: "item_2", failed: false, output: "update a.swift")],
      "codex file change")
check(codex.read(#"{"type":"item.completed","item":{"id":"item_3","type":"agent_message","text":"Repo contains docs."}}"#)
      == [.text("Repo contains docs.")], "codex agent message")
check(codex.read(#"{"type":"item.completed","item":{"id":"item_4","type":"agent_message","text":"Done."}}"#)
      == [.text("\n\nDone.")], "codex second message separated")
check(codex.read(#"{"type":"turn.completed","usage":{"input_tokens":24763,"output_tokens":122}}"#) == [.finished], "codex turn completed")
check(codex.completed && codex.sawText, "codex state")
var failing = CodexOutput.EventReader()
check(failing.read(#"{"type":"turn.failed","error":{"message":"stream disconnected"}}"#) == [.error("stream disconnected")], "codex turn failed")
check(failing.read("Reading prompt from stdin...") == nil, "codex plain line stays text")

// Codex sign-in and status.
let device = """
Follow these steps to sign in with ChatGPT using device code authorization:
1. Open this link in your browser and sign in to your account
   https://auth.openai.com/codex/device
2. Enter this one-time code (expires in 15 minutes)
   7QWE-RT9YU
"""
check(CodexOutput.loginURL(in: device)?.absoluteString == "https://auth.openai.com/codex/device", "codex device URL")
check(CodexOutput.deviceCode(in: device) == "7QWE-RT9YU", "codex device code")
check(CodexOutput.deviceCode(in: "Starting at 2026-12-03, DEVICE-CODE flow") == nil, "no code in dates / words")
let browser = "Starting local login server on http://localhost:1455.\nIf your browser did not open, navigate to this URL to authenticate:\n\nhttps://auth.openai.com/oauth/authorize?response_type=code&redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback&state=x"
check(CodexOutput.loginURL(in: browser)?.host == "auth.openai.com", "codex browser URL")
check(CodexOutput.signedIn("Logged in using ChatGPT") == true, "codex status yes")
check(CodexOutput.signedIn("Not logged in") == false, "codex status no")
check(CodexOutput.signedIn("") == nil, "codex status unknown")
check(CodexOutput.signInMethod("Logged in using ChatGPT\n") == "ChatGPT", "codex sign-in method")
check(CodexOutput.version(in: "codex-cli 0.173.0") == "0.173.0", "codex version")
// codex-rs/cli/src/login.rs (rust-v0.173.0): an API key login reports "API key configured - sk-…".
check(CodexOutput.signedIn("API key configured - sk-proj-***ABCD") == true, "codex status api key")
check(CodexOutput.signInMethod("API key configured - sk-proj-***ABCD") == "API key", "codex api key method")
// Device codes refused → Cityiscoding's job switches to the browser flow; only what follows the marker counts.
let fellBack = "Error logging in with device code: device code login is not enabled for this Codex server.\n"
    + CodexOutput.browserMarker + "\n" + browser.replacingOccurrences(of: "localhost%3A1455", with: "127.0.0.1%3A1455")
check(CodexOutput.browserStep(of: device) == nil, "device flow has no browser step")
check(CodexOutput.browserStep(of: fellBack).flatMap { CodexOutput.loginURL(in: $0) }?.host == "auth.openai.com", "browser step URL")
check(CodexOutput.browserStep(of: fellBack).flatMap { CodexOutput.deviceCode(in: $0) } == nil, "browser step has no device code")
// The 0.173 device prompt (colour codes already stripped by the app).
let prompt173 = "\nWelcome to Codex [v0.173.0]\nOpenAI's command-line coding agent\n\n1. Open this link in your browser and sign in to your account\n   https://auth.openai.com/codex/device\n\n2. Enter this one-time code (expires in 15 minutes)\n   ABCD-EFGH\n\nContinue only if you started this login in Codex. If a website or another person gave you this code, cancel.\n"
check(CodexOutput.deviceCode(in: prompt173) == "ABCD-EFGH", "codex 0.173 device code")
check(CodexOutput.loginURL(in: prompt173)?.absoluteString == "https://auth.openai.com/codex/device", "codex 0.173 device URL")

// Release assets: only digests that are real SHA-256 values.
let api = """
{"tag_name":"rust-v0.173.0","assets":[
 {"name":"codex-aarch64-unknown-linux-musl.tar.gz","browser_download_url":"https://github.com/openai/codex/releases/download/rust-v0.173.0/codex-aarch64-unknown-linux-musl.tar.gz","digest":"sha256:a85c2cbc13783d191e1828c2474e86099a6d9350dddff42aa5fd88b6d07c39cc"},
 {"name":"codex-x86_64-unknown-linux-musl.tar.gz","browser_download_url":"https://github.com/openai/codex/releases/download/rust-v0.173.0/codex-x86_64-unknown-linux-musl.tar.gz"}
]}
"""
let release = CodexOutput.release(fromAPI: Data(api.utf8))
check(release?.version == "0.173.0", "codex release version")
check(release?.assets["aarch64"]?.sha256 == "a85c2cbc13783d191e1828c2474e86099a6d9350dddff42aa5fd88b6d07c39cc", "codex arm64 digest")
check(release?.assets["x86_64"] == nil, "asset without digest is skipped")

if failures > 0 { print("\(failures) failure(s)"); exit(1) }
print("agent output regression: all passed")
