//! `wda`: drive the test iPhone through WebDriverAgent without Python or jq.
//!
//! WDA must be reachable at $WDA_URL (default http://127.0.0.1:8100), e.g. through
//! `pymobiledevice3 developer dvt xcuitest com.facebook.WebDriverAgentRunner.xctrunner`
//! plus `pymobiledevice3 usbmux forward 8100 8100`.
//! The session id is kept in $WDA_SESSION_FILE (default ~/.cache/wda_session).
//! Coordinates are WDA points (screenshot pixels / 3 on an iPhone 14 Pro Max).

use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::Duration;

fn base() -> (String, u16) {
    let url = std::env::var("WDA_URL").unwrap_or_else(|_| "http://127.0.0.1:8100".into());
    let hp = url.trim_start_matches("http://").trim_end_matches('/');
    let (h, p) = hp.split_once(':').unwrap_or((hp, "8100"));
    (h.to_string(), p.parse().unwrap_or(8100))
}

fn session_file() -> String {
    std::env::var("WDA_SESSION_FILE")
        .unwrap_or_else(|_| format!("{}/.cache/wda_session", std::env::var("HOME").unwrap_or_default()))
}

fn http(method: &str, path: &str, body: Option<&Value>, timeout_s: u64) -> Result<Value, String> {
    let (host, port) = base();
    let mut s = TcpStream::connect((host.as_str(), port)).map_err(|e| format!("connect {host}:{port}: {e}"))?;
    s.set_read_timeout(Some(Duration::from_secs(timeout_s))).ok();
    s.set_write_timeout(Some(Duration::from_secs(30))).ok();
    let payload = body.map(|b| b.to_string()).unwrap_or_default();
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: {host}:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
        payload.len()
    );
    s.write_all(req.as_bytes()).map_err(|e| format!("write: {e}"))?;
    // WDA keeps the socket open despite `Connection: close`: stop at Content-Length
    // (or at the terminating chunk) instead of waiting for EOF.
    let mut raw = Vec::new();
    let mut buf = [0u8; 65536];
    let mut header: Option<(usize, String)> = None;
    loop {
        if let Some((split, head)) = &header {
            let body = &raw[split + 4..];
            let lower = head.to_ascii_lowercase();
            if let Some(len) = lower.lines().find_map(|l| l.strip_prefix("content-length:")).and_then(|n| n.trim().parse::<usize>().ok()) {
                if body.len() >= len { raw.truncate(split + 4 + len); break; }
            } else if lower.contains("transfer-encoding: chunked") && body.ends_with(b"0\r\n\r\n") {
                break;
            }
        }
        let n = s.read(&mut buf).map_err(|e| format!("read {path}: {e} (WDA busy or hung?)"))?;
        if n == 0 { break; }
        raw.extend_from_slice(&buf[..n]);
        if header.is_none() {
            if let Some(split) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                header = Some((split, String::from_utf8_lossy(&raw[..split]).to_string()));
            }
        }
    }
    let (split, head) = header.ok_or("no HTTP header end")?;
    let mut bodyb = raw[split + 4..].to_vec();
    if head.to_ascii_lowercase().contains("transfer-encoding: chunked") {
        bodyb = dechunk(&bodyb);
    }
    let v: Value = serde_json::from_slice(&bodyb).map_err(|e| format!("json: {e}; head: {head}"))?;
    let status = head.split_whitespace().nth(1).unwrap_or("0");
    if !status.starts_with('2') {
        let msg = v["value"]["message"].as_str().unwrap_or("");
        return Err(format!("HTTP {status}: {msg}"));
    }
    Ok(v)
}

fn dechunk(b: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut i = 0;
    while let Some(nl) = b[i..].windows(2).position(|w| w == b"\r\n") {
        let size = usize::from_str_radix(String::from_utf8_lossy(&b[i..i + nl]).trim(), 16).unwrap_or(0);
        i += nl + 2;
        if size == 0 || i + size > b.len() {
            break;
        }
        out.extend_from_slice(&b[i..i + size]);
        i += size + 2;
    }
    out
}

fn sid() -> Result<String, String> {
    std::fs::read_to_string(session_file())
        .map(|s| s.trim().to_string())
        .map_err(|_| "no session: run `wda session <bundle-id>` first".into())
}

fn sp(path: &str) -> Result<String, String> {
    Ok(format!("/session/{}{path}", sid()?))
}

fn b64decode(s: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(s.len() * 3 / 4);
    let (mut acc, mut bits) = (0u32, 0u32);
    for c in s.bytes() {
        let v = match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            _ => continue,
        } as u32;
        acc = (acc << 6) | v;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((acc >> bits) as u8);
        }
    }
    out
}

/// Visible elements with a label/name/value: "Type|label|value|x,y,w,h" (centre is x+w/2).
fn walk(v: &Value, filter: &str, all: bool, out: &mut Vec<String>) {
    if let Some(o) = v.as_object() {
        let visible = matches!(o.get("isVisible"), Some(Value::String(s)) if s == "1") || o.get("isVisible") == Some(&Value::Bool(true));
        let label = o.get("label").and_then(|x| x.as_str()).filter(|s| !s.is_empty())
            .or_else(|| o.get("name").and_then(|x| x.as_str()).filter(|s| !s.is_empty()));
        let value = o.get("value").and_then(|x| x.as_str()).unwrap_or("");
        let ty = o.get("type").and_then(|x| x.as_str()).unwrap_or("").trim_start_matches("XCUIElementType");
        if visible && (all || label.is_some() || !value.is_empty()) {
            let r = &o["rect"];
            let line = format!(
                "{ty}|{}|{}|{},{},{},{}",
                label.unwrap_or(""),
                value.chars().take(80).collect::<String>().replace('\n', "⏎"),
                r["x"], r["y"], r["width"], r["height"]
            );
            if filter.is_empty() || line.to_lowercase().contains(&filter.to_lowercase()) {
                if !out.contains(&line) {
                    out.push(line);
                }
            }
        }
        if let Some(Value::Array(ch)) = o.get("children") {
            for c in ch {
                walk(c, filter, all, out);
            }
        }
    }
}

