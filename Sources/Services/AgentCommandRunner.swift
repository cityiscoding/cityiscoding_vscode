import Foundation
import UIKit

extension Notification.Name {
    /// userInfo: "command" (shell line), optional "cwd" (guest path). Opens a terminal tab that runs it.
    static let cityiscodingRunInTerminal = Notification.Name("cityiscoding.runInTerminal")
    /// Opens the rules and roles sheet of the agent panel.
    static let cityiscodingShowRules = Notification.Name("cityiscoding.showRules")
    /// Opens the skill manager (every skill, every agent) of the agent panel.
    static let cityiscodingShowSkills = Notification.Name("cityiscoding.showSkills")
}

/// Everything a slash command may act on.
@MainActor
struct AgentCommandContext {
    let aiService: AIAgentService
    let workspace: WorkspaceManager
    let claude: ClaudeCodeSSHService
    let claudeHost: (any ClaudeShellHost)?
    let claudeActive: Bool
    let tr: (String, String) -> String
    let openClaudeAccount: (() -> Void)?

    /// Notes go to the chat that is on screen (Claude Code's or the API agent's).
    func note(_ text: String) {
        if claudeActive { claude.postNote(text) } else { aiService.postNote(text) }
    }
}

enum AgentCommandOutcome {
    /// Done (a note was posted in the chat).
    case handled
    /// Send this text to the active agent instead of what was typed.
    case send(String)
    /// Put this text back into the composer.
    case insert(String)
}

/// Runs the `/` commands of the agent chat (see `AgentCommandCatalog`). Returns nil for text that should simply be
/// sent (skills, Claude Code pass-through commands, unknown commands).
@MainActor
enum AgentCommandRunner {
    static func run(_ raw: String, ctx: AgentCommandContext) async -> AgentCommandOutcome? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/"), !text.hasPrefix("//") else { return nil }
        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
        let aliases = ["/reset": "/clear", "/new": "/clear", "/quit": "/exit", "/bg": "/background", "/settings": "/config",
                       "/allowed-tools": "/permissions", "/checkup": "/doctor", "/continue": "/resume", "/rc": "/remote-control",
                       "/checkpoint": "/rewind", "/undo": "/rewind", "/app": "/desktop", "/update": "/restart", "/share": "/bug"]
        let typed = parts[0].lowercased()
        let name = aliases[typed] ?? typed
        let args = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let service = ctx.aiService
        let library = AgentSkillLibrary.shared
        if let root = service.projectRootProvider?() { await library.reload(projectRoot: root) }

        let agent: AgentCommandCatalog.Agent = ctx.claudeActive
            ? .claudeCode
            : .api(format: service.activeProfile?.format ?? .openAICompatible, baseURL: service.activeProfile?.baseURL ?? "",
                   model: service.activeProfile?.resolvedModelID ?? "")
        let catalog = AgentCommandCatalog.commands(for: agent, skills: service.allSkills, library: library.skills, tr: ctx.tr)
        guard let command = catalog.first(where: { $0.name == name }) else { return nil }

