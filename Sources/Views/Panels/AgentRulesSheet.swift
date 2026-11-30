import SwiftUI

/// Rules and roles every agent follows: see what was found, switch rules off, pick a role, write or import files.
struct AgentRulesSheet: View {
    @ObservedObject var aiService: AIAgentService
    @ObservedObject private var library = AgentRuleLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var notice = ""

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    roleRow(name: nil, summary: "Trả lời theo mặc định")
                    ForEach(library.allRoles) { role in
                        roleRow(name: role.name, summary: role.summary.isEmpty ? role.source : role.summary + " · " + role.source)
                    }
                } header: {
                    Text("Vai trò của chat này")
                }

                ruleSection("Quy tắc của dự án", rules: library.rules.filter { $0.scope == .project })
                ruleSection("Quy tắc dùng chung (mọi dự án)", rules: library.rules.filter { $0.scope == .global })

                Section {
                    NavigationLink {
                        AgentRuleEditor(asRole: false)
                    } label: {
                        Label("Viết quy tắc mới", systemImage: "square.and.pencil")
                    }
                    NavigationLink {
                        AgentRuleEditor(asRole: true)
                    } label: {
                        Label("Viết vai trò mới", systemImage: "person.badge.plus")
                    }
                    Button {
                        importFile(asRole: false, global: false)
                    } label: {
                        Label("Nhập tệp quy tắc vào dự án (.md, .mdc)", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        importFile(asRole: false, global: true)
                    } label: {
                        Label("Nhập tệp quy tắc dùng chung", systemImage: "square.and.arrow.down.on.square")
                    }
                    Button {
                        importFile(asRole: true, global: true)
                    } label: {
                        Label("Nhập tệp vai trò", systemImage: "person.crop.circle.badge.plus")
                    }
                    if !notice.isEmpty {
                        Text(notice).font(.footnote).foregroundColor(.secondary)
                    }
                } header: {
                    Text("Thêm")
                } footer: {
                    Text("Tự nhận: AGENTS.md, CLAUDE.md, .cursorrules, .cursor/rules/*.mdc, .claude/rules, copilot-instructions, .cityiscoding/rules. Quy tắc dùng chung nằm trong Tệp › Cityiscoding › root › .cityiscoding › rules. Mọi model nhận quy tắc trong chỉ dẫn hệ thống; model tuân theo đến đâu còn tuỳ model, nhất là model miễn phí.")
                }
            }
            .navigationTitle("Quy tắc & vai trò")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
        }
        .task { await library.reload(projectRoot: aiService.projectRootProvider?(), force: true) }
    }

    private func roleRow(name: String?, summary: String) -> some View {
        Button {
            aiService.setRole(name)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name ?? "Không dùng vai trò").foregroundColor(.primary)
                    Text(summary).font(.caption).foregroundColor(.secondary).lineLimit(2)
                }
                Spacer()
                if aiService.roleName == name {
                    Image(systemName: "checkmark").foregroundColor(.accentColor)
                }
            }
        }
    }

    @ViewBuilder
    private func ruleSection(_ title: String, rules: [AgentRule]) -> some View {
        if !rules.isEmpty {
            Section {
                ForEach(rules) { rule in
                    HStack(spacing: 10) {
                        NavigationLink {
                            AgentRuleDetail(rule: rule)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.source).font(.system(size: 13, design: .monospaced)).lineLimit(1)
                                Text(Self.describe(rule)).font(.caption).foregroundColor(.secondary).lineLimit(2)
                                if rule.hiddenCharacters > 0 {
                                    Label("Đã bỏ \(rule.hiddenCharacters) ký tự ẩn — hãy xem kỹ tệp này", systemImage: "exclamationmark.triangle")
                                        .font(.caption)
                                        .foregroundColor(.orange)
                                }
                            }
                        }
                        Toggle("", isOn: Binding(get: { library.isEnabled(rule) }, set: { library.setEnabled(rule, $0) }))
                            .labelsHidden()
                    }
                }
            } header: {
                Text(title)
            }
        }
    }

    static func describe(_ rule: AgentRule) -> String {
        switch rule.mode {
        case .always: return "Luôn áp dụng"
        case .globs: return "Khi đụng tới " + rule.globs.joined(separator: ", ")
        case .onDemand: return "Khi liên quan · " + rule.summary
        case .manual: return "Chỉ khi gõ @rule:" + rule.name
        }
    }

    private func importFile(asRole: Bool, global: Bool) {
        NativeDocumentPickerPresenter.shared.presentCustomFilePicker(allowedExtensions: ["md", "mdc", "txt"]) { url in
            Task { @MainActor in notice = await library.importFile(url, asRole: asRole, global: global) }
        }
    }
}

private struct AgentRuleDetail: View {
    let rule: AgentRule
    @ObservedObject private var library = AgentRuleLibrary.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Text(AgentRulesSheet.describe(rule))
                Text("Gọi riêng: @rule:\(rule.name)").font(.system(size: 12, design: .monospaced))
            }
            Section {
                Text(String(rule.body.prefix(12_000)))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
            } header: {
                Text("Nội dung")
            }
            if library.canDelete(rule.path) {
                Section {
                    Button(role: .destructive) {
                        Task {
                            await library.delete(rule.path)
                            dismiss()
                        }
                    } label: {
                        Label("Xoá quy tắc này", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle(rule.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AgentRuleEditor: View {
    let asRole: Bool
    @ObservedObject private var library = AgentRuleLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var summary = ""
    @State private var globs = ""
    @State private var content = ""
    @State private var mode = AgentRule.Mode.always
    @State private var global = false
    @State private var failed = false

    var body: some View {
        Form {
            Section {
                TextField(asRole ? "Tên vai trò (vd: mentor)" : "Tên quy tắc (vd: phong-cach-code)", text: $name)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                Toggle("Dùng chung cho mọi dự án", isOn: $global)
                if !asRole {
                    Picker("Áp dụng", selection: $mode) {
                        Text("Luôn luôn").tag(AgentRule.Mode.always)
                        Text("Theo loại file").tag(AgentRule.Mode.globs)
                        Text("Khi liên quan").tag(AgentRule.Mode.onDemand)
                        Text("Khi gọi @rule").tag(AgentRule.Mode.manual)
                    }
                    if mode == .globs {
                        TextField("Mẫu file, vd: src/**/*.ts, *.py", text: $globs)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
                }
                if asRole || mode == .onDemand {
                    TextField("Mô tả ngắn (dùng khi nào)", text: $summary)
                }
            }
            Section {
                TextEditor(text: $content)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(minHeight: 180)
            } header: {
                Text(asRole ? "Model đóng vai thế nào" : "Nội dung quy tắc")
            }
            Section {
                Button("Lưu") {
                    Task {
                        let ok = asRole
                            ? await library.createRole(name: name, description: summary, body: content, global: global)
                            : await library.createRule(name: name, description: summary, mode: mode, globs: globs, body: content, global: global)
                        if ok { dismiss() } else { failed = true }
                    }
                }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || content.trimmingCharacters(in: .whitespaces).isEmpty
                          || (!asRole && mode == .globs && globs.isEmpty) || (!asRole && mode == .onDemand && summary.isEmpty))
                if failed {
                    Text("Không ghi được tệp. Quy tắc của dự án cần một dự án đang mở.").font(.footnote).foregroundColor(.red)
                }
            }
        }
        .navigationTitle(asRole ? "Vai trò mới" : "Quy tắc mới")
        .navigationBarTitleDisplayMode(.inline)
    }
}