fn run(args: &[String]) -> Result<(), String> {
    let a = |i: usize| args.get(i).cloned().unwrap_or_default();
    let f = |i: usize| a(i).parse::<f64>().map_err(|_| format!("argument {i} must be a number"));
    match a(0).as_str() {
        "status" => {
            let v = http("GET", "/status", None, 30)?;
            println!("ready={} wda={}", v["value"]["ready"], v["value"]["build"]["version"]);
        }
        "session" => {
            // No bundle: a session that launches nothing. Asking for com.apple.springboard locks the iPhone on
            // iOS 26 (seen 2026-12-09), and asking for the app relaunches it (and kills a running VM).
            let caps = if a(1).is_empty() {
                json!({"capabilities":{"alwaysMatch":{"shouldWaitForQuiescence":false}}})
            } else {
                json!({"capabilities":{"alwaysMatch":{"bundleId":a(1),"shouldWaitForQuiescence":false}}})
            };
            let v = http("POST", "/session", Some(&caps), 90)?;
            let id = v["sessionId"].as_str().or(v["value"]["sessionId"].as_str()).ok_or("no sessionId")?;
            std::fs::write(session_file(), id).map_err(|e| e.to_string())?;
            println!("{id}");
        }
        "activate" => {
            http("POST", &sp("/wda/apps/activate")?, Some(&json!({"bundleId":a(1)})), 60)?;
        }
        "tap" => {
            http("POST", &sp("/wda/tap")?, Some(&json!({"x":f(1)?,"y":f(2)?})), 30)?;
        }
        "hold" => {
            http("POST", &sp("/wda/touchAndHold")?, Some(&json!({"x":f(1)?,"y":f(2)?,"duration":a(3).parse::<f64>().unwrap_or(1.0)})), 30)?;
        }
        "swipe" => {
            let d = a(5).parse::<f64>().unwrap_or(0.3);
            http("POST", &sp("/wda/dragfromtoforduration")?,
                Some(&json!({"fromX":f(1)?,"fromY":f(2)?,"toX":f(3)?,"toY":f(4)?,"duration":d})), 60)?;
        }
        "type" => {
            http("POST", &sp("/wda/keys")?, Some(&json!({"value":[a(1)]})), 60)?;
        }
        "press" => {
            http("POST", &sp("/wda/pressButton")?, Some(&json!({"name":a(1)})), 30)?;
        }
        "els" | "all" => {
            let v = http("GET", &sp("/source?format=json")?, None, 90)?;
            let mut out = Vec::new();
            walk(&v["value"], &a(1), a(0) == "all", &mut out);
            println!("{}", out.join("\n"));
        }
        "find" => {
            // find <label> : tap the first visible element whose label equals/contains it
            let v = http("GET", &sp("/source?format=json")?, None, 90)?;
            let mut out = Vec::new();
            walk(&v["value"], &a(1), false, &mut out);
            let exact: Vec<&String> = out.iter().filter(|l| l.split('|').nth(1) == Some(a(1).as_str())).collect();
            let pick = exact.first().copied().or(out.first()).ok_or(format!("no visible element with '{}'", a(1)))?;
            let r: Vec<f64> = pick.rsplit('|').next().unwrap().split(',').filter_map(|x| x.parse().ok()).collect();
            if r.len() != 4 { return Err(format!("bad rect in {pick}")); }
            let (x, y) = (r[0] + r[2] / 2.0, r[1] + r[3] / 2.0);
            if a(2) != "--dry" {
                http("POST", &sp("/wda/tap")?, Some(&json!({"x":x,"y":y})), 30)?;
            }
            println!("tapped {pick} at {x},{y}");
        }
        "shot" => {
            let v = http("GET", "/screenshot", None, 90)?;
            let data = b64decode(v["value"].as_str().ok_or("no screenshot data")?);
            std::fs::write(a(1), &data).map_err(|e| e.to_string())?;
            println!("{} bytes", data.len());
        }
        "size" => {
            let v = http("GET", &sp("/window/size")?, None, 30)?;
            println!("{}", v["value"]);
        }
        "alert" => {
            // alert            → print alert text and buttons
            // alert <button>   → tap that button
            if a(1).is_empty() {
                let t = http("GET", &sp("/alert/text")?, None, 30)?;
                let b = http("GET", &sp("/wda/alert/buttons")?, None, 30)?;
                println!("{}\nbuttons: {}", t["value"], b["value"]);
            } else {
                http("POST", &sp("/alert/accept")?, Some(&json!({"name":a(1)})), 30)?;
            }
        }
        _ => {
            return Err("usage: wda status | session <bundle> | activate <bundle> | tap x y | hold x y [s] | \
swipe x1 y1 x2 y2 [s] | type <text> | press home|volumeup|volumedown | els [filter] | all [filter] | \
find <label> [--dry] | shot <file.png> | size | alert [button]".into())
        }
    }
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Err(e) = run(&args) {
        eprintln!("wda: {e}");
        std::process::exit(1);
    }
}
