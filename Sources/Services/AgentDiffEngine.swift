import Foundation

/// One contiguous group of changed lines (a "part" the user can accept or reject on its own).
public struct DiffHunk: Identifiable, Codable, Equatable {
    public let id: Int
    /// 1-based line in the ORIGINAL file where the hunk starts (for display).
    public let oldLine: Int
    public let removed: [String]
    public let added: [String]
}

/// One line of a unified diff as Cursor / Claude Code show it: numbered, coloured, with context around changes.
public struct DiffRow: Codable, Equatable {
    public enum Kind: String, Codable { case context, added, removed, gap }
    public let kind: Kind
    /// 1-based line numbers in the old / new file (nil where the line does not exist on that side).
    public let oldLine: Int?
    public let newLine: Int?
    public let text: String
}

/// Line based diff with hunk-level merge. Pure functions, no UI.
public enum AgentDiffEngine {
    /// Unified diff rows: every change with `context` unchanged lines around it, folded gaps in between.
    public static func rows(old: String, new: String, context: Int = 3, limit: Int = 800) -> [DiffRow] {
        let ops = operations(old: splitLines(old), new: splitLines(new))
        guard !ops.isEmpty else { return [] }
        var isChange = [Bool](repeating: false, count: ops.count)
        for (i, op) in ops.enumerated() {
            if case .equal = op { continue }
            isChange[i] = true
        }
        guard isChange.contains(true) else { return [] }
        // Lines to show: changes plus `context` lines on each side.
        var show = [Bool](repeating: false, count: ops.count)
        for i in ops.indices where isChange[i] {
            for j in max(0, i - context)...min(ops.count - 1, i + context) { show[j] = true }
        }
        var result: [DiffRow] = []
        var oldNo = 1
        var newNo = 1
        var hidden = 0
        func clean(_ s: String) -> String { s.replacingOccurrences(of: "\t", with: "    ") }
        for (i, op) in ops.enumerated() {
            if !show[i] {
                hidden += 1
                if case .equal = op { oldNo += 1; newNo += 1 }
                continue
            }
            if hidden > 0 {
                result.append(DiffRow(kind: .gap, oldLine: nil, newLine: nil, text: "⋯ \(hidden) dòng không đổi"))
                hidden = 0
            }
            if result.count >= limit {
                let left = ops[i...].filter { if case .equal = $0 { return false } else { return true } }.count
                result.append(DiffRow(kind: .gap, oldLine: nil, newLine: nil, text: "⋯ còn \(left) dòng thay đổi (mở file để xem)"))
                return result
            }
            switch op {
            case .equal(let line):
                result.append(DiffRow(kind: .context, oldLine: oldNo, newLine: newNo, text: clean(line)))
                oldNo += 1; newNo += 1
            case .remove(let line):
                result.append(DiffRow(kind: .removed, oldLine: oldNo, newLine: nil, text: clean(line)))
                oldNo += 1
            case .add(let line):
                result.append(DiffRow(kind: .added, oldLine: nil, newLine: newNo, text: clean(line)))
                newNo += 1
            }
        }
        if hidden > 0 { result.append(DiffRow(kind: .gap, oldLine: nil, newLine: nil, text: "⋯ \(hidden) dòng không đổi")) }
        return result
    }

    enum Op {
        case equal(String)
        case remove(String)
        case add(String)
    }

