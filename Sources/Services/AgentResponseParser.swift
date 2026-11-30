import Foundation

/// Turns the raw streamed model text into: visible prose, file edits and terminal commands.
/// It is called on every stream flush, so it must cope with half-written `<file_edit>` blocks and
/// reuse ids/state from the previous call so the UI does not flicker or lose user decisions.
@MainActor
enum AgentResponseParser {
    struct Output {
        var text: String
        var edits: [AgentProposedEdit]
        var commands: [AgentProposedCommand]
        var tools: [AgentToolCall]
        /// Indices (into `edits`) whose block just became complete in this parse.
        var completedEditIndices: [Int]
    }

    private static let editOpen = "<file_edit"
    private static let editClose = "</file_edit>"
    private static let cmdOpen = "<run_command"
    private static let cmdClose = "</run_command>"
    private static let patchOpen = "<file_patch"
    private static let patchClose = "</file_patch>"

    static func parse(
        _ rawInput: String,
        partial: Bool,
        previousEdits: [AgentProposedEdit],
        previousCommands: [AgentProposedCommand],
        previousTools: [AgentToolCall] = [],
        existingFileReader: (String) -> String?
    ) -> Output {
        let raw = rawInput.replacingOccurrences(of: "\r\n", with: "\n")
        var visible = ""
        var edits: [AgentProposedEdit] = []
        var commands: [AgentProposedCommand] = []
        var completed: [Int] = []
        var tools: [AgentToolCall] = []
        /// File contents after the edits earlier in this same reply (a second patch applies on top of the first).
        var written: [String: String] = [:]
        var cursor = raw.startIndex

        func addTool(_ call: AgentToolCall) {
            let index = tools.count
            if index < previousTools.count, previousTools[index].name == call.name,
               previousTools[index].attributes == call.attributes, previousTools[index].body == call.body {
                tools.append(previousTools[index])
            } else {
                tools.append(call)
            }
        }

        while cursor < raw.endIndex {
            let candidates: [(Range<String.Index>?, String)] = [
                (raw.range(of: editOpen, range: cursor..<raw.endIndex), "edit"),
                (raw.range(of: patchOpen, range: cursor..<raw.endIndex), "patch"),
                (raw.range(of: cmdOpen, range: cursor..<raw.endIndex), "cmd"),
                (AgentTools.nextTool(in: raw, from: cursor), "tool")
            ]
            let next = candidates.compactMap { range, kind in range.map { (range: $0, kind: kind) } }
                .min { $0.range.lowerBound < $1.range.lowerBound }
            guard let hit = next else {
                visible += raw[cursor...]
                cursor = raw.endIndex
                break
            }
            visible += raw[cursor..<hit.range.lowerBound]

            if hit.kind == "tool" {
                if let match = AgentTools.parse(raw, at: hit.range.lowerBound) {
                    addTool(match.call)
                    visible += "\n🔧 `\(match.call.summary)`\(AgentTimeline.toolTag(tools[tools.count - 1].id.uuidString))\n"
                    cursor = match.end
                } else {
                    if !partial { visible += raw[hit.range.lowerBound...] }
                    cursor = raw.endIndex
                }
                continue
            }

            // The opening tag must be complete (`>` present) before we can say anything about it.
            guard let gt = raw.range(of: ">", range: hit.range.upperBound..<raw.endIndex) else {
                if !partial { visible += raw[hit.range.lowerBound...] }
                cursor = raw.endIndex
                break
            }
            let tag = String(raw[hit.range.lowerBound..<gt.upperBound])

            if hit.kind == "patch" {
                guard let path = attribute("path", in: tag) else {
                    visible += tag
                    cursor = gt.upperBound
                    continue
                }
                let normalized = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
                guard let close = raw.range(of: patchClose, range: gt.upperBound..<raw.endIndex) else {
                    visible += partial ? "\n*Đang sửa `\(normalized)`…*\n" : "\n⚠️ Phản hồi bị cắt giữa bản vá `\(normalized)`.\n"
                    cursor = raw.endIndex
                    break
                }
                cursor = close.upperBound
                guard !path.hasPrefix("/"), WorkspaceManager.isSafeRelativeSyncPath(normalized) else { continue }
                let index = edits.count
                let prev = index < previousEdits.count && previousEdits[index].relativePath == normalized ? previousEdits[index] : nil
                let original = written[normalized] ?? prev?.previousContent ?? existingFileReader(normalized)
                switch AgentTools.applyPatch(String(raw[gt.upperBound..<close.lowerBound]), to: original ?? "") {
                case .success(let content):
                    written[normalized] = content
                    var edit: AgentProposedEdit
                    if let prev, prev.newContent == content {
                        edit = prev
                    } else {
                        edit = AgentProposedEdit(id: prev?.id ?? UUID(), relativePath: normalized, oldContent: original, newContent: content, partial: false)
                        if let prev { edit.state = prev.state }
                        completed.append(index)
                    }
                    edits.append(edit)
                    visible += "\n*Đề xuất sửa `\(normalized)` (xem Diff bên dưới)*\n"
                case .failure(let error):
                    addTool(AgentToolCall(name: "patch_error", attributes: ["path": normalized], state: .failed, result: error.message))
                    visible += "\n⚠️ Không vá được `\(normalized)`: \(error.message)\n"
                }
                continue
            }

            if hit.kind == "edit" {
                guard let path = attribute("path", in: tag) else {
                    visible += tag
                    cursor = gt.upperBound
                    continue
                }
                let normalized = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
                var bodyStart = gt.upperBound
                if raw[bodyStart...].hasPrefix("\r\n") { bodyStart = raw.index(bodyStart, offsetBy: 2) }
                else if raw[bodyStart...].hasPrefix("\n") { bodyStart = raw.index(after: bodyStart) }

                let close = raw.range(of: editClose, range: bodyStart..<raw.endIndex)
                var body = String(raw[bodyStart..<(close?.lowerBound ?? raw.endIndex)])
                let closed = close != nil
                guard !path.hasPrefix("/"), WorkspaceManager.isSafeRelativeSyncPath(normalized) else {
                    visible += raw[hit.range.lowerBound..<(close?.upperBound ?? raw.endIndex)]
                    cursor = close?.upperBound ?? raw.endIndex
                    continue
                }
                if !closed {
                    if !partial {
                        visible += "\n⚠️ Phản hồi bị cắt giữa file `\(normalized)`, đã bỏ qua đề xuất chưa hoàn chỉnh.\n"
                        cursor = raw.endIndex
                        break
                    }
                    body = strippingPartialCloseTag(body)
                }
                body = trimmingClosingIndent(body)
                body = unwrappingCodeFence(body, closed: closed)

                let index = edits.count
                let prev = index < previousEdits.count && previousEdits[index].relativePath == normalized ? previousEdits[index] : nil
                if closed { written[normalized] = body }
                var edit: AgentProposedEdit
                if let prev, !prev.isPartial, closed, prev.newContent == body {
                    edit = prev
                } else {
                    let old = prev != nil ? prev!.previousContent : existingFileReader(normalized)
                    edit = AgentProposedEdit(id: prev?.id ?? UUID(), relativePath: normalized, oldContent: old, newContent: body, partial: !closed)
                    if let prev { edit.state = prev.state }
                    if closed { completed.append(index) }
                }
                edits.append(edit)
                visible += closed
                    ? "\n*Đề xuất cập nhật file `\(normalized)` (xem bảng Diff bên dưới)*\n"
                    : "\n*Đang viết `\(normalized)`…*\n"
                cursor = close?.upperBound ?? raw.endIndex
            } else {
                guard let close = raw.range(of: cmdClose, range: gt.upperBound..<raw.endIndex) else {
                    if !partial { visible += raw[hit.range.lowerBound...] }
                    else { visible += "\n*Đang soạn lệnh…*\n" }
                    cursor = raw.endIndex
                    break
                }
                var command = String(raw[gt.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if command.hasPrefix("$ ") { command = String(command.dropFirst(2)) }
                if command.isEmpty {
                    cursor = close.upperBound
                    continue
                }
                let index = commands.count
                if index < previousCommands.count, previousCommands[index].command == command {
                    commands.append(previousCommands[index])
                } else {
                    commands.append(AgentProposedCommand(command: command))
                }
                visible += "\n▶ `\(command.components(separatedBy: "\n").first ?? command)`\n"
                cursor = close.upperBound
            }
        }
        return Output(
            text: visible.trimmingCharacters(in: .whitespacesAndNewlines),
            edits: edits,
            commands: commands,
            tools: tools,
            completedEditIndices: completed
        )
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: name + #"\s*=\s*["']([^"']+)["']"#) else { return nil }
        let ns = tag as NSString
        guard let m = regex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// While streaming, the buffer may end with the first characters of `</file_edit>`.
    private static func strippingPartialCloseTag(_ body: String) -> String {
        guard let lt = body.lastIndex(of: "<") else { return body }
        let tail = String(body[lt...])
        return editClose.hasPrefix(tail) ? String(body[..<lt]) : body
    }

    /// Removes the newline + indentation that precedes the closing tag.
    private static func trimmingClosingIndent(_ body: String) -> String {
        guard let nl = body.lastIndex(of: "\n") else { return body }
        let tail = body[body.index(after: nl)...]
        guard tail.allSatisfy({ $0 == " " || $0 == "\t" }) else { return body }
        var result = String(body[..<nl])
        if result.hasSuffix("\r") { result.removeLast() }
        return result
    }

    /// Unwraps an accidental markdown code fence inside the block.
    private static func unwrappingCodeFence(_ body: String, closed: Bool) -> String {
        guard body.hasPrefix("```") else { return body }
        var lines = body.components(separatedBy: "\n")
        if lines.first?.hasPrefix("```") == true { lines.removeFirst() }
        if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}
