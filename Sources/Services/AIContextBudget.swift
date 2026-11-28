import Foundation

/// Input limits are per endpoint, not per selected profile: failover can change the ceiling.
enum AIContextBudget {
    struct Request {
        let system: String
        let history: [AIChatTurn]
    }

    static func isPollinations(_ baseURL: String) -> Bool {
        guard let host = URL(string: baseURL.replacingOccurrences(of: "#", with: ""))?.host?.lowercased() else { return false }
        return host == "pollinations.ai" || host.hasSuffix(".pollinations.ai")
    }

    static func limit(baseURL: String, format: AIAPIFormat, reduced: Bool = false) -> Int {
        // Classic counts messages AND tools. Reserve 2K below its 16K ceiling;
        // this client sends no native tools. Count escaped JSON, not graphemes.
        let normal = isPollinations(baseURL) ? 14_000 : (format == .appleOnDevice ? 10_000 : 96_000)
        return reduced ? normal / 2 : normal
    }

    static func cost(system: String, history: [AIChatTurn]) -> Int {
        var messages: [[String: Any]] = [["role": "system", "content": system]]
        for turn in history {
            if turn.attachments.isEmpty {
                messages.append(["role": turn.role.rawValue, "content": turn.text])
            } else {
                var parts: [[String: Any]] = [["type": "text", "text": turn.text]]
                for image in turn.attachments {
                    parts.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(image.base64JPEG)"]])
                }
                messages.append(["role": turn.role.rawValue, "content": parts])
            }
        }
        return (try? JSONSerialization.data(withJSONObject: messages, options: [.sortedKeys]).count) ?? Int.max
    }

    /// A wire-byte bound also bounds Unicode character counts and JSON overhead.
    static func clipped(_ text: String, bytes: Int) -> String {
        guard bytes > 0 else { return "" }
        guard text.utf8.count > bytes else { return text }
        let marker = "\n[context omitted]"
        guard bytes > marker.utf8.count else { return "" }
        var result = String(decoding: text.utf8.prefix(bytes - marker.utf8.count), as: UTF8.self)
        while result.utf8.count + marker.utf8.count > bytes { result.removeLast() }
        return result + marker
    }

