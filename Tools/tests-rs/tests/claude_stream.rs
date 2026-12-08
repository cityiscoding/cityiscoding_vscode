//! The `.claudeCode` agent path streams `claude -p --output-format stream-json`: ClaudeStreamReader turns its lines
//! into text as it arrives. Compiled with swiftc and fed recorded-style lines (no CLI, no network).

use cityiscoding_regression::*;
use std::fs;
use std::process::Command;

#[test]
fn stream_reader_events() {
    let reader = source("Sources/Services/ClaudeStreamReader.swift");
    let cases = r##"
func check(_ ok: Bool, _ what: String) { if !ok { print("FAILED: " + what); exit(1) } }
func texts(_ lines: [String]) -> (String, ClaudeStreamReader) {
    var reader = ClaudeStreamReader()
    var out = ""
    for line in lines {
        for event in reader.read(line) ?? [] { if case .text(let t) = event { out += t } }
    }
    return (out, reader)
}
let initLine = #"{"type":"system","subtype":"init","model":"claude-sonnet-5-5","session_id":"s"}"#
var r = ClaudeStreamReader()
check(r.read(initLine) == [.model("claude-sonnet-5-5")], "init gives the model")
check(r.read("Error: not logged in") == nil, "plain text is not an event")

// Partial messages: deltas stream, the whole copy is not shown again, the result neither.
let partial = [
    initLine,
    #"{"type":"stream_event","event":{"type":"message_start","message":{}}}"#,
    #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#,
    #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Xin "}}}"#,
    #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"chào"}}}"#,
    #"{"type":"assistant","message":{"content":[{"type":"text","text":"Xin chào"}]}}"#,
    #"{"type":"stream_event","event":{"type":"message_start","message":{}}}"#,
    #"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}}"#,
    #"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Xong."}}}"#,
    #"{"type":"assistant","message":{"content":[{"type":"text","text":"Xong."}]}}"#,
    #"{"type":"result","subtype":"success","is_error":false,"result":"Xin chào\n\nXong."}"#,
]
let (streamed, sr) = texts(partial)
check(streamed == "Xin chào\n\nXong.", "partial stream: got \(streamed.debugDescription)")
check(sr.finishedWithError == false && sr.sawText, "partial stream finished")

// Older CLI (no partial messages): whole messages, still shown as each arrives.
let whole = [
    #"{"type":"assistant","message":{"content":[{"type":"text","text":"Một"},{"type":"tool_use","id":"t","name":"Read","input":{}}]}}"#,
    #"{"type":"assistant","message":{"content":[{"type":"text","text":"Hai"}]}}"#,
    #"{"type":"result","subtype":"success","is_error":false,"result":"Hai"}"#,
]
let (wholeText, _) = texts(whole)
check(wholeText == "Một\n\nHai", "whole messages: got \(wholeText.debugDescription)")

// Only a result: its text is the answer.
let (onlyResult, _) = texts([#"{"type":"result","subtype":"success","is_error":false,"result":"Kết quả"}"#])
check(onlyResult == "Kết quả", "result only")

// An error result is an error, not an answer.
var e = ClaudeStreamReader()
check(e.read(#"{"type":"result","subtype":"error_during_execution","is_error":true,"result":"Invalid API key"}"#)
      == [.error("Invalid API key")], "error result")
check(e.finishedWithError == true && !e.sawText, "error result state")
print("stream reader cases passed")
"##;
    let tmp = TempDir::new("stream");
    let main = tmp.path().join("main.swift");
    let reader_file = tmp.path().join("ClaudeStreamReader.swift");
    let binary = tmp.path().join("stream");
    fs::write(&reader_file, reader).unwrap();
    fs::write(&main, format!("import Foundation\n{cases}")).unwrap();
    run_ok(
        Command::new(swiftc()).arg(&reader_file).arg(&main).arg("-o").arg(&binary),
        "swiftc (set SWIFTC to another compiler)",
    );
    let out = run_ok(&mut Command::new(&binary), "stream reader cases");
    assert!(out.contains("stream reader cases passed"), "{out}");
}
