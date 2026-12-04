import SwiftUI
import UIKit

public struct LocalDaemonManagerSheet: View {
    @ObservedObject private var jit = JITStatusService.shared
    @ObservedObject private var pip = AppPiPService.shared
    @ObservedObject var daemonService: LocalDaemonService
    @ObservedObject var workspace: WorkspaceManager
    @ObservedObject var preferences: EditorPreferences
    @Environment(\.dismiss) private var dismiss

    @State private var telegramTokenInput: String = ""
    @State private var revealToken: Bool = false
    @State private var selectedLogPID: Int? = nil
    @State private var copiedLogsPID: Int? = nil

    public init(
        daemonService: LocalDaemonService,
        workspace: WorkspaceManager,
        preferences: EditorPreferences
    ) {
        self.daemonService = daemonService
        self.workspace = workspace
        self.preferences = preferences
    }

    public var body: some View {
        CompatibleNavigationContainer {
            Form {
                // MARK: - 1. Local On-Device Runtime & Live Hardware Status
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 12) {
                            Image(systemName: daemonService.isKeepAliveActive ? "checkmark.shield.fill" : "terminal.fill")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundColor(daemonService.isKeepAliveActive ? .green : .orange)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(daemonService.isKeepAliveActive
                                     ? preferences.tr("Đang giữ chạy ngầm 24/7 trên máy", "24/7 On-Device Keep-Alive Active")
                                     : preferences.tr("Chế độ chạy ngầm đang tắt", "Background Keep-Alive Off"))
                                    .font(.system(size: 14, weight: .bold))

                                Text(preferences.tr(
                                    "Chạy trực tiếp trên iPhone/iPad của bạn — không dùng VPS ngoài, tắt màn hình vẫn hoạt động miễn còn pin & mạng.",
                                    "Runs 100% locally on your own iPhone/iPad — zero external VPS needed; stays alive while screen is off as long as battery & network hold."
                                ))
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                            }
                        }

                        HStack(spacing: 8) {
                            statusBadge(
                                icon: daemonService.networkOnline ? "wifi" : "wifi.slash",
                                text: daemonService.networkOnline ? "Online" : "Offline",
                                color: daemonService.networkOnline ? .green : .red
                            )
                            statusBadge(
                                icon: daemonService.isCharging ? "battery.100.bolt" : "battery.75",
                                text: "\(daemonService.batteryPercentage)%",
                                color: daemonService.batteryPercentage <= 15 ? .red : .blue
                            )
                            statusBadge(
                                icon: "cpu",
                                text: "\(daemonService.runningJobsCount) " + preferences.tr("đang chạy", "running"),
                                color: daemonService.runningJobsCount > 0 ? .green : .secondary
                            )
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text(preferences.tr("Terminal Ngầm Trên Chính Máy (On-Device Daemon)", "On-Device Background Terminal & Bot Runtime"))
                }

                // MARK: - 2. Background Keep-Alive Controls
                Section {
                    Toggle(
                        preferences.tr(
                            "Chạy ngầm Terminal & Bot khi tắt màn hình (24/7 Keep-Alive)",
                            "Keep Terminal & Bots Running When Screen Off (24/7)"
                        ),
                        isOn: $daemonService.keepTerminalAliveInBackground
                    )

                    Toggle(
                        preferences.tr(
                            "Giữ app sống bằng vị trí nền (chống iOS đóng khi treo)",
                            "Keep app alive with background location (stops iOS killing it)"
                        ),
                        isOn: $daemonService.useLocationKeepAlive
                    )
                    if daemonService.useLocationKeepAlive && !daemonService.locationStatus.isEmpty {
                        Text(daemonService.locationStatus).font(.system(size: 11.5)).foregroundColor(.secondary)
                    }

                    Toggle(
                        preferences.tr(
                            "Tự động thử lại kết nối khi mạng gián đoạn",
                            "Auto-Retry Network Connections on Drop"
                        ),
                        isOn: $daemonService.autoRestartOnError
                    )

                    Toggle(
                        preferences.tr(
                            "Giữ sáng màn hình khi đang mở app (Chống khóa máy)",
                            "Prevent Screen Auto-Lock While App Open"
                        ),
                        isOn: $daemonService.preventScreenSleep
                    )
                } header: {
                    Text(preferences.tr("Tùy Chọn Chạy Ngầm", "Background Execution Settings"))
                } footer: {
                    Text(preferences.tr(
                        "Bật 24/7 Keep-Alive giúp iOS không đóng băng tiến trình và socket mạng khi bạn khóa màn hình hoặc chuyển sang app khác. Hãy cắm sạc nếu treo bot liên tục nhiều giờ.",
                        "24/7 Keep-Alive prevents iOS from suspending running scripts and network sockets when you lock the screen or switch apps. Plug in power for overnight bot hosting."
                    ))
                }

                Section {
                    HStack {
                        Image(systemName: jit.isEnabled ? "bolt.fill" : "bolt.slash")
                            .foregroundColor(jit.isEnabled ? .green : .orange)
                        Text(jit.detail.isEmpty ? "…" : jit.detail).font(.system(size: 12.5))
                    }
                    // iOS 26 (TXM): only a VM start asks StikDebug / StosDebug (the detail above says so).
                    if !jit.usesScript {
                        Toggle(preferences.tr("Tự động yêu cầu bật JIT khi mở app", "Auto-request JIT on launch"), isOn: $jit.autoEnable)
                    }
                    Button(preferences.tr("Bật JIT bằng StikDebug", "Enable JIT with StikDebug")) {
                        if !jit.requestEnable() { jit.refresh() }
                    }
                    .disabled(jit.isEnabled)
                    Button(preferences.tr("Kiểm tra lại JIT", "Re-check JIT")) { jit.refresh() }
                } header: {
                    Text("JIT")
                } footer: {
                    Text(preferences.tr(
                        "Một bản IPA duy nhất; app tự phát hiện JIT. Khi JIT bật, JavaScriptCore (extension, bot JS, chạy JS) được nhanh hơn. Trình giả lập x86 của Alpine (iSH) không có JIT nên tốc độ terminal không đổi; WebView do iOS tự quản lý.",
                        "JIT speeds up JavaScriptCore (extensions, JS bots). The Alpine x86 emulator (iSH) has no JIT backend, so terminal speed is unchanged."
                    ))
                }
                .onAppear { jit.refresh() }

                Section {
                    if pip.isSupported {
                        Toggle(preferences.tr("Tự động thu nhỏ thành PiP khi rời app", "Auto Picture-in-Picture when leaving the app"), isOn: $pip.autoEnabled)
                        Toggle(preferences.tr("Chỉ khi JIT đang bật", "Only while JIT is on"), isOn: $pip.requireJIT)
                            .disabled(!pip.autoEnabled)
                        Toggle(preferences.tr("Ưu tiên PiP (có thể tạm dừng nhạc đang phát)", "Prioritise PiP (may pause other audio)"), isOn: $pip.preferPiP)
                        Toggle(preferences.tr("Đóng PiP khi quay lại app", "Close PiP when returning to the app"), isOn: $pip.closeOnReturn)
                        Button {
                            pip.toggleNow()
                        } label: {
                            Label(pip.isActive
                                  ? preferences.tr("Tắt PiP", "Stop PiP")
                                  : preferences.tr("Bật PiP ngay (thử)", "Start PiP now (test)"),
                                  systemImage: pip.isActive ? "pip.exit" : "pip.enter")
                        }
                        Text(preferences.tr("Cửa sổ PiP có các trang: Tiến trình (thiết lập máy ảo, cài gói, clone, agent kèm %), từng tab terminal, Agent. Trong PiP: ⏮ / ⏭ đổi trang, ⏯ dừng / tiếp tục cập nhật, nút về app mở đúng tab đang xem. iOS không cho chạm hay gõ vào cửa sổ PiP, nên chỉ điều khiển được bằng các nút đó. PiP đã mở sẽ ở lại khi chuyển qua lại giữa các app cho tới khi bạn đóng (trừ khi bật “Đóng PiP khi quay lại app”).",
                                            "The PiP window has pages: Progress (VM setup, packages, clone, agent with %), every terminal tab, Agent. In PiP: ⏮ / ⏭ switch pages, ⏯ pauses / resumes updates, the back-to-app button opens the tab shown. iOS allows no touch or typing in a PiP window, so those buttons are the controls. An open PiP window stays while you switch apps until you close it (unless “Close PiP when returning to the app” is on)."))
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        HStack(spacing: 6) {
                            Image(systemName: pip.isReady ? "checkmark.circle.fill" : "clock")
                                .foregroundColor(pip.isReady ? .green : .secondary)
                            Text(pip.statusText.isEmpty
                                 ? (pip.isReady ? preferences.tr("PiP sẵn sàng", "PiP is ready") : preferences.tr("PiP chưa khởi tạo", "PiP not initialised yet"))
                                 : pip.statusText)
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    } else {
                        Text(preferences.tr("Thiết bị / iOS này không hỗ trợ Picture-in-Picture.", "This device / iOS does not support Picture-in-Picture."))
                            .font(.system(size: 12.5))
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Picture in Picture")
                } footer: {
                    Text(preferences.tr(
                        "PiP hiển thị cửa sổ nổi với output terminal (kèm trạng thái JIT và số tiến trình), giống PiP của YouTube. iOS chỉ cho PiP với video nên Cityiscoding tự vẽ khung hình, chỉ khi nội dung đổi. Việc tự bật khi rời app do iOS quyết định (không bảo đảm với nguồn tự vẽ); nếu không tự bật, bấm nút PiP trên thanh tab terminal hoặc nút trên trước khi rời app, hoặc thử “Ưu tiên PiP”. Mọi bước của PiP được ghi vào nhật ký chẩn đoán (mục pip).",
                        "PiP shows a floating window with the terminal output (plus JIT state and process count), like YouTube's PiP. iOS only allows PiP for video, so Cityiscoding draws the frames itself, only when something changes. Starting by itself when you leave the app is up to iOS (not guaranteed for drawn sources); if it does not start, use the PiP button on the terminal tab bar or the button above before leaving, or try “Prioritise PiP”. Every PiP step is written to the diagnostic log (pip)."
                    ))
                }

                // MARK: - 3. 1-Tap Telegram Bot & Active Script Runner
                Section {
                    HStack {
                        Group {
                            if revealToken {
                                TextField("TELEGRAM_BOT_TOKEN (123456:ABC...)", text: $telegramTokenInput)
                            } else {
                                SecureField("TELEGRAM_BOT_TOKEN (123456:ABC...)", text: $telegramTokenInput)
                            }
                        }
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 12.5, design: .monospaced))

                        Button {
                            revealToken.toggle()
                        } label: {
                            Image(systemName: revealToken ? "eye.slash" : "eye")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }

                    Button {
                        daemonService.keepTerminalAliveInBackground = true
                        let botURL = daemonService.scaffoldTelegramBot(
                            botToken: telegramTokenInput,
                            in: workspace,
                            startImmediately: true
                        )
                        if let latest = daemonService.jobs.first(where: { $0.name == botURL.lastPathComponent }) {
                            selectedLogPID = latest.pid
                        }
                    } label: {
                        Label(
                            preferences.tr("Tạo & Treo Bot Telegram Ngầm Ngay", "Create & Run Telegram Bot in Background"),
                            systemImage: "paperplane.circle.fill"
                        )
                        .font(.body.weight(.bold))
                    }

                    if let active = workspace.activeTab {
                        Button {
                            workspace.saveActiveTab()
                            daemonService.keepTerminalAliveInBackground = true
                            let job = daemonService.startJob(fileURL: active.fileURL, workspaceRoot: workspace.rootURL)
                            selectedLogPID = job.pid
                        } label: {
                            Label(
                                preferences.tr("Chạy Ngầm File Đang Mở (\(active.title))", "Run Active File as Background Daemon (\(active.title))"),
                                systemImage: "play.circle.fill"
                            )
                            .font(.body.weight(.semibold))
                        }
                    }
                } header: {
                    Text(preferences.tr("Treo Bot Telegram & Script 1 Chạm", "1-Tap Telegram Bot & Script Launcher"))
                } footer: {
                    Text(preferences.tr(
                        "Token được lưu vào tệp .env trong dự án của bạn và chỉ gửi trực tiếp tới api.telegram.org từ chính thiết bị này.",
                        "Token is saved locally to .env in your workspace and connects directly from this device to api.telegram.org."
                    ))
                }

                // MARK: - 4. Running Daemons & Live Logs
                Section {
                    if daemonService.jobs.isEmpty {
                        Text(preferences.tr(
                            "Chưa có tiến trình ngầm nào. Bấm nút ở trên hoặc gõ 'node <file.js>' / 'bot new <token>' trong Terminal.",
                            "No background daemons yet. Tap above or run 'node <file.js>' / 'bot new <token>' in Terminal."
                        ))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    } else {
                        ForEach(daemonService.jobs) { job in
                            daemonJobRow(job)
                        }
                    }
                } header: {
                    HStack {
                        Text(preferences.tr("Tiến Trình Đang Treo Trên Máy", "On-Device Background Processes"))
                        Spacer()
                        if daemonService.jobs.contains(where: { !$0.isRunning }) {
                            Button(preferences.tr("Dọn đã dừng", "Clear Stopped")) {
                                daemonService.removeStoppedJobs()
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                        }
                        if daemonService.runningJobsCount > 0 {
                            Button(preferences.tr("Dừng tất cả", "Stop All"), role: .destructive) {
                                daemonService.stopAllJobs()
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                        }
                    }
                }

                // MARK: - 5. Selected Job Console Log Viewer
                if let pid = selectedLogPID,
                   let selectedJob = daemonService.jobs.first(where: { $0.pid == pid }) {
                    Section {
                        ScrollView {
                            Text(selectedJob.logs.isEmpty ? "(No logs yet)" : selectedJob.logs.joined(separator: "\n"))
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(minHeight: 150, maxHeight: 260)

                        HStack {
                            Button {
                                UIPasteboard.general.string = selectedJob.logs.joined(separator: "\n")
                                copiedLogsPID = selectedJob.pid
                            } label: {
                                Label(
                                    copiedLogsPID == selectedJob.pid
                                        ? preferences.tr("Đã chép Log!", "Logs Copied!")
                                        : preferences.tr("Chép Log", "Copy Logs"),
                                    systemImage: copiedLogsPID == selectedJob.pid ? "checkmark.circle.fill" : "doc.on.doc"
                                )
                            }
                            .buttonStyle(.borderless)
                            Spacer()
                            Button(role: .destructive) {
                                daemonService.clearLogs(pid: selectedJob.pid)
                            } label: {
                                Label(preferences.tr("Xoá Log", "Clear Logs"), systemImage: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .font(.caption.weight(.semibold))
                    } header: {
                        Text("Logs — PID \(selectedJob.pid) (\(selectedJob.name))")
                    }
                }
            }
            .navigationTitle(preferences.tr("Chạy Ngầm & Treo Bot", "Background Terminal & Bots"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Đóng", "Done")) { dismiss() }
                }
            }
            .onAppear {
                if telegramTokenInput.isEmpty {
                    telegramTokenInput = LocalDaemonService.savedTelegramToken(in: workspace.rootURL)
                }
                if selectedLogPID == nil {
                    selectedLogPID = daemonService.jobs.first?.pid
                }
            }
        }
    }

    @ViewBuilder
    private func daemonJobRow(_ job: LocalDaemonJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle()
                    .fill(job.isRunning ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text("PID \(job.pid) • \(job.name)")
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                Spacer()
                Text(job.isRunning ? "RUNNING • \(job.uptimeFormatted)" : "STOPPED")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(job.isRunning ? Color.green.opacity(0.16) : Color.secondary.opacity(0.16))
                    .foregroundColor(job.isRunning ? .green : .secondary)
                    .cornerRadius(4)
            }

            if let lastLine = job.logs.last {
                Text(lastLine)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                Button {
                    selectedLogPID = (selectedLogPID == job.pid) ? nil : job.pid
                } label: {
                    Label(preferences.tr("Xem Log", "Logs"), systemImage: "text.alignleft")
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.14))
                        .cornerRadius(6)
                }
                .buttonStyle(.borderless)

                Button {
                    daemonService.restartJob(pid: job.pid, workspaceRoot: workspace.rootURL)
                    selectedLogPID = job.pid
                } label: {
                    Label(preferences.tr("Chạy lại", "Restart"), systemImage: "arrow.clockwise")
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.16))
                        .cornerRadius(6)
                }
                .buttonStyle(.borderless)

                Spacer()

                if job.isRunning {
                    Button(role: .destructive) {
                        daemonService.stopJob(pid: job.pid)
                    } label: {
                        Label(preferences.tr("Dừng", "Kill"), systemImage: "stop.fill")
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.14))
                            .cornerRadius(6)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .font(.system(size: 11.5, weight: .semibold))
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func statusBadge(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.14))
        .foregroundColor(color)
        .cornerRadius(6)
    }
}
