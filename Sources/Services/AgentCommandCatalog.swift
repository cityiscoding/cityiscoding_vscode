import Foundation

/// Request options a provider-specific slash command sets (`/effort`, `/think`, `/verbosity`), kept per provider
/// profile and applied by `AIProviderClient` in that provider's own wire format.
public struct AIRequestOptions: Codable, Equatable {
    /// low | medium | high | xhigh | max | minimal (provider-dependent)
    public var effort: String?
    /// on | off (nil = model default)
    public var thinking: String?
    /// low | medium | high (OpenAI)
    public var verbosity: String?

    public init(effort: String? = nil, thinking: String? = nil, verbosity: String? = nil) {
        self.effort = effort
        self.thinking = thinking
        self.verbosity = verbosity
    }

    public var isEmpty: Bool { effort == nil && thinking == nil && verbosity == nil }

    public var summary: String {
        [effort.map { "effort \($0)" }, thinking.map { "thinking \($0)" }, verbosity.map { "verbosity \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// One entry of the `/` menu in the agent chat.
public struct AgentCommand: Identifiable, Hashable {
    public enum Action: Hashable {
        /// Handled by Cityiscoding itself (works with every model).
        case app(String)
        /// Sent unchanged to Claude Code (`claude -p "/cmd args"`): built-in non-interactive commands, skills, custom commands.
        case claudePassThrough
        /// Interactive-only in Claude Code: opened in a terminal tab running `claude`.
        case claudeTerminal
        /// Provider request option (effort / thinking / verbosity).
        case provider(String)
        /// A prompt skill (built-in, custom, SKILL.md) or a project custom command.
        case skill
    }

    public let name: String
    public let hint: String
    public let summary: String
    public let group: String
    public let action: Action
    public var id: String { group + "|" + name }

    public init(_ name: String, _ hint: String = "", _ summary: String, group: String, action: Action) {
        self.name = name
        self.hint = hint
        self.summary = summary
        self.group = group
        self.action = action
    }
}

/// Everything the `/` menu can offer, depending on the active agent:
/// - Claude Code active → Claude Code's full built-in list (as its own CLI shows it), the project's / user's
///   skills and custom commands, plus Cityiscoding's own commands that work for every model;
/// - an API model → Cityiscoding's commands, the provider's own options (Anthropic effort + adaptive thinking,
///   OpenAI reasoning effort + verbosity, Gemini thinking…) and every skill.
public enum AgentCommandCatalog {
    public enum Agent: Equatable {
        case claudeCode
        case api(format: AIAPIFormat, baseURL: String, model: String)
    }

    // MARK: Claude Code built-ins

    /// Interactive-only commands (TUI pickers / settings screens / account flows): opened in a terminal tab.
    static let claudeInteractive: Set<String> = [
        "/add-dir", "/agents", "/auto-mode-setup", "/autocompact", "/background", "/bg", "/branch", "/chrome", "/cd",
        "/desktop", "/app", "/doctor", "/checkup", "/exit", "/quit", "/feedback", "/bug", "/share", "/focus", "/fork",
        "/hooks", "/ide", "/install-github-app", "/install-slack-app", "/keybindings", "/list-agents", "/mobile",
        "/permissions", "/allowed-tools", "/plugin", "/powerup", "/privacy-settings", "/rate-limit-options",
        "/release-notes", "/remote-control", "/rc", "/remote-env", "/restart", "/update", "/resume", "/continue",
        "/rewind", "/checkpoint", "/undo", "/sandbox", "/stats", "/statusline", "/stop", "/tasks", "/teleport",
        "/terminal-setup", "/theme", "/tui", "/upgrade", "/usage", "/usage-credits", "/voice", "/web-setup",
        "/workflows", "/config", "/settings", "/mcp", "/memory", "/output-style", "/vim", "/logout", "/login"
    ]

    /// (name, argument hint, summary) — Claude Code's built-in commands.
    static let claudeBuiltins: [(String, String, String)] = [
        ("/add-dir", "<path>", "Add a new working directory"),
        ("/advisor", "", "Ask the advisor model to review the approach"),
        ("/agents", "", "Manage agent configurations (subagents)"),
        ("/artifacts", "", "Publish and manage artifacts"),
        ("/auto-mode-setup", "", "Set up auto mode permissions"),
        ("/autocompact", "", "Configure automatic compaction"),
        ("/autofix-pr", "[pr]", "Fix CI failures and review comments on a PR"),
        ("/background", "", "Move the current task to the background (/bg)"),
        ("/batch", "<task>", "Split a large change into parallel batches"),
        ("/branch", "", "Branch the conversation"),
        ("/btw", "<question>", "Ask a side question without derailing the task"),
        ("/bug", "", "Report a bug (/share)"),
        ("/cd", "<dir>", "Change the working directory"),
        ("/chrome", "", "Claude in Chrome settings"),
        ("/claude-api", "", "Help building with the Claude API / SDK"),
        ("/clear", "", "Clear conversation history and free up context (/reset, /new)"),
        ("/code-review", "[target]", "Review the current diff or a PR (/review)"),
        ("/color", "<color>", "Set the prompt bar color for this session"),
        ("/compact", "[instructions]", "Clear history but keep a summary in context"),
        ("/config", "[key=value]", "Open or change settings (/settings)"),
        ("/context", "", "Visualize current context usage"),
        ("/copy", "", "Copy Claude's last response"),
        ("/cost", "", "Show the total cost and duration of the session"),
        ("/dataviz", "", "Charts and data visualization guidance"),
        ("/debug", "[issue]", "Debug this session / an issue"),
        ("/deep-research", "<topic>", "Multi-source research report"),
        ("/design", "", "Design guidance"),
        ("/desktop", "", "Continue in the desktop app (/app)"),
        ("/diff", "", "View uncommitted changes and per-turn diffs"),
        ("/doctor", "", "Diagnose the installation (/checkup)"),
        ("/effort", "<low|medium|high|xhigh|max>", "Set reasoning effort"),
        ("/exit", "", "Exit the REPL (/quit)"),
        ("/export", "[file]", "Export the conversation"),
        ("/fast", "[on|off]", "Toggle fast mode"),
        ("/feedback", "", "Send feedback"),
        ("/fewer-permission-prompts", "", "Allowlist common read-only commands"),
        ("/focus", "", "Focus mode"),
        ("/fork", "", "Fork the conversation"),
        ("/goal", "<goal>", "Work toward a goal until it is met"),
        ("/help", "", "Show help and available commands"),
        ("/hooks", "", "Manage hook configurations"),
        ("/ide", "", "Manage IDE integrations"),
        ("/import", "<file>", "Import settings / a conversation"),
        ("/init", "", "Initialize a new CLAUDE.md file with codebase documentation"),
        ("/insights", "", "Insights about your sessions"),
        ("/install-github-app", "", "Set up Claude GitHub Actions for a repository"),
        ("/install-slack-app", "", "Install the Claude Slack app"),
        ("/keybindings", "", "Customize keyboard shortcuts"),
        ("/list-agents", "", "List running agents"),
        ("/login", "", "Sign in with your Anthropic account"),
        ("/logout", "", "Sign out from your Anthropic account"),
        ("/loop", "[interval] <prompt>", "Run a prompt on a recurring interval"),
        ("/mcp", "", "Manage MCP servers"),
        ("/memory", "", "Edit Claude memory files"),
        ("/mobile", "", "Continue on the mobile app"),
        ("/model", "[model]", "Set the AI model for Claude Code"),
        ("/output-style", "[style]", "Set the output style"),
        ("/permissions", "", "Manage allow & deny tool permission rules (/allowed-tools)"),
        ("/plan", "", "Enter plan mode (read-only, propose a plan)"),
        ("/plugin", "", "Manage plugins"),
        ("/powerup", "", "Feature tips"),
        ("/privacy-settings", "", "View and update privacy settings"),
        ("/rate-limit-options", "", "Options when rate limited"),
        ("/recap", "", "Recap of the session so far"),
        ("/release-notes", "", "View release notes"),
        ("/reload-plugins", "", "Reload plugins"),
        ("/reload-skills", "", "Reload skills"),
        ("/remote-control", "", "Control this session from another device (/rc)"),
        ("/remote-env", "", "Configure the remote environment"),
        ("/rename", "<name>", "Rename the session"),
        ("/restart", "", "Update and restart Claude Code (/update)"),
        ("/resume", "[session]", "Resume a conversation (/continue)"),
        ("/rewind", "", "Restore the code / conversation to a checkpoint (/checkpoint, /undo)"),
        ("/run", "<command>", "Run a command"),
        ("/sandbox", "", "Configure the sandbox"),
        ("/schedule", "<when> <task>", "Schedule a cloud agent"),
        ("/security-review", "", "Complete a security review of the pending changes"),
        ("/simplify", "", "Review changed code for reuse and simplification"),
        ("/skill-doctor", "", "Check skills for problems"),
        ("/skills", "", "List available skills"),
        ("/slides", "", "Make a slide deck"),
        ("/stats", "", "Usage statistics"),
        ("/status", "", "Show version, model, account, API connectivity and tool statuses"),
        ("/statusline", "", "Set up the status line"),
        ("/stop", "", "Stop background work"),
        ("/subtask", "<task>", "Run a sub-task"),
        ("/tasks", "", "List and manage background tasks"),
        ("/team-onboarding", "", "Onboarding guide for the team"),
        ("/teleport", "", "Move a web session here"),
        ("/terminal-setup", "", "Install the Shift+Enter key binding"),
        ("/theme", "", "Change the theme"),
        ("/tui", "", "Terminal UI options"),
        ("/ultrareview", "", "Deep multi-agent cloud review"),
        ("/update-config", "", "Configure the harness via settings.json"),
        ("/upgrade", "", "Upgrade your plan"),
        ("/usage", "", "Show plan usage limits"),
        ("/usage-credits", "", "Usage credits"),
        ("/verify", "", "Verify the change works"),
        ("/vim", "", "Toggle vim editing mode"),
        ("/voice", "", "Voice input"),
        ("/web-setup", "", "Set up Claude Code on the web"),
        ("/workflows", "", "Manage workflows")
    ]

    /// Claude commands Cityiscoding answers itself (they control the app's Claude Code session).
    static let claudeAppHandled: [String: String] = [
        "/clear": "clear", "/reset": "clear", "/new": "clear", "/model": "claude-model", "/plan": "plan",
        "/login": "claude-login", "/logout": "claude-logout", "/cost": "claude-cost", "/copy": "copy",
        "/export": "export", "/help": "help", "/memory": "memory", "/status": "claude-status", "/permissions": "permissions"
    ]

    // MARK: Cityiscoding commands (every model)

    static func appCommands(_ tr: (String, String) -> String) -> [AgentCommand] {
        let g = "Cityiscoding"
        return [
            AgentCommand("/help", "", tr("Danh sách lệnh và cách dùng", "Commands and how to use them"), group: g, action: .app("help")),
            AgentCommand("/clear", "", tr("Phiên mới, xoá ngữ cảnh (/new, /reset)", "New session, clear context (/new, /reset)"), group: g, action: .app("clear")),
            AgentCommand("/compact", "[trọng tâm]", tr("Model tóm tắt phần đã trao đổi để giải phóng ngữ cảnh", "Summarize the chat so far to free context"), group: g, action: .app("compact")),
            AgentCommand("/model", "[model]", tr("Đổi model của nhà cung cấp đang dùng", "Switch the active provider's model"), group: g, action: .app("model")),
            AgentCommand("/plan", "", tr("Bật/tắt chế độ lập kế hoạch (không sửa file)", "Toggle plan mode (no file edits)"), group: g, action: .app("plan")),
            AgentCommand("/context", "", tr("Xem ngữ cảnh gửi cho model (ước tính token)", "Show the context sent to the model (token estimate)"), group: g, action: .app("context")),
            AgentCommand("/cost", "", tr("Ước tính token của phiên", "Estimate this session's tokens"), group: g, action: .app("cost")),
            AgentCommand("/memory", "", tr("Mở bộ nhớ dự án .cityiscoding/agent-memory.md", "Open project memory .cityiscoding/agent-memory.md"), group: g, action: .app("memory")),
            AgentCommand("/remember", "<ghi chú>", tr("Lưu ghi chú lâu dài cho mọi model", "Save a durable note for every model"), group: g, action: .app("remember")),
            AgentCommand("/init", "", tr("Phân tích dự án, viết bộ nhớ dự án", "Analyse the project, write project memory"), group: g, action: .app("init")),
            AgentCommand("/review", "[phạm vi]", tr("Review thay đổi hiện tại (@git)", "Review current changes (@git)"), group: g, action: .app("review")),
            AgentCommand("/security-review", "", tr("Review bảo mật các thay đổi", "Security review of the changes"), group: g, action: .app("security-review")),
            AgentCommand("/resume", "", tr("Chèn phiên chat cũ vào ngữ cảnh (@chat:)", "Bring an old chat into context (@chat:)"), group: g, action: .app("resume")),
            AgentCommand("/export", "", tr("Sao chép cuộc trò chuyện (Markdown)", "Copy the conversation (Markdown)"), group: g, action: .app("export")),
            AgentCommand("/copy", "", tr("Sao chép câu trả lời cuối", "Copy the last answer"), group: g, action: .app("copy")),
            AgentCommand("/skills", "", tr("Thư viện skill (SKILL.md) đang có", "Skill library (SKILL.md)"), group: g, action: .app("skills")),
            AgentCommand("/learn", "[chủ đề]", tr("Rút một skill dùng lại được từ phiên này", "Distil a reusable skill from this chat"), group: g, action: .app("learn")),
            AgentCommand("/autoskills", "", tr("Cài skill phù hợp stack dự án (npx autoskills)", "Install skills for the project's stack (npx autoskills)"), group: g, action: .app("autoskills")),
            AgentCommand("/find-skills", "<từ khoá>", tr("Tìm skill trên skills.sh (như npx skills find)", "Search skills.sh for skills (like npx skills find)"), group: g, action: .app("find-skills")),
            AgentCommand("/add-skill", "<owner/repo@skill> [--global]", tr("Cài skill từ GitHub vào .claude/skills (như npx skills add)", "Install a skill from GitHub into .claude/skills (like npx skills add)"), group: g, action: .app("add-skill")),
            AgentCommand("/map", "[tìm]", tr("Bản đồ dự án / tìm file liên quan", "Project map / find related files"), group: g, action: .app("map")),
            AgentCommand("/graphify", "", tr("Dựng đồ thị tri thức dự án (graphify, máy ảo)", "Build the project knowledge graph (graphify, VM)"), group: g, action: .app("graphify")),
            AgentCommand("/status", "", tr("Model, nhà cung cấp, tuỳ chọn đang dùng", "Model, provider and options in use"), group: g, action: .app("status")),
            AgentCommand("/rules", "", tr("Quy tắc đang áp dụng (CLAUDE.md, .cursor/rules…), bật/tắt, thêm", "Rules in use (CLAUDE.md, .cursor/rules…): toggle, add"), group: g, action: .app("rules")),
            AgentCommand("/role", "[tên|off]", tr("Chọn vai trò cho mọi model trong chat này", "Pick the role every model plays in this chat"), group: g, action: .app("role"))
        ]
    }

    /// The provider's own request options.
    static func providerCommands(format: AIAPIFormat, baseURL: String, model: String, _ tr: (String, String) -> String) -> [AgentCommand] {
        let lower = model.lowercased()
        switch format {
        case .anthropic:
            let g = "Anthropic"
            var list = [AgentCommand("/effort", "<low|medium|high|xhigh|max|auto>", tr("Mức nỗ lực suy luận (output_config.effort)", "Reasoning effort (output_config.effort)"), group: g, action: .provider("effort"))]
            list.append(AgentCommand("/think", "<on|off|auto>", tr("Suy nghĩ mở rộng (adaptive thinking)", "Extended / adaptive thinking"), group: g, action: .provider("thinking")))
            return list
        case .openAICompatible, .openAIResponses:
            let g = baseURL.contains("openrouter") ? "OpenRouter" : (baseURL.contains("x.ai") ? "xAI" : (baseURL.contains("deepseek") ? "DeepSeek" : "OpenAI"))
            var list = [AgentCommand("/effort", "<minimal|low|medium|high|xhigh|auto>", tr("Mức suy luận (reasoning effort)", "Reasoning effort"), group: g, action: .provider("effort"))]
            if g == "OpenAI" || lower.contains("gpt-5") {
                list.append(AgentCommand("/verbosity", "<low|medium|high|auto>", tr("Độ dài câu trả lời (verbosity)", "Answer length (verbosity)"), group: g, action: .provider("verbosity")))
            }
            return list
        case .gemini:
            return [AgentCommand("/think", "<off|low|medium|high|auto>", tr("Ngân sách suy nghĩ (thinkingConfig)", "Thinking budget (thinkingConfig)"), group: "Gemini", action: .provider("thinking"))]
        default:
            return []
        }
    }

    // MARK: Building the menu

    public static func commands(for agent: Agent, skills: [AgentSkill], library: [LibrarySkill],
                                tr: (String, String) -> String) -> [AgentCommand] {
        var list: [AgentCommand] = []
        switch agent {
        case .claudeCode:
            for (name, hint, summary) in claudeBuiltins {
                let action: AgentCommand.Action
                if let app = claudeAppHandled[name] {
                    action = .app(app)
                } else if claudeInteractive.contains(name) {
                    action = .claudeTerminal
                } else {
                    action = .claudePassThrough
                }
                let label = claudeInteractive.contains(name) && claudeAppHandled[name] == nil ? summary + " · terminal" : summary
                list.append(AgentCommand(name, hint, label, group: "Claude Code", action: action))
            }
            for skill in library {
                list.append(AgentCommand(skill.slash, skill.isCommand ? "[args]" : "", skill.description,
                                         group: skill.isCommand ? "Commands · \(skill.source)" : "Skills · \(skill.source)",
                                         action: .claudePassThrough))
            }
            let taken = Set(list.map(\.name))
            for command in appCommands(tr) where !taken.contains(command.name) {
                list.append(command)
            }
        case .api(let format, let baseURL, let model):
            list += appCommands(tr)
            list += providerCommands(format: format, baseURL: baseURL, model: model, tr)
            for skill in library {
                list.append(AgentCommand(skill.slash, skill.isCommand ? "[args]" : "", skill.description,
                                         group: skill.isCommand ? "Commands · \(skill.source)" : "Skills · \(skill.source)",
                                         action: .skill))
            }
        }
        let taken = Set(list.map(\.name))
        for skill in skills where !taken.contains(skill.slashCommand) {
            list.append(AgentCommand(skill.slashCommand, "", skill.title + " — " + skill.summary, group: "Skills", action: .skill))
        }
        return list
    }

    /// Ranked for what the user typed after `/` (prefix first, then substring of name / summary).
    public static func filter(_ commands: [AgentCommand], query: String) -> [AgentCommand] {
        let q = query.lowercased()
        guard !q.isEmpty else { return commands }
        let prefix = commands.filter { $0.name.dropFirst().lowercased().hasPrefix(q) }
        let contains = commands.filter { command in
            !command.name.dropFirst().lowercased().hasPrefix(q)
                && (command.name.lowercased().contains(q) || command.summary.lowercased().contains(q))
        }
        return prefix + contains
    }

    /// Values accepted by a provider option command.
    static func values(for option: String, format: AIAPIFormat) -> [String] {
        switch (option, format) {
        case ("effort", .anthropic): return ["low", "medium", "high", "xhigh", "max"]
        case ("effort", _): return ["minimal", "low", "medium", "high", "xhigh"]
        case ("thinking", .gemini): return ["off", "low", "medium", "high"]
        case ("thinking", _): return ["on", "off"]
        case ("verbosity", _): return ["low", "medium", "high"]
        default: return []
        }
    }
}
