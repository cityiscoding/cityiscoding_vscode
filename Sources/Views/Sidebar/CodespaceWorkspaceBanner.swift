import SwiftUI

/// Shown above the file tree while the open project is a codespace's copy: its sync state, Reload, the codespace's
/// terminal tabs (and a new one), and files changed on both sides. While shown, the copy is checked periodically.
struct CodespaceWorkspaceBanner: View {
    @ObservedObject var preferences: EditorPreferences
    let palette: IDEColorPalette
    /// Called after a terminal tab is shown (the drawer closes when it covers the editor).
    let onShowTerminal: () -> Void

    @ObservedObject private var service = CodespaceWorkspaceService.shared
    @ObservedObject private var codespaces = CodespacesService.shared
    @ObservedObject private var terminals = AlpineTerminalManager.shared

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            if let name = service.opening {
                progressRow(name)
            } else if let failure = service.openFailure {
                failureRow(failure)
            }
            if let binding = service.active {
                content(binding)
                    .task(id: binding.name) {
                        // Periodic checks while the Explorer shows the project (the service spaces them out).
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: UInt64(min(service.interval, 30) * 1_000_000_000))
                            if Task.isCancelled { break }
                            await service.syncIfDue()
                        }
                    }
            }
        }
    }

    private func progressRow(_ name: String) -> some View {
        let display = codespaces.codespaces.first { $0.name == name }?.displayName ?? name
        var step = ""
        if case .working(let text) = service.phase { step = text }
        return HStack(spacing: 7) {
            ProgressView().scaleEffect(0.75)
            VStack(alignment: .leading, spacing: 1) {
                Text(preferences.tr("Đang mở dự án codespace ", "Opening the codespace project ") + display)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color(hex: palette.foreground))
                    .lineLimit(1)
                if !step.isEmpty {
                    Text(step).font(.system(size: 10)).foregroundColor(Color(hex: palette.gutterForeground)).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color(hex: palette.currentLineBackground).opacity(0.7))
        .cornerRadius(7)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func failureRow(_ failure: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange).font(.system(size: 11))
            Text(failure)
                .font(.system(size: 10.5))
                .foregroundColor(Color(hex: palette.foreground))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { service.openFailure = nil } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .foregroundColor(Color(hex: palette.gutterForeground))
        }
        .padding(8)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(7)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private var codespaceNow: GitHubCodespace? {
        guard let name = service.active?.name else { return nil }
        return codespaces.codespaces.first { $0.name == name }
    }

    private var tint: Color {
        switch service.phase {
        case .failed: return .orange
        case .paused: return .gray
        default: return codespaceNow?.isRunning == false ? .gray : .green
        }
    }

    private var status: String {
        switch service.phase {
        case .working(let step): return step
        case .failed(let reason): return reason
        case .paused(let reason): return reason
        case .idle:
            if let last = service.lastSync {
                return preferences.tr("Đã đồng bộ lúc ", "Synced at ") + Self.time.string(from: last)
                    + preferences.tr(" · lưu là gửi lên codespace", " · saving sends to the codespace")
            }
            return preferences.tr("Bản sao trên iPhone của codespace", "iPhone copy of the codespace")
        }
    }

    @ViewBuilder
    private func content(_ binding: CodespaceWorkspaceService.Project) -> some View {
        let tabs = terminals.tabs(ofCodespace: binding.name)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 12))
                    .foregroundColor(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(binding.displayName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(Color(hex: palette.foreground))
                        .lineLimit(1)
                    Text(status)
                        .font(.system(size: 10))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if case .working = service.phase {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Button {
                        service.syncNow()
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 28, height: 28)
                    }
                    .accessibilityLabel(preferences.tr("Đồng bộ với codespace", "Sync with the codespace"))
                }
                terminalMenu(binding, tabs: tabs)
            }
            if case .paused = service.phase, let codespace = codespaceNow, codespace.canStart {
                Button {
                    Task {
                        if await codespaces.start(codespace) { service.syncNow() }
                    }
                } label: {
                    Label(preferences.tr("Bật lại codespace", "Start the codespace"), systemImage: "play.circle")
                        .font(.system(size: 11, weight: .semibold))
                }
                .disabled(codespaces.activity[codespace.name] != nil)
            }
            if !service.conflicts.isEmpty {
                conflictRow
            }
            if !service.note.isEmpty {
                Text(service.note)
                    .font(.system(size: 10))
                    .foregroundColor(Color(hex: palette.gutterForeground))
            }
        }
        .padding(8)
        .background(Color(hex: palette.currentLineBackground).opacity(0.7))
        .cornerRadius(7)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        .foregroundColor(Color(hex: palette.accent))
    }

    private func terminalMenu(_ binding: CodespaceWorkspaceService.Project, tabs: [AlpineTerminalSession]) -> some View {
        Menu {
            Section(preferences.tr("Terminal của codespace", "Codespace terminals")) {
                ForEach(tabs) { tab in
                    Button {
                        NotificationCenter.default.post(name: .cityiscodingShowTerminal, object: nil, userInfo: ["terminal": tab.id])
                        onShowTerminal()
                    } label: {
                        Label(tab.title, systemImage: "terminal")
                    }
                }
                Button {
                    if let codespace = codespaceNow {
                        Task { await codespaces.openTerminal(codespace) }
                        onShowTerminal()
                    } else {
                        Task {
                            await codespaces.refresh()
                            if let codespace = codespaceNow { await codespaces.openTerminal(codespace) }
                        }
                    }
                } label: {
                    Label(preferences.tr("Terminal mới", "New terminal"), systemImage: "plus")
                }
            }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "terminal")
                if !tabs.isEmpty {
                    Text("\(tabs.count)").font(.system(size: 10, weight: .bold))
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .frame(minWidth: 28, minHeight: 28)
        }
        .accessibilityLabel(preferences.tr("Terminal của codespace", "Codespace terminals"))
    }

    private var conflictRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(preferences.tr("Sửa ở cả hai nơi (đang giữ bản iPhone): ", "Changed on both sides (iPhone copy kept): ")
                 + service.conflicts.prefix(3).joined(separator: ", ")
                 + (service.conflicts.count > 3 ? " +\(service.conflicts.count - 3)" : ""))
                .font(.system(size: 10))
                .foregroundColor(.orange)
                .lineLimit(3)
            HStack(spacing: 12) {
                Button(preferences.tr("Gửi bản iPhone", "Send iPhone copy")) { service.resolveConflicts(keepLocal: true) }
                Button(preferences.tr("Lấy bản codespace", "Take codespace copy")) { service.resolveConflicts(keepLocal: false) }
            }
            .font(.system(size: 10.5, weight: .semibold))
            .buttonStyle(.borderless)
        }
    }
}