        switch command.action {
        case .skill:
            return nil
        case .claudePassThrough:
            // Skills Claude Code cannot see itself (Cityiscoding / global folders) are expanded into the prompt.
            if let skill = library.skill(named: name), !skill.path.path.contains("/.claude/") {
                let body = skill.isCommand ? AgentSkillLibrary.expand(command: skill, arguments: args) : skill.body
                return .send("Follow this skill (\(skill.slash), \(skill.source)):\n\(body)" + (args.isEmpty || skill.isCommand ? "" : "\n\nTask: \(args)"))
            }
            return nil
        case .claudeTerminal:
            let line = "claude " + SSHWorkspaceService.shellQuote(text)
            NotificationCenter.default.post(name: .cityiscodingRunInTerminal, object: nil, userInfo: ["command": line])
            ctx.note(ctx.tr("\(name) chỉ dùng được trong giao diện tương tác của Claude Code: đã mở tab terminal chạy `\(line)`.",
                                    "\(name) only works in Claude Code's interactive UI: opened a terminal tab running `\(line)`."))
            return .handled
        case .provider(let option):
            return provider(option: option, name: name, args: args, ctx: ctx)
        case .app(let id):
            return await app(id, name: name, args: args, ctx: ctx, catalog: catalog)
        }
    }

    // MARK: - Provider options

    private static func provider(option: String, name: String, args: String, ctx: AgentCommandContext) -> AgentCommandOutcome {
        let service = ctx.aiService
        guard let profile = service.activeProfile else { return .handled }
        let allowed = AgentCommandCatalog.values(for: option, format: profile.format)
        let value = args.lowercased().split(separator: " ").first.map(String.init) ?? ""
        let current = service.options(for: profile.id)
        let currentValue: String? = option == "effort" ? current.effort : (option == "thinking" ? current.thinking : current.verbosity)
        if value.isEmpty {
            ctx.note("\(name): \(currentValue ?? "auto") — " + ctx.tr("chọn", "choose") + ": " + (allowed + ["auto"]).joined(separator: " | "))
            return .handled
        }
        guard allowed.contains(value) || value == "auto" else {
            ctx.note(ctx.tr("Giá trị không hợp lệ cho \(name): \(value). Dùng: ", "Invalid value for \(name): \(value). Use: ") + (allowed + ["auto"]).joined(separator: " | "))
            return .handled
        }
        service.setOption(option, value: value)
        let summary = service.options(for: profile.id).summary
        ctx.note("\(profile.name): " + (summary.isEmpty ? ctx.tr("mặc định của model", "model defaults") : summary))
        return .handled
    }

    // MARK: - App commands

    private static func app(_ id: String, name: String, args: String, ctx: AgentCommandContext, catalog: [AgentCommand]) async -> AgentCommandOutcome? {
        let service = ctx.aiService
        let claude = ctx.claude
        let tr = ctx.tr
        let root = service.projectRootProvider?() ?? ctx.workspace.rootURL
        switch id {
        case "help":
            let grouped = Dictionary(grouping: catalog, by: \.group)
            let text = grouped.keys.sorted().map { group in
                "**\(group)**: " + grouped[group]!.prefix(60).map(\.name).joined(separator: " ")
            }.joined(separator: "\n")
            ctx.note(tr("Gõ / để chọn lệnh (▲▼ rồi ↵). @file, @chat:<phiên> để gắn ngữ cảnh.\n", "Type / to pick a command (▲▼ then ↵). @file, @chat:<chat> attach context.\n") + text)
            return .handled
        case "clear":
            if ctx.claudeActive {
                claude.newConversation()
            } else {
                // A new chat; the old one stays loadable with @chat:.
                let previous = service.activeSessionSlug
                service.createNewSession()
                if !previous.isEmpty { ctx.note(tr("Phiên cũ vẫn còn: gõ @chat:\(previous) để đưa lại vào ngữ cảnh.", "The previous chat is kept: type @chat:\(previous) to bring it back.")) }
            }
            return .handled
        case "compact":
            await service.compactConversation(focus: args)
            return .handled
        case "model":
            guard let profile = service.activeProfile else { return .handled }
            if args.isEmpty {
                let models = profile.cachedModels.prefix(40).map(\.id).joined(separator: ", ")
                ctx.note("\(profile.name): \(profile.resolvedModelID)\n" + tr("Có: ", "Available: ") + (models.isEmpty ? "—" : models))
            } else {
                service.setModel(args)
                ctx.note(tr("Đã chuyển sang model ", "Switched to model ") + args + tr(" (ngữ cảnh và nhật ký công việc của phiên được giữ nguyên).", " (the chat's context and work log carry over)."))
            }
            return .handled
        case "claude-model":
            if args.isEmpty {
                ctx.note("Claude Code model: " + (claude.model.isEmpty ? "default" : claude.model) + " — default | sonnet | opus | haiku | <model id>")
            } else {
                claude.model = args == "default" ? "" : args
                ctx.note("Claude Code model → " + args)
            }
            return .handled
        case "plan":
            if ctx.claudeActive {
                claude.permissionMode = claude.permissionMode == .plan ? (claude.isVM ? .full : .acceptEdits) : .plan
                ctx.note("Claude Code: " + claude.permissionMode.title)
            } else {
                service.planMode.toggle()
                ctx.note(service.planMode
                    ? tr("Chế độ lập kế hoạch: BẬT — model chỉ đề xuất kế hoạch, không sửa file. Gõ /plan để tắt.", "Plan mode ON — the model only proposes a plan. Type /plan to turn it off.")
                    : tr("Chế độ lập kế hoạch: TẮT.", "Plan mode OFF."))
            }
            return .handled
        case "permissions":
            let lowered = args.lowercased()
            if lowered.hasPrefix("shell") { claude.allowShell = lowered.hasSuffix("on") }
            if lowered == "full" || lowered == "all" { claude.permissionMode = .full }
            if lowered == "edits" { claude.permissionMode = .acceptEdits }
            ctx.note("Claude Code: \(claude.permissionMode.title) · shell \(claude.allowShell ? "on" : "off") — /plan, /permissions shell on|off")
            return .handled
        case "context":
            let chars = service.lastRequestChars
            let library = AgentSkillLibrary.shared.skills.count
            let map = ProjectMapService.shared.fileCount
            ctx.note(tr("Lần gửi gần nhất: system ≈ \(chars.system / 4) token, lịch sử ≈ \(chars.history / 4) token (ước tính 4 ký tự/token). Skill: \(library), bản đồ dự án: \(map) file, chế độ kế hoạch: \(service.planMode ? "bật" : "tắt").",
                                "Last request: system ≈ \(chars.system / 4) tokens, history ≈ \(chars.history / 4) tokens (4 chars/token estimate). Skills: \(library), project map: \(map) files, plan mode: \(service.planMode ? "on" : "off")."))
            return .handled
        case "cost":
            ctx.note(tr("Phiên này đã gửi ≈ \(service.sessionCharsSent / 4) token đầu vào (ước tính; giá thật xem ở nhà cung cấp).", "This session sent ≈ \(service.sessionCharsSent / 4) input tokens (estimate; see your provider for real cost)."))
            return .handled
        case "claude-cost":
            ctx.note("Claude Code: " + (claude.runNote.isEmpty ? tr("chưa có số liệu (chạy một yêu cầu trước).", "no data yet.") : claude.runNote))
            return .handled
        case "rules":
            let rules = AgentRuleLibrary.shared
            await rules.reload(projectRoot: root, force: true)
            let lines = rules.rules.map { rule -> String in
                let kind: String
                switch rule.mode {
                case .always: kind = tr("luôn áp dụng", "always")
                case .globs: kind = tr("khi đụng ", "for ") + rule.globs.joined(separator: ", ")
                case .onDemand: kind = tr("khi liên quan", "when relevant")
                case .manual: kind = tr("gõ @rule:\(rule.name)", "type @rule:\(rule.name)")
                }
                return (rules.isEnabled(rule) ? "☑ " : "☐ ") + rule.source + " — " + kind
            }
            ctx.note(lines.isEmpty
                ? tr("Chưa có quy tắc nào. Thêm trong bảng Quy tắc, hoặc đặt CLAUDE.md / AGENTS.md / .cursor/rules vào dự án.",
                     "No rules yet. Add one in the Rules sheet, or put CLAUDE.md / AGENTS.md / .cursor/rules in the project.")
                : lines.joined(separator: "\n"))
            NotificationCenter.default.post(name: .cityiscodingShowRules, object: nil)
            return .handled
        case "role":
            let rules = AgentRuleLibrary.shared
            await rules.reload(projectRoot: root, force: true)
            if args.isEmpty {
                ctx.note(tr("Vai trò đang dùng: ", "Current role: ") + (service.roleName ?? tr("không", "none")) + "\n"
                    + rules.allRoles.map { "/role \($0.name) — \($0.summary)" }.joined(separator: "\n") + "\n/role off")
            } else if ["off", "none", "tat", "tắt"].contains(args.lowercased()) {
                service.setRole(nil)
                ctx.note(tr("Đã bỏ vai trò.", "Role cleared."))
            } else if let role = rules.role(named: args) {
                service.setRole(role.name)
                ctx.note(tr("Vai trò: \(role.name). Mọi model trong chat này sẽ theo.", "Role: \(role.name). Every model in this chat follows it."))
            } else {
                ctx.note(tr("Không có vai trò “\(args)”. Gõ /role để xem danh sách.", "No role “\(args)”. Type /role for the list."))
            }
            return .handled
        case "memory":
            let file = ctx.claudeActive ? root.appendingPathComponent("CLAUDE.md") : AgentMemoryStore.memoryURL(root: root)
            if !FileManager.default.fileExists(atPath: file.path) {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let starter = ctx.claudeActive
                    ? "# CLAUDE.md\n\nGhi chú cho Claude Code về dự án này.\n"
                    : "# Agent memory (Cityiscoding)\n\nGhi chú lâu dài cho dự án này; mọi model agent đều đọc file này.\n\n"
                try? starter.write(to: file, atomically: true, encoding: .utf8)
            }
            ctx.workspace.openFile(at: file)
            return .handled
        case "remember":
            guard !args.isEmpty else {
                ctx.note(tr("Dùng: /remember <ghi chú>", "Usage: /remember <note>"))
                return .handled
            }
            let model = ctx.claudeActive ? "claude-code" : (service.activeProfile?.resolvedModelID ?? "")
            let ok = AgentMemoryStore.remember(args, root: root, model: model)
            ctx.note(ok ? tr("Đã ghi vào .cityiscoding/agent-memory.md.", "Saved to .cityiscoding/agent-memory.md.") : tr("Không ghi được bộ nhớ dự án.", "Could not write project memory."))
            return .handled
        case "init":
            return .send("""
            /init — Analyse this project (use the project map, @git and the files you need) and write the project memory file `.cityiscoding/agent-memory.md` with <file_edit>: what the project is, how to build / run / test it (exact commands), the folder layout and key modules, conventions, and gotchas. Keep it under 120 lines. If the file exists, update it instead of replacing useful notes.
            """)
        case "review":
            return .send("Review the current uncommitted changes (@git) \(args.isEmpty ? "" : "focusing on \(args) ")for correctness bugs, regressions and missing edge cases. List findings by severity with file:line and a concrete fix; do not rewrite files unless asked.")
        case "security-review":
            return .send("Do a security review of the current changes (@git) and the code they touch: injection, path traversal, secrets in code/logs, unsafe deserialization, auth/permission mistakes, insecure network use. List real findings by severity with file:line and the fix; say clearly if nothing was found.")
        case "resume":
            let others = service.sessions.filter { $0.id != service.activeSessionID }.prefix(12)
            guard !others.isEmpty else {
                ctx.note(tr("Chưa có phiên cũ.", "No older chats."))
                return .handled
            }
            ctx.note(tr("Gõ @chat:<tên> để đưa phiên cũ vào ngữ cảnh:\n", "Type @chat:<name> to bring an old chat into context:\n")
                             + others.map { "@chat:" + AgentMemoryStore.slug($0.title) + " — " + $0.title }.joined(separator: "\n"))
            return .insert("@chat:")
        case "export":
            UIPasteboard.general.string = ctx.claudeActive
                ? claude.messages.map { "\($0.role): \($0.text)" }.joined(separator: "\n\n")
                : service.exportMarkdown()
            ctx.note(tr("Đã sao chép cuộc trò chuyện.", "Conversation copied."))
            return .handled
        case "copy":
            let last = ctx.claudeActive
                ? claude.messages.last { $0.role == .assistant }?.text
                : service.messages.last { $0.role == .assistant }?.text
            UIPasteboard.general.string = AgentTimeline.stripToolTags(last ?? "")
            ctx.note(last == nil ? tr("Chưa có câu trả lời.", "No answer yet.") : tr("Đã sao chép câu trả lời cuối.", "Last answer copied."))
            return .handled
        case "skills":
            let library = AgentSkillLibrary.shared.skills
            let text = library.isEmpty
                ? tr("Chưa có SKILL.md. Dùng /find-skills, /autoskills, /learn, hoặc thêm thư mục .claude/skills/<tên>/SKILL.md, Tệp › Cityiscoding › root › .cityiscoding › skills.", "No SKILL.md yet. Use /find-skills, /autoskills, /learn, or add .claude/skills/<name>/SKILL.md or Files › Cityiscoding › root › .cityiscoding › skills.")
                : library.map { "/\($0.name) (\($0.source)) — \($0.description.prefix(90))" }.joined(separator: "\n")
            let shared = AgentSkillLibrary.shared
            var lines: [String] = [text]
            if !shared.stack.isEmpty {
                lines.append(tr("Stack dự án: ", "Project stack: ") + shared.stack.joined(separator: ", "))
            }
            if !shared.suggestions.isEmpty {
                let specs: [String] = shared.suggestions.map { "/add-skill \($0.spec) (\($0.installs))" }
                lines.append(tr("Gợi ý cho stack: ", "Suggested for the stack: ") + specs.joined(separator: ", "))
            }
            let autoUse: String = shared.autoUse ? "on" : "off"
            let autoInstall: String = shared.autoInstall ? "on" : "off"
            lines.append(tr("Tự dùng skill phù hợp: ", "Auto-use matching skills: ") + autoUse)
            lines.append(tr("Tự cài skill chính thức cho stack: ", "Auto-install official stack skills: ") + autoInstall)
            lines.append(tr("Thêm skill: /find-skills <từ khoá>, /add-skill owner/repo@skill, /autoskills, /learn", "Add skills: /find-skills <keywords>, /add-skill owner/repo@skill, /autoskills, /learn"))
            if !shared.bridgeNote.isEmpty { lines.append(shared.bridgeNote) }
            ctx.note(lines.joined(separator: "\n"))
            NotificationCenter.default.post(name: .cityiscodingShowSkills, object: nil)
            return .handled
        case "learn":
            let global = args.contains("--global")
            let focus = args.replacingOccurrences(of: "--global", with: "").trimmingCharacters(in: .whitespaces)
            ctx.note(tr("Đang rút skill từ phiên này…", "Distilling a skill from this chat…"))
            let transcript = ctx.claudeActive ? AgentMemoryStore.claudeDigest(claude.messages, maxLines: 200) : nil
            ctx.note(await service.learnSkill(focus: focus, global: global, transcript: transcript))
            return .handled
        case "autoskills":
            ctx.note(tr("Đang chạy npx autoskills trong máy ảo (phát hiện stack, cài skill vào .claude/skills)…", "Running npx autoskills in the VM (detects the stack, installs skills into .claude/skills)…"))
            let output = await AgentSkillLibrary.shared.runAutoskills(projectGuestPath: AlpineRuntimeService.shared.guestPath(for: root))
            await AgentSkillLibrary.shared.reload(projectRoot: root, force: true)
            ctx.note(String(output.suffix(1500)) + "\n" + tr("Skill hiện có: \(AgentSkillLibrary.shared.skills.count)", "Skills now: \(AgentSkillLibrary.shared.skills.count)"))
            return .handled
        case "find-skills":
            guard !args.isEmpty else {
                ctx.note(tr("Dùng: /find-skills <từ khoá>, ví dụ /find-skills swiftui performance", "Usage: /find-skills <keywords>, e.g. /find-skills swiftui performance"))
                return .handled
            }
            ctx.note(tr("Đang tìm \"\(args)\" trên skills.sh…", "Searching skills.sh for \"\(args)\"…"))
            do {
                let hits = try await AgentSkillLibrary.shared.findSkills(args)
                guard !hits.isEmpty else {
                    ctx.note(tr("Không có skill nào cho \"\(args)\". Thử từ khoá khác, hoặc /learn sau khi làm xong để tự tạo skill.",
                                "No skill for \"\(args)\". Try other keywords, or /learn after the task to write your own."))
                    return .handled
                }
                let lines = hits.prefix(10).map { hit in
                    // find-skills: be careful with skills few people use.
                    let caution = hit.installs < 100 ? tr(" · ít người dùng", " · few installs") : ""
                    return "/add-skill \(hit.spec)  — \(SkillRegistry.installsLabel(hit.installs)) installs\(caution)\n  \(hit.url)"
                }
                ctx.note(tr("Skill trên skills.sh (nhiều lượt cài, nguồn uy tín thì nên dùng hơn):\n", "Skills on skills.sh (prefer many installs and known sources):\n")
                         + lines.joined(separator: "\n"))
            } catch {
                ctx.note(tr("Không tìm được trên skills.sh: ", "skills.sh search failed: ") + error.localizedDescription)
            }
            return .handled
        case "add-skill":
            let global = args.contains("--global")
            let raw = args.replacingOccurrences(of: "--global", with: "").trimmingCharacters(in: .whitespaces)
            guard let spec = SkillRegistry.parseSpec(raw) else {
                ctx.note(tr("Dùng: /add-skill owner/repo@skill [--global] (tìm bằng /find-skills)", "Usage: /add-skill owner/repo@skill [--global] (find one with /find-skills)"))
                return .handled
            }
            ctx.note(tr("Đang tải skill \(spec.skill) từ github.com/\(spec.owner)/\(spec.repo)…", "Downloading skill \(spec.skill) from github.com/\(spec.owner)/\(spec.repo)…"))
            do {
                let skill = try await AgentSkillLibrary.shared.installSkill(spec, projectRoot: root, global: global)
                let place = global ? tr("thư mục skill chung (mọi agent trong máy ảo đều thấy)", "the global skill folder (every agent in the VM sees it)")
                    : tr(".agents/skills + .claude/skills (Claude Code, Codex, Copilot, Cursor đều thấy)", ".agents/skills + .claude/skills (Claude Code, Codex, Copilot and Cursor see it)")
                ctx.note(tr("Đã cài /\(skill?.name ?? spec.skill) vào \(place). Model tự dùng khi yêu cầu khớp, hoặc gõ /\(skill?.name ?? spec.skill).",
                            "Installed /\(skill?.name ?? spec.skill) into \(place). Models use it when a request matches, or type /\(skill?.name ?? spec.skill)."))
            } catch {
                ctx.note(tr("Cài skill lỗi: ", "Skill install failed: ") + error.localizedDescription)
            }
            return .handled
        case "map":
            let map = ProjectMapService.shared
            await map.ensureFresh(root: root, force: true)
            let body = args.isEmpty ? map.overview(maxChars: 2500) : map.relevant(for: args, limit: 20, maxChars: 3000)
            ctx.note(tr("Bản đồ dự án (\(map.fileCount) file, .cityiscoding/PROJECT_MAP.md):\n", "Project map (\(map.fileCount) files, .cityiscoding/PROJECT_MAP.md):\n") + (body.isEmpty ? "—" : body))
            return .handled
        case "graphify":
            ctx.note(tr("Đang chạy graphify trong máy ảo (lần đầu cài graphifyy)…", "Running graphify in the VM (installs graphifyy the first time)…"))
            let output = await ProjectMapService.shared.runGraphify()
            ctx.note(String(output.suffix(1500)))
            return .handled
        case "status":
            if let profile = service.activeProfile {
                let options = service.options(for: profile.id).summary
                ctx.note("\(profile.name) · \(profile.resolvedModelID) · \(profile.format.displayName)"
                                 + (options.isEmpty ? "" : " · " + options) + (service.planMode ? " · plan" : ""))
            }
            return .handled
        case "claude-status":
            let account = claude.accountLabel.isEmpty ? "" : " · " + claude.accountLabel
            ctx.note("Claude Code\(account) · model \(claude.model.isEmpty ? "default" : claude.model) · \(claude.permissionMode.title) · shell \(claude.allowShell ? "on" : "off")")
            return .handled
        case "claude-login":
            if let open = ctx.openClaudeAccount { open() } else { ctx.note(tr("Mở Cấu hình AI › Claude để đăng nhập.", "Open AI settings › Claude to sign in.")) }
            return .handled
        case "claude-logout":
            if let host = ctx.claudeHost { await claude.logout(ssh: host) }
            ctx.note(tr("Đã đăng xuất Claude Code.", "Signed out of Claude Code."))
            return .handled
        default:
            return nil
        }
    }
}
