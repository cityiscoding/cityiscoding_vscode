import SwiftUI
import UIKit

/// The official `claude auth login` where it is needed, in one tap: it runs in a terminal tab of the VM (the VM is
/// started and Claude Code installed first when needed), the page opens in Safari, and the card turns green when
/// the CLI reports success.
struct AgentClaudeSignIn: View {
    let palette: IDEColorPalette
    /// The CLI just refused the sign-in it had: offer a new one even though the status still says ready.
    var expired = false

    @ObservedObject private var claude = ClaudeCodeSSHService.vm
    @ObservedObject private var vm = VMGuestSSH.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if claude.isReady && !expired && !claude.terminalLoginActive {
                note("Đã đăng nhập" + (claude.accountLabel.isEmpty ? "" : ": " + claude.accountLabel), color: .green)
            } else {
                if case .failed(let reason) = claude.status, vm.isConnected, !claude.terminalLoginActive {
                    note(reason, color: .orange)
                }
                HStack(spacing: 12) {
                    primary(claude.terminalLoginActive ? "Mở lại đăng nhập trong Terminal" : "Đăng nhập Claude trong Terminal", "terminal",
                            busy: claude.isInstalling || !claude.terminalLoginNote.isEmpty) {
                        await claude.signInInTerminal(force: expired)
                    }
                    if claude.terminalLoginActive {
                        Button("Thôi") { claude.cancelTerminalLogin() }
                            .font(.system(size: 11.5, weight: .semibold))
                            .buttonStyle(.plain)
                            .foregroundColor(Color(hex: palette.accent))
                    }
                }
            }
            if claude.isInstalling, let line = claude.installLog.split(separator: "\n").last {
                note(String(line.prefix(200)), color: Color(hex: palette.gutterForeground))
            }
            if !claude.terminalLoginNote.isEmpty { note(claude.terminalLoginNote, color: Color(hex: palette.gutterForeground)) }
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
        .disabled(claude.isInstalling)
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
