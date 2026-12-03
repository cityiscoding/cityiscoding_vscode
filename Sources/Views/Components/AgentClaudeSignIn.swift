import SwiftUI
import UIKit

/// The official `claude auth login` in the terminal VM, where it is needed: open the link, paste the code back.
struct AgentClaudeSignIn: View {
    let palette: IDEColorPalette
    /// The CLI just refused the sign-in it had: offer a new one even though the status still says ready.
    var expired = false

    @ObservedObject private var claude = ClaudeCodeSSHService.vm
    @ObservedObject private var vm = VMGuestSSH.shared
    @State private var code = ""

    private var notInstalled: Bool { if case .notInstalled = claude.status { return true } else { return false } }

    private var waitingForCode: Bool {
        claude.loginURL != nil && (claude.loginPhase == .waitingForCode || claude.loginPhase == .verifying)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !vm.isConnected {
                note("Mở tab Terminal và đợi máy ảo chạy, rồi đăng nhập tại đây.", color: .orange)
            } else if notInstalled {
                primary(claude.isInstalling ? "Đang cài Claude Code…" : "Cài Claude Code (gói chính thức)", "square.and.arrow.down",
                        busy: claude.isInstalling) { await claude.install(ssh: VMGuestSSH.shared) }
            } else if waitingForCode, let url = claude.loginURL {
                Link(destination: url) {
                    Label("1. Mở trang đăng nhập Claude", systemImage: "safari").font(.system(size: 12, weight: .semibold))
                }
                HStack(spacing: 6) {
                    TextField("2. Dán mã Claude đưa cho bạn", text: $code)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(size: 12.5, design: .monospaced))
                        .padding(8)
                        .background(Color(hex: palette.editorBackground))
                        .cornerRadius(7)
                    Button("Dán") { code = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? code }
                        .font(.system(size: 11.5, weight: .semibold))
                    Button("Gửi") {
                        let value = code
                        code = ""
                        Task { await claude.submitLoginCode(value, ssh: VMGuestSSH.shared) }
                    }
                    .font(.system(size: 11.5, weight: .bold))
                    .disabled(code.isEmpty || claude.loginPhase == .verifying)
                }
            } else if case .failed(let reason) = claude.status {
                note(reason, color: .orange)
                primary(claude.isInstalling ? "Đang cài Claude Code…" : "Cài lại Claude Code", "arrow.clockwise",
                        busy: claude.isInstalling) { await claude.install(ssh: VMGuestSSH.shared) }
            } else if claude.isReady && !expired {
                note("Đã đăng nhập" + (claude.accountLabel.isEmpty ? "" : ": " + claude.accountLabel), color: .green)
            } else {
                primary("Đăng nhập Claude", "person.badge.key", busy: claude.loginPhase == .starting) {
                    await claude.beginLogin(kind: .subscription, ssh: VMGuestSSH.shared)
                }
                Button {
                    claude.loginInTerminal(kind: .subscription, ssh: VMGuestSSH.shared)
                } label: {
                    Label("Đăng nhập trong Terminal (mở Safari)", systemImage: "terminal").font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundColor(Color(hex: palette.accent))
            }
            if claude.isInstalling, let line = claude.installLog.split(separator: "\n").last {
                note(String(line.prefix(200)), color: Color(hex: palette.gutterForeground))
            }
            if !claude.loginMessage.isEmpty { note(claude.loginMessage, color: Color(hex: palette.gutterForeground)) }
        }
        .task(id: vm.isConnected) {
            if vm.isConnected, claude.status == .unknown { await claude.refreshStatus(ssh: VMGuestSSH.shared) }
        }
    }

    private func note(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func primary(_ title: String, _ icon: String, busy: Bool, _ action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            HStack(spacing: 6) {
                if busy { ProgressView().scaleEffect(0.7) }
                Label(title, systemImage: icon).font(.system(size: 12, weight: .bold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(hex: palette.accent))
            .foregroundColor(.white)
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }
}

/// Reacts to Claude becoming usable (kept out of the chat's already long modifier chain).
struct ClaudeSignInWatcher: ViewModifier {
    let ready: Bool
    let phase: ClaudeCodeSSHService.LoginPhase
    let onReady: () -> Void
    let onSignedInAgain: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: ready) { if $0 { onReady() } }
            .onChange(of: phase) { if $0 == .succeeded { onSignedInAgain() } }
    }
}
