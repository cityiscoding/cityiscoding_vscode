import SwiftUI

/// The skill manager as a sheet of the agent panel (also opened by `/skills`).
struct AgentSkillsSheet: View {
    @ObservedObject var aiService: AIAgentService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationContainer {
            AgentSkillsManager(aiService: aiService)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
                }
        }
    }
}

/// One place for every skill: the SKILL.md library of this project, of every project and of each agent's folders,
/// the app's quick "/" commands, skills.sh search and install, and which agents see what. Claude Code, Codex, Copilot
/// and Cursor read their own folders; personal skills are linked into all of them in the terminal VM
/// (AgentSkillLibrary.syncAgents), and the app's agent gets every skill through its prompt.
struct AgentSkillsManager: View {
    /// Nil where no agent panel exists yet (the quick commands section is left out).
    let aiService: AIAgentService?
    @ObservedObject private var library = AgentSkillLibrary.shared
    @ObservedObject private var vm = VMGuestSSH.shared
    @State private var filter = ""
    @State private var query = ""
    @State private var hits: [SkillRegistry.Hit] = []
    @State private var searching = false
    @State private var installing: String?
    @State private var message = ""
    @State private var syncing = false

    private var root: URL? { aiService?.projectRootProvider?() ?? library.projectRoot }

    private func matches(_ skill: LibrarySkill) -> Bool {
        let text = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return text.isEmpty || skill.name.contains(text) || skill.description.lowercased().contains(text)
    }

    var body: some View {
        List {
            agentsSection
            skillSection("Dự án này", footer: "Đặt ở .agents/skills (Codex, Copilot, Cursor) kèm liên kết trong .claude/skills (Claude Code), như npx skills add.",
                         skills: library.skills.filter { $0.scope == .project && matches($0) })
            skillSection("Dùng chung (mọi dự án)", footer: "Thư viện chung ~/.cityiscoding/skills và thư mục riêng của từng agent (~/.agents, ~/.claude, ~/.copilot, ~/.cursor, ~/.codex) trong Tệp › Cityiscoding › root.",
                         skills: library.skills.filter { $0.scope == .global && matches($0) })
            skillSection("Có sẵn trong app", footer: nil, skills: library.skills.filter { $0.scope == .builtIn && matches($0) })
            if let aiService {
                AgentQuickCommandsSection(aiService: aiService, projectRoot: root, message: $message)
            }
            searchSection
            if !library.suggestions.isEmpty {
                Section("Gợi ý cho stack dự án") {
                    ForEach(library.suggestions, id: \.id) { hit in hitRow(hit) }
                }
            }
        }
        .navigationTitle("Skill (\(library.skills.count))")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $filter, prompt: "Lọc theo tên hoặc mô tả")
        .task {
            if let root { await library.reload(projectRoot: root, force: true) }
        }
    }

    // MARK: Agents

    private var agentsSection: some View {
        Section {
            Toggle("Tự chọn skill phù hợp cho mọi model", isOn: $library.autoUse)
            Toggle("Tự cài skill chính thức cho stack dự án", isOn: $library.autoInstall)
            VStack(alignment: .leading, spacing: 4) {
                Label("Agent trong app (mọi model API; Codex, Copilot, Cursor khi chạy từ bảng agent)", systemImage: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                Text("Thấy mọi skill: mục lục trong prompt, kèm nội dung các skill khớp yêu cầu.")
                    .font(.footnote).foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("Claude Code, Codex, Copilot, Cursor trong máy ảo", systemImage: "terminal")
                    .font(.system(size: 13, weight: .semibold))
                Text(library.bridgeNote.isEmpty
                     ? (vm.connected ? "Đang nối skill dùng chung vào thư mục của từng agent…" : "Skill dùng chung được nối vào thư mục của từng agent (kể cả tài khoản phụ) khi máy ảo chạy.")
                     : library.bridgeNote)
                    .font(.footnote).foregroundColor(.secondary)
                Button {
                    syncing = true
                    Task {
                        await library.syncAgents(force: true)
                        syncing = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if syncing { ProgressView().scaleEffect(0.8) }
                        Text("Nối lại ngay")
                    }
                }
                .disabled(syncing || !vm.connected)
            }
            if !message.isEmpty {
                Text(message).font(.footnote).foregroundColor(.secondary)
            }
        } header: {
            Text("Agent nào thấy skill")
        }
    }

    // MARK: Library

    @ViewBuilder
    private func skillSection(_ title: String, footer: String?, skills: [LibrarySkill]) -> some View {
        if !skills.isEmpty || footer != nil {
            Section {
                if skills.isEmpty {
                    Text(filter.isEmpty ? "Chưa có skill." : "Không có skill khớp.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                ForEach(skills.sorted { $0.name < $1.name }) { skill in
                    NavigationLink {
                        AgentSkillDetail(skill: skill, projectRoot: root)
                    } label: {
                        AgentSkillRow(skill: skill, agents: library.agentsSeeing(skill))
                    }
                }
            } header: {
                Text("\(title) (\(skills.count))")
            } footer: {
                if let footer { Text(footer) }
            }
        }
    }

    // MARK: skills.sh

    private var searchSection: some View {
        Section {
            HStack {
                TextField("Từ khoá, vd: swiftui performance", text: $query)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit(search)
                if searching {
                    ProgressView()
                } else {
                    Button("Tìm", action: search)
                        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            ForEach(hits.prefix(12), id: \.id) { hit in hitRow(hit) }
        } header: {
            Text("Tìm & cài từ skills.sh")
        } footer: {
            Text("Nên chọn skill nhiều lượt cài, nguồn chính thức (vercel-labs, anthropics, microsoft, tổ chức của framework). Cài cho dự án: mọi agent của dự án thấy; cài dùng chung: mọi dự án.")
        }
    }

    private func search() {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !searching else { return }
        searching = true
        message = ""
        Task {
            do {
                hits = try await library.findSkills(text)
                if hits.isEmpty { message = "skills.sh không có kết quả cho “\(text)”." }
            } catch {
                message = "Không tìm được trên skills.sh: " + error.localizedDescription
            }
            searching = false
        }
    }

    private func hitRow(_ hit: SkillRegistry.Hit) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(hit.skill).font(.system(size: 14, weight: .medium))
                Text("\(hit.source) · \(hit.installs) lượt cài").font(.system(size: 12)).foregroundColor(.secondary)
            }
            Spacer()
            if installing == hit.id {
                ProgressView()
            } else if library.skills.contains(where: { $0.name == hit.skill.lowercased() }) {
                Text("Đã có").font(.footnote).foregroundColor(.secondary)
            } else {
                Menu("Cài") {
                    Button("Cho dự án này") { install(hit, global: false) }
                        .disabled(root == nil)
                    Button("Dùng chung (mọi dự án)") { install(hit, global: true) }
                }
                .disabled(installing != nil)
            }
        }
    }

    private func install(_ hit: SkillRegistry.Hit, global: Bool) {
        guard let root else {
            message = "Mở một dự án trước."
            return
        }
        guard let spec = SkillRegistry.parseSpec(hit.spec) else {
            message = "Không đọc được \(hit.spec)."
            return
        }
        installing = hit.id
        message = ""
        Task {
            do {
                // A stack suggestion also leaves the suggestion list.
                if !global && library.suggestions.contains(where: { $0.id == hit.id }) {
                    try await library.installSuggestion(hit, projectRoot: root)
                } else {
                    _ = try await library.installSkill(spec, projectRoot: root, global: global)
                }
                message = global ? "Đã cài \(hit.skill) dùng chung." : "Đã cài \(hit.skill) cho dự án (Claude Code, Codex, Copilot, Cursor đều thấy)."
            } catch {
                message = "Cài lỗi: " + error.localizedDescription
            }
            installing = nil
        }
    }
}