    /// Shrinks a huge pasted log without losing what matters: strips terminal colour codes, folds repeats, and, if
    /// still too long, keeps the beginning, the end and the error lines in between. The full text stays readable
    /// with `<read_paste lines="a-b"/>`.
    static func condense(_ text: String, bytes: Int) -> String {
        guard bytes > 0 else { return "" }
        var cleaned = text
        if let ansi = try? NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]") {
            cleaned = ansi.stringByReplacingMatches(in: cleaned, range: NSRange(location: 0, length: (cleaned as NSString).length), withTemplate: "")
        }
        var lines: [String] = []
        var previous: String?
        var repeats = 0
        func flushRepeats() {
            if repeats > 0 { lines.append("… (dòng trên lặp lại \(repeats) lần)") }
            repeats = 0
        }
        for raw in cleaned.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            var line = raw
            while line.hasSuffix(" ") || line.hasSuffix("\r") { line.removeLast() }
            if line.count > 20, let first = line.first, "=-_*~#".contains(first), line.allSatisfy({ $0 == first }) {
                line = String(repeating: first, count: 12)
            }
            if line.count > 600 { line = String(line.prefix(600)) + "…" }
            if line == previous { repeats += 1; continue }
            flushRepeats()
            lines.append(line)
            previous = line
        }
        flushRepeats()
        let joined = lines.joined(separator: "\n")
        if joined.utf8.count <= bytes { return joined }

        let numbered = lines.count
        func take(_ indices: [Int], budget: Int) -> [Int] {
            var used = 0
            var result: [Int] = []
            for i in indices {
                let cost = lines[i].utf8.count + 1
                if used + cost > budget { break }
                used += cost
                result.append(i)
            }
            return result
        }
        let room = bytes - 400
        guard room > 200 else { return clipped(joined, bytes: bytes) }
        var keep = Set(take(Array(0..<numbered), budget: room * 3 / 10))
        keep.formUnion(take(Array((0..<numbered).reversed()), budget: room / 2))
        let errorWords = ["error", "exception", "failed", "failure", "fatal", "panic", "traceback", "cannot", "can't",
                          "not found", "denied", "undefined", "unsupported", "lỗi", "✗", "×", "warn"]
        var errorLines: [Int] = []
        for (i, line) in lines.enumerated() where !keep.contains(i) {
            let lower = line.lowercased()
            if errorWords.contains(where: { lower.contains($0) }) {
                errorLines.append(contentsOf: [i - 1, i, i + 1].filter { $0 >= 0 && $0 < numbered && !keep.contains($0) })
            }
        }
        keep.formUnion(take(errorLines, budget: room / 5))
        var out: [String] = []
        var skipped = 0
        for i in 0..<numbered {
            if keep.contains(i) {
                if skipped > 0 { out.append("[… lược \(skipped) dòng …]"); skipped = 0 }
                out.append(lines[i])
            } else {
                skipped += 1
            }
        }
        if skipped > 0 { out.append("[… lược \(skipped) dòng …]") }
        out.append("[Nội dung dài (\(text.components(separatedBy: "\n").count) dòng) đã được rút gọn. Xem phần khác bằng <read_paste lines=\"a-b\"/>.]")
        return clipped(out.joined(separator: "\n"), bytes: bytes)
    }

    static func prepare(
        system: String, history: [AIChatTurn], baseURL: String, format: AIAPIFormat,
        reduced: Bool = false, systemBuilder: ((Int) -> String)? = nil
    ) throws -> Request {
        var ceiling = limit(baseURL: baseURL, format: format, reduced: reduced)
        guard let latestIndex = history.lastIndex(where: { $0.role == .user }) else {
            return Request(system: clipped(system, bytes: ceiling / 2), history: [])
        }
        var latest = history[latestIndex]
        let textOnly = isPollinations(baseURL)
        // A huge paste (terminal log, whole file) is condensed to fit instead of failing with HTTP 413.
        let room = ceiling * 6 / 10
        if cost(system: "", history: [AIChatTurn(role: .user, text: latest.text)]) > room {
            latest = AIChatTurn(role: .user, text: condense(latest.text, bytes: room - 400), attachments: latest.attachments)
        }
        let imageNote = textOnly && !latest.attachments.isEmpty
            ? "\n[This endpoint receives screenshot OCR text in context, not image pixels. Do not infer unseen visual details.]" : ""
        let required = AIChatTurn(role: .user, text: latest.text + imageNote,
                                  attachments: textOnly ? [] : latest.attachments)
        let requiredCost = cost(system: "", history: [required])
        if reduced {
            ceiling = min(limit(baseURL: baseURL, format: format), max(ceiling, requiredCost + 1200))
        }
        guard requiredCost + 600 < ceiling else {
            throw AIProviderError.http(413, "Latest request exceeds this endpoint's input budget (\(ceiling) bytes). The request was not truncated. Shorten the request or use a larger-context endpoint.")
        }
        let systemBudget = (ceiling - requiredCost - 256) * 3 / 4
        var prompt = systemBuilder?(systemBudget) ?? clipped(system, bytes: systemBudget)
        // JSON escaping can expand text (e.g. control characters); re-render rather than
        // chopping the prompt's tail, which could remove the requested diagnostic excerpt.
        var budget = systemBudget
        while cost(system: prompt, history: [required]) > ceiling && budget > 0 {
            budget /= 2
            prompt = systemBuilder?(budget) ?? clipped(system, bytes: budget)
        }
        var bounded = [required]
        for turn in history[..<latestIndex].suffix(11).reversed() {
            let candidate = AIChatTurn(role: turn.role, text: clipped(turn.text, bytes: ceiling / 8))
            if cost(system: prompt, history: [candidate] + bounded) > ceiling { break }
            bounded.insert(candidate, at: 0)
        }
        while bounded.first?.role == .assistant { bounded.removeFirst() }
        return Request(system: prompt, history: bounded)
    }

    static func diagnosticLines(in text: String, path: String?) -> [Int] {
        let file = path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        let patterns = [#"(?i)\b(?:line|dòng|dong)\s*[:#]?\s*(\d{1,7})\b"#]
            + (file.isEmpty ? [] : [NSRegularExpression.escapedPattern(for: file) + #"[\"']?\s*[:(]\s*(\d{1,7})"#])
        let ns = text as NSString
        var lines: [Int] = []
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if let n = Int(ns.substring(with: match.range(at: 1))), n > 0, !lines.contains(n) {
                    lines.append(n)
                }
            }
        }
        return Array(lines.prefix(4))
    }

    /// Render outward from each requested line, never from the beginning of a large file.
    static func fileContext(_ content: String, path: String?, references: String, bytes: Int) -> String {
        guard bytes > 0 else { return "" }
        if content.utf8.count <= bytes { return content }
        let lines = content.components(separatedBy: "\n")
        let requested = diagnosticLines(in: references, path: path).filter { $0 <= lines.count }
        let anchors = requested.isEmpty ? [1] : requested
        let header = "PARTIAL FILE — excerpts only, \(lines.count) lines total. Do not replace this file with an excerpt. Request missing code before a full-file edit.\n"
        var chosen: [Int: String] = [:]
        var remaining = max(0, bytes - header.utf8.count - 100)
        for distance in 0...60 {
            for anchor in anchors {
                for line in (distance == 0 ? [anchor] : [anchor - distance, anchor + distance]) {
                    guard line > 0, line <= lines.count, chosen[line] == nil else { continue }
                    let rendered = "\(line): \(lines[line - 1])"
                    guard rendered.utf8.count + 1 <= remaining else {
                        if distance == 0 {
                            chosen[line] = "\(line): [line exceeds budget; request this line separately]"
                        }
                        continue
                    }
                    chosen[line] = rendered
                    remaining -= rendered.utf8.count + 1
                }
            }
        }
        return clipped(header + chosen.keys.sorted().compactMap { chosen[$0] }.joined(separator: "\n"), bytes: bytes)
    }
}