    static func splitLines(_ text: String) -> [String] {
        text.isEmpty ? [] : text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    /// Longest-common-subsequence edit script. Falls back to "replace everything" for huge inputs.
    static func operations(old: [String], new: [String]) -> [Op] {
        let m = old.count
        let n = new.count
        if m == 0 { return new.map { .add($0) } }
        if n == 0 { return old.map { .remove($0) } }

        // Trim the common prefix/suffix first: edits are usually local, this keeps the table tiny.
        var prefix = 0
        while prefix < m, prefix < n, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < m - prefix, suffix < n - prefix, old[m - 1 - suffix] == new[n - 1 - suffix] { suffix += 1 }
        let a = Array(old[prefix..<(m - suffix)])
        let b = Array(new[prefix..<(n - suffix)])

        var ops: [Op] = old[0..<prefix].map { .equal($0) }
        ops.append(contentsOf: middleOperations(a, b))
        ops.append(contentsOf: old[(m - suffix)..<m].map { .equal($0) })
        return ops
    }

    private static func middleOperations(_ a: [String], _ b: [String]) -> [Op] {
        let m = a.count
        let n = b.count
        if m == 0 { return b.map { .add($0) } }
        if n == 0 { return a.map { .remove($0) } }
        if m * n > 4_000_000 {
            return a.map { .remove($0) } + b.map { .add($0) }
        }
        let width = n + 1
        var dp = [Int32](repeating: 0, count: (m + 1) * width)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                if a[i] == b[j] {
                    dp[i * width + j] = dp[(i + 1) * width + j + 1] + 1
                } else {
                    dp[i * width + j] = max(dp[(i + 1) * width + j], dp[i * width + j + 1])
                }
            }
        }
        var ops: [Op] = []
        var i = 0
        var j = 0
        while i < m && j < n {
            if a[i] == b[j] {
                ops.append(.equal(a[i]))
                i += 1
                j += 1
            } else if dp[(i + 1) * width + j] >= dp[i * width + j + 1] {
                ops.append(.remove(a[i]))
                i += 1
            } else {
                ops.append(.add(b[j]))
                j += 1
            }
        }
        while i < m { ops.append(.remove(a[i])); i += 1 }
        while j < n { ops.append(.add(b[j])); j += 1 }
        return ops
    }

    public static func hunks(old: String, new: String) -> [DiffHunk] {
        let ops = operations(old: splitLines(old), new: splitLines(new))
        var result: [DiffHunk] = []
        var removed: [String] = []
        var added: [String] = []
        var oldLine = 1
        var hunkStart = 1
        func flush() {
            guard !removed.isEmpty || !added.isEmpty else { return }
            result.append(DiffHunk(id: result.count, oldLine: hunkStart, removed: removed, added: added))
            removed = []
            added = []
        }
        for op in ops {
            switch op {
            case .equal:
                flush()
                oldLine += 1
            case .remove(let line):
                if removed.isEmpty && added.isEmpty { hunkStart = oldLine }
                removed.append(line)
                oldLine += 1
            case .add(let line):
                if removed.isEmpty && added.isEmpty { hunkStart = oldLine }
                added.append(line)
            }
        }
        flush()
        return result
    }

    /// Builds the file text where only the hunks in `accepted` are taken from `new`; everything else stays as `old`.
    public static func merge(old: String, new: String, accepted: Set<Int>) -> String {
        let ops = operations(old: splitLines(old), new: splitLines(new))
        var out: [String] = []
        var removed: [String] = []
        var added: [String] = []
        var index = 0
        func flush() {
            guard !removed.isEmpty || !added.isEmpty else { return }
            out.append(contentsOf: accepted.contains(index) ? added : removed)
            index += 1
            removed = []
            added = []
        }
        for op in ops {
            switch op {
            case .equal(let line):
                flush()
                out.append(line)
            case .remove(let line):
                removed.append(line)
            case .add(let line):
                added.append(line)
            }
        }
        flush()
        return out.joined(separator: "\n")
    }

    // MARK: - Unified diff text (git diff, a CLI's edit result)

    /// Rows of a unified diff printed by a tool; nil when the text is not one. A hunk that removes every old line
    /// and adds every new line (a whole-file rewrite, what some CLIs report for any edit) is diffed line by line
    /// again, so only what really changed is red / green instead of the whole file showing as deleted.
    public static func parseUnified(_ text: String, limit: Int = 1500) -> [DiffRow]? {
        guard text.utf8.count < 600_000, text.contains("@@ -") else { return nil }
        struct Hunk { var oldStart: Int; var newStart: Int; var lines: [(Character, String)] }
        var hunks: [Hunk] = []
        // Line endings are compared apart (a CRLF ↔ LF rewrite is reported as such below).
        var body = text.replacingOccurrences(of: "\r\n", with: "\n")
        while body.hasSuffix("\n") { body.removeLast() }
        for raw in body.components(separatedBy: "\n") {
            if raw.hasPrefix("@@ -") {
                guard let header = hunkHeader(raw) else { continue }
                hunks.append(Hunk(oldStart: header.old, newStart: header.new, lines: []))
                continue
            }
            guard !hunks.isEmpty else { continue }
            if raw.hasPrefix("diff --git ") || raw.hasPrefix("index ") || raw.hasPrefix("--- ") || raw.hasPrefix("+++ ") { continue }
            if raw.hasPrefix("\\") { continue } // "\ No newline at end of file"
            guard let first = raw.first, "+- ".contains(first) else {
                if raw.isEmpty { hunks[hunks.count - 1].lines.append((" ", "")) }
                continue
            }
            hunks[hunks.count - 1].lines.append((first, String(raw.dropFirst())))
        }
        guard !hunks.isEmpty, hunks.contains(where: { $0.lines.contains { $0.0 != " " } }) else { return nil }
        var rows: [DiffRow] = []
        for (index, hunk) in hunks.enumerated() {
            if index > 0 || hunk.oldStart > 1 || hunk.newStart > 1 {
                rows.append(DiffRow(kind: .gap, oldLine: nil, newLine: nil, text: "⋯"))
            }
            let removed = hunk.lines.filter { $0.0 == "-" }.map(\.1)
            let added = hunk.lines.filter { $0.0 == "+" }.map(\.1)
            let wholeRewrite = !removed.isEmpty && !added.isEmpty && !hunk.lines.contains { $0.0 == " " }
                && hunk.lines.prefix(removed.count).allSatisfy { $0.0 == "-" }
            if wholeRewrite {
                if removed.map({ $0.replacingOccurrences(of: "\r", with: "") }) == added.map({ $0.replacingOccurrences(of: "\r", with: "") }) {
                    rows.append(DiffRow(kind: .gap, oldLine: nil, newLine: nil, text: "Chỉ đổi kiểu xuống dòng (CRLF ↔ LF), nội dung giữ nguyên"))
                    continue
                }
                let again = Self.rows(old: removed.joined(separator: "\n"), new: added.joined(separator: "\n"))
                rows += again.map { row in
                    DiffRow(kind: row.kind, oldLine: row.oldLine.map { $0 + hunk.oldStart - 1 },
                            newLine: row.newLine.map { $0 + hunk.newStart - 1 }, text: row.text)
                }
                continue
            }
            var old = hunk.oldStart
            var new = hunk.newStart
            for (sign, line) in hunk.lines {
                switch sign {
                case "-": rows.append(DiffRow(kind: .removed, oldLine: old, newLine: nil, text: line)); old += 1
                case "+": rows.append(DiffRow(kind: .added, oldLine: nil, newLine: new, text: line)); new += 1
                default: rows.append(DiffRow(kind: .context, oldLine: old, newLine: new, text: line)); old += 1; new += 1
                }
            }
            if rows.count > limit { break }
        }
        return Array(rows.prefix(limit))
    }

    /// `@@ -12,7 +12,9 @@ …` → (12, 12).
    static func hunkHeader(_ line: String) -> (old: Int, new: Int)? {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func start(_ part: Substring) -> Int? { Int(part.dropFirst().split(separator: ",").first ?? "") }
        guard let old = start(parts[1]), let new = start(parts[2]) else { return nil }
        return (max(old, 1), max(new, 1))
    }
}