/// Name, description, folder and the agents that see the skill.
struct AgentSkillRow: View {
    let skill: LibrarySkill
    let agents: [SkillAgent]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(skill.slash)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                if skill.isCommand {
                    Text("lệnh").font(.system(size: 10, weight: .semibold)).foregroundColor(.orange)
                }
                if !skill.modelInvocable {
                    Text("chỉ khi gõ").font(.system(size: 10, weight: .semibold)).foregroundColor(.secondary)
                }
            }
            if !skill.description.isEmpty {
                Text(skill.description)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Text(skill.folder + " · " + (agents.isEmpty ? "agent trong app" : agents.map(\.title).joined(separator: ", ")))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }
}

/// The app's quick "/" commands (prompt snippets, read by the app's agent only): create, delete, or save one as a
/// SKILL.md so the agent CLIs can use it too.
struct AgentQuickCommandsSection: View {
    @ObservedObject var aiService: AIAgentService
    let projectRoot: URL?
    @Binding var message: String
    @State private var command = ""
    @State private var title = ""
    @State private var instruction = ""

    var body: some View {
        Section {
            ForEach(aiService.allSkills) { skill in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(skill.slashCommand) — \(skill.title)")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundColor(.orange)
                    Text(skill.summary).font(.caption).foregroundColor(.secondary).lineLimit(2)
                }
                .contextMenu {
                    Button { export(skill, global: false) } label: { Label("Lưu thành SKILL.md cho dự án", systemImage: "doc.badge.plus") }
                        .disabled(projectRoot == nil)
                    Button { export(skill, global: true) } label: { Label("Lưu thành SKILL.md dùng chung", systemImage: "square.and.arrow.down.on.square") }
                    if !skill.isBuiltIn {
                        Button(role: .destructive) { aiService.deleteCustomSkill(id: skill.id) } label: { Label("Xoá", systemImage: "trash") }
                    }
                }
                .swipeActions {
                    if !skill.isBuiltIn {
                        Button(role: .destructive) { aiService.deleteCustomSkill(id: skill.id) } label: { Label("Xoá", systemImage: "trash") }
                    }
                }
            }
            TextField("/lệnh (vd: /api, /clean)", text: $command)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            TextField("Tên ngắn", text: $title)
            TextField("Chỉ dẫn cho AI khi gọi lệnh này…", text: $instruction)
            Button {
                aiService.addCustomSkill(slashCommand: command, title: title, instruction: instruction)
                command = ""
                title = ""
                instruction = ""
            } label: {
                Label("Lưu lệnh nhanh", systemImage: "checkmark.circle.fill")
            }
            .disabled(command.trimmingCharacters(in: .whitespaces).isEmpty || instruction.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("Lệnh nhanh / của app (\(aiService.allSkills.count))")
        } footer: {
            Text("Chỉ agent trong app đọc lệnh nhanh. Giữ ngón tay trên một lệnh để lưu nó thành SKILL.md, khi đó Claude Code, Codex, Copilot và Cursor cũng dùng được.")
        }
    }

