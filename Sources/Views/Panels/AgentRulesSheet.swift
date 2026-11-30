import SwiftUI

/// Rules and roles every agent follows: switch them off, pick a role, and create, edit, rename or delete the files.
struct AgentRulesSheet: View {
    @ObservedObject var aiService: AIAgentService
    @ObservedObject private var library = AgentRuleLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var notice = ""
    @State private var deleting: URL?

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    roleRow(name: nil, summary: "Trả lời theo mặc định")
                    ForEach(library.allRoles) { role in
                        roleItem(role)
                    }
                    NavigationLink {
                        AgentNewFile(asRole: true)
                    } label: {
                        Label("Viết vai trò mới", systemImage: "person.badge.plus")
                    }
                } header: {
                    Text("Vai trò của chat này")
                }

                ruleSection("Quy tắc của dự án", rules: library.rules.filter { $0.scope == .project })
                ruleSection("Quy tắc dùng chung (mọi dự án)", rules: library.rules.filter { $0.scope == .global })

                Section {
                    NavigationLink {
                        AgentNewFile(asRole: false)
                    } label: {
                        Label("Viết quy tắc mới", systemImage: "square.and.pencil")
                    }
                    Button { importFile(asRole: false, global: false) } label: {
                        Label("Nhập tệp quy tắc vào dự án", systemImage: "square.and.arrow.down")
                    }
                    Button { importFile(asRole: false, global: true) } label: {
                        Label("Nhập tệp quy tắc dùng chung", systemImage: "square.and.arrow.down.on.square")
                    }
                    Button { importFile(asRole: true, global: true) } label: {
                        Label("Nhập tệp vai trò", systemImage: "person.crop.circle.badge.plus")
                    }
                    if !notice.isEmpty {
                        Text(notice).font(.footnote).foregroundColor(.secondary)
                    }
                } header: {
                    Text("Thêm")
                } footer: {
                    Text("Chạm một tệp để sửa nội dung hoặc tên; vuốt trái để xoá. Tự nhận: AGENTS.md, CLAUDE.md, .cursorrules, .cursor/rules/*.mdc, .claude/rules, copilot-instructions, .cityiscoding/rules. Model tuân theo đến đâu còn tuỳ model, nhất là model miễn phí.")
                }
            }
            .navigationTitle("Quy tắc & vai trò")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
        }
        .task { await library.reload(projectRoot: aiService.projectRootProvider?(), force: true) }
        .confirmationDialog("Xoá “\(deleting?.lastPathComponent ?? "")”?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Xoá tệp", role: .destructive) {
                let url = deleting
                deleting = nil
                Task { await library.delete(url) }
            }
            Button("Huỷ", role: .cancel) { deleting = nil }
        }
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
    private func roleItem(_ role: AgentRole) -> some View {
        let summary = role.summary.isEmpty ? role.source : role.summary + " · " + role.source
        if let path = role.path, library.canModify(path) {
            HStack {
                roleRow(name: role.name, summary: summary)
                NavigationLink {
                    AgentFileEditor(url: path)
                } label: {
                    Image(systemName: "pencil").foregroundColor(.accentColor)
                }
                .frame(width: 44)
            }
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { deleting = path } label: { Label("Xoá", systemImage: "trash") }
            }
        } else {
            roleRow(name: role.name, summary: summary)
                .contextMenu {
                    Button {
                        Task {
                            guard let target = library.url(in: AgentRuleLibrary.rolePlaces[0], fileName: role.name + ".md") else { return }
                            let text = "---\nname: \(role.name)\ndescription: \(role.summary)\n---\n\n\(role.body)\n"
                            notice = await library.save(text, to: target, replacing: nil) ?? "Đã tạo bản sửa được của \(role.name)."
                        }
                    } label: {
                        Label("Tạo bản sửa được", systemImage: "plus.square.on.square")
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
                            if let path = rule.path { AgentFileEditor(url: path) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.source).font(.system(size: 13, design: .monospaced)).lineLimit(1).truncationMode(.middle)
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
                    .swipeActions(edge: .trailing) {
                        if library.canModify(rule.path) {
                            Button(role: .destructive) { deleting = rule.path } label: { Label("Xoá", systemImage: "trash") }
                        }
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

/// The whole file (front matter included) and its name.
private struct AgentFileEditor: View {
    let url: URL
    @ObservedObject private var library = AgentRuleLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var content = ""
    @State private var loaded = false
    @State private var problem = ""
    @State private var confirmDelete = false

    var body: some View {
        Form {
            Section {
                TextField("Tên tệp", text: $name)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(size: 14, design: .monospaced))
            } header: {
                Text("Tên tệp")
            } footer: {
                Text(url.deletingLastPathComponent().path.components(separatedBy: "/").suffix(3).joined(separator: "/"))
            }
            Section {
                TextEditor(text: $content)
                    .font(.system(size: 13, design: .monospaced))
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .frame(minHeight: 320)
            } header: {
                Text("Nội dung")
            } footer: {
                Text("Phần giữa hai dòng --- (nếu có) chọn khi nào áp dụng: alwaysApply: true, globs: src/**/*.ts, description: …")
            }
            Section {
                Button("Lưu") { save() }
                    .disabled(!loaded || name.trimmingCharacters(in: .whitespaces).isEmpty)
                Button(role: .destructive) { confirmDelete = true } label: { Text("Xoá tệp") }
                if !problem.isEmpty {
                    Text(problem).font(.footnote).foregroundColor(.red)
                }
            }
        }
        .navigationTitle(url.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !loaded else { return }
            name = url.lastPathComponent
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                content = text
                loaded = true
            } else {
                problem = "Không đọc được tệp."
            }
        }
        .confirmationDialog("Xoá “\(url.lastPathComponent)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Xoá tệp", role: .destructive) {
                Task {
                    await library.delete(url)
                    dismiss()
                }
            }
            Button("Huỷ", role: .cancel) {}
        }
    }

    private func save() {
        guard let file = AgentRules.validFileName(name, defaultExtension: url.pathExtension.isEmpty ? "md" : url.pathExtension) else {
            problem = "Tên tệp không hợp lệ."
            return
        }
        let target = url.deletingLastPathComponent().appendingPathComponent(file)
        Task {
            if let error = await library.save(content, to: target, replacing: url) {
                problem = error
            } else {
                dismiss()
            }
        }
    }
}

private struct AgentNewFile: View {
    let asRole: Bool
    @ObservedObject private var library = AgentRuleLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var fileName = ""
    @State private var place = 0
    @State private var summary = ""
    @State private var globs = ""
    @State private var content = ""
    @State private var mode = AgentRule.Mode.always
    @State private var problem = ""

    private var places: [AgentRuleLibrary.Place] { asRole ? AgentRuleLibrary.rolePlaces : AgentRuleLibrary.rulePlaces }
    private var chosen: AgentRuleLibrary.Place { places[min(place, places.count - 1)] }
    private var finalName: String? { AgentRules.validFileName(fileName, defaultExtension: chosen.ext) }

    var body: some View {
        Form {
            Section {
                TextField(asRole ? "mentor.md" : "ten-quy-tac.\(chosen.ext)", text: $fileName)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(size: 14, design: .monospaced))
                Picker("Thư mục", selection: $place) {
                    ForEach(places.indices, id: \.self) { index in
                        Text(places[index].title).tag(index)
                    }
                }
            } header: {
                Text("Tên tệp")
            } footer: {
                Text(finalName.map { "Sẽ tạo: " + (chosen.global ? "~/" : "") + (chosen.folder.isEmpty ? "" : chosen.folder + "/") + $0 }
                     ?? "Nhập đúng tên tệp bạn muốn; thiếu đuôi sẽ thêm .\(chosen.ext).")
            }
            if !asRole && !chosen.folder.isEmpty {
                Section {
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
                    if mode == .onDemand {
                        TextField("Mô tả ngắn (dùng khi nào)", text: $summary)
                    }
                }
            }
            if asRole {
                Section { TextField("Mô tả ngắn", text: $summary) }
            }
            Section {
                TextEditor(text: $content)
                    .font(.system(size: 13, design: .monospaced))
                    .frame(minHeight: 220)
            } header: {
                Text(asRole ? "Model đóng vai thế nào" : "Nội dung")
            }
            Section {
                Button("Lưu") { save() }
                    .disabled(finalName == nil || content.trimmingCharacters(in: .whitespaces).isEmpty)
                if !problem.isEmpty {
                    Text(problem).font(.footnote).foregroundColor(.red)
                }
            }
        }
        .navigationTitle(asRole ? "Vai trò mới" : "Quy tắc mới")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save() {
        guard let name = finalName, let target = library.url(in: chosen, fileName: name) else {
            problem = "Quy tắc của dự án cần một dự án đang mở."
            return
        }
        let text: String
        if asRole {
            let role = AgentRules.fileName((name as NSString).deletingPathExtension)
            text = "---\nname: \(role)\ndescription: \(summary.replacingOccurrences(of: "\n", with: " "))\n---\n\n\(content)\n"
        } else if chosen.folder.isEmpty {
            // Root instruction files are plain Markdown.
            text = content + "\n"
        } else {
            text = AgentRules.fileText(mode: mode, description: summary, globs: globs, body: content)
        }
        Task {
            if let error = await library.save(text, to: target, replacing: nil) {
                problem = error
            } else {
                dismiss()
            }
        }
    }
}