    private func export(_ skill: AgentSkill, global: Bool) {
        guard let root = projectRoot ?? AgentSkillLibrary.shared.projectRoot else {
            message = "Mở một dự án trước."
            return
        }
        Task {
            do {
                let saved = try await AgentSkillLibrary.shared.saveQuickCommand(skill, projectRoot: root, global: global)
                if saved != nil, !skill.isBuiltIn { aiService.deleteCustomSkill(id: skill.id) }
                message = saved.map { "Đã lưu \($0.slash) thành SKILL.md (\(global ? "dùng chung" : "dự án"))." } ?? "Không lưu được."
            } catch {
                message = "Lưu lỗi: " + error.localizedDescription
            }
        }
    }
}

/// One skill: where it is, who sees it, its text (editable), and copy / delete.
struct AgentSkillDetail: View {
    let skill: LibrarySkill
    let projectRoot: URL?
    @ObservedObject private var library = AgentSkillLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var loaded = ""
    @State private var notice = ""
    @State private var confirmDelete = false

    private var editable: Bool { skill.scope != .builtIn }

    var body: some View {
        List {
            Section {
                if !skill.description.isEmpty { Text(skill.description).font(.system(size: 14)) }
                labeled("Thư mục", skill.folder.isEmpty ? skill.source : skill.folder)
                let agents = library.agentsSeeing(skill)
                labeled("Agent tự đọc", agents.isEmpty ? "không có (chỉ agent trong app)" : agents.map(\.title).joined(separator: ", "))
                labeled("Agent trong app", skill.modelInvocable ? "tự dùng khi yêu cầu khớp, hoặc gõ \(skill.slash)" : "chỉ khi gõ \(skill.slash)")
                if !notice.isEmpty { Text(notice).font(.footnote).foregroundColor(.secondary) }
            }
            Section(skill.isCommand ? "Nội dung lệnh" : "SKILL.md") {
                if editable {
                    TextEditor(text: $text)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 280)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } else {
                    Text(skill.body).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                }
            }
            if editable {
                Section {
                    if skill.scope == .project, let projectRoot, !skill.isCommand {
                        Button {
                            Task {
                                do {
                                    try await library.copyToGlobal(skill, projectRoot: projectRoot)
                                    notice = "Đã chép vào thư viện dùng chung."
                                } catch {
                                    notice = error.localizedDescription
                                }
                            }
                        } label: {
                            Label("Dùng cho mọi dự án", systemImage: "square.and.arrow.down.on.square")
                        }
                    }
                    Button(role: .destructive) { confirmDelete = true } label: {
                        Label("Xoá skill", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle(skill.slash)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // `if` around a ToolbarItem needs iOS 16; inside its content it works on iOS 15.
            ToolbarItem(placement: .confirmationAction) {
                if editable && text != loaded {
                    Button("Lưu", action: save)
                }
            }
        }
        .confirmationDialog("Xoá \(skill.slash)?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Xoá thư mục skill và liên kết", role: .destructive, action: delete)
            Button("Huỷ", role: .cancel) {}
        } message: {
            Text(skill.isCommand ? skill.path.lastPathComponent : "Mọi agent sẽ không còn thấy skill này.")
        }
        .task {
            guard editable, loaded.isEmpty else { return }
            let url = skill.path
            let content = await Task.detached(priority: .userInitiated) { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }.value
            loaded = content
            text = content
        }
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.footnote).foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(value).font(.footnote).multilineTextAlignment(.trailing)
        }
    }

    private func save() {
        guard let root = projectRoot ?? library.projectRoot else { return }
        let content = text
        Task {
            do {
                try await library.update(skill, text: content, projectRoot: root)
                loaded = content
                notice = "Đã lưu (bản cũ: \(skill.path.lastPathComponent).bak)."
            } catch {
                notice = "Lưu lỗi: " + error.localizedDescription
            }
        }
    }

    private func delete() {
        guard let root = projectRoot ?? library.projectRoot else { return }
        Task {
            do {
                try await library.delete(skill, projectRoot: root)
                dismiss()
            } catch {
                notice = "Xoá lỗi: " + error.localizedDescription
            }
        }
    }
}
