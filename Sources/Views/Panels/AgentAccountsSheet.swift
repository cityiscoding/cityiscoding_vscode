import SwiftUI
import UIKit

/// Accounts of every agent in one place: tap to switch, add, sign in, rename, delete.
struct AgentAccountsSheet: View {
    @ObservedObject private var service = AgentAccountService.shared
    @ObservedObject private var github = GitHubAccountService.shared
    @ObservedObject private var copilot = CopilotCLIService.shared
    @ObservedObject private var cursor = CursorCLIService.shared
    @ObservedObject private var claude = ClaudeCodeSSHService.vm
    @ObservedObject private var vm = VMGuestSSH.shared
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var editing: String?
    @State private var newName = ""
    @State private var deleting: AgentAccount?

    var body: some View {
        CompatibleNavigationContainer {
            List {
                if !vm.isConnected {
                    Section {
                        Text("Máy ảo terminal chưa chạy: mở tab Terminal rồi quay lại để đăng nhập hoặc đổi tài khoản.")
                            .font(.footnote)
                            .foregroundColor(.orange)
                    }
                }
                ForEach(AgentAccountKind.allCases) { kind in
                    Section {
                        ForEach(service.accounts(kind)) { account in
                            row(account)
                        }
                        signIn(kind)
                        Button {
                            Task { await service.add(kind, label: "") }
                        } label: {
                            Label("Thêm tài khoản \(kind.title)", systemImage: "plus.circle")
                        }
                        .disabled(!vm.isConnected)
                    } header: {
                        Text(kind.title)
                    }
                }
                githubSection
                if !service.message.isEmpty || !service.switching.isEmpty {
                    Section {
                        Text(service.switching.isEmpty ? service.message : "Đang chuyển sang \(service.switching)…").font(.footnote)
                    }
                }
                Section {} footer: {
                    Text("Mỗi tài khoản dùng một thư mục cấu hình riêng trong máy ảo; CLI chính thức tự đăng nhập và tự giữ token ở đó, Cityiscoding không đọc. Lệnh claude / copilot / cursor-agent bạn gõ tay trong terminal vẫn dùng tài khoản chính. Chuyển tài khoản Cursor chưa được kiểm chứng trên máy.")
                }
            }
            .navigationTitle("Tài khoản agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
        }
        .confirmationDialog("Xoá tài khoản “\(deleting?.label ?? "")” khỏi máy ảo?",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Xoá", role: .destructive) {
                if let account = deleting { Task { await service.delete(account) } }
                deleting = nil
            }
            Button("Huỷ", role: .cancel) { deleting = nil }
        }
    }

    private func isActive(_ account: AgentAccount) -> Bool { (service.active[account.kind] ?? "") == account.id }

    @ViewBuilder
    private func row(_ account: AgentAccount) -> some View {
        let key = account.kind.rawValue + account.id
        if editing == key {
            HStack {
                TextField("Tên tài khoản", text: $newName)
                Button("Lưu") {
                    service.rename(account, to: newName)
                    editing = nil
                }
            }
        } else {
            Button {
                Task { await service.select(account) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isActive(account) ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(isActive(account) ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.label).foregroundColor(.primary)
                        if !account.info.isEmpty {
                            Text(account.info).font(.caption).foregroundColor(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                }
            }
            .swipeActions(edge: .trailing) {
                if !account.isDefault {
                    Button(role: .destructive) { deleting = account } label: { Label("Xoá", systemImage: "trash") }
                    Button {
                        newName = account.label
                        editing = key
                    } label: {
                        Label("Đổi tên", systemImage: "pencil")
                    }
                }
            }
        }
    }

    /// The sign-in of the active account, with the CLI's own link and code.
    @ViewBuilder
    private func signIn(_ kind: AgentAccountKind) -> some View {
        switch kind {
        case .claude:
            if let url = claude.loginURL, claude.loginPhase != .succeeded {
                Link(destination: url) { Label("Mở trang đăng nhập Claude", systemImage: "safari") }
                HStack {
                    TextField("Dán mã Claude đưa cho bạn", text: $code)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Button("Gửi") {
                        let value = code
                        code = ""
                        Task { await claude.submitLoginCode(value, ssh: VMGuestSSH.shared) }
                    }
                    .disabled(code.isEmpty)
                }
            } else {
                signInButton(kind, busy: claude.loginPhase == .starting)
            }
            if !claude.loginMessage.isEmpty { Text(claude.loginMessage).font(.caption).foregroundColor(.secondary) }
        case .copilot:
            if copilot.loggingIn, !copilot.loginCode.isEmpty {
                HStack {
                    Text(copilot.loginCode).font(.system(size: 18, weight: .bold, design: .monospaced))
                    Spacer()
                    Button("Sao chép") { UIPasteboard.general.string = copilot.loginCode }
                }
                if let url = copilot.loginURL { Link(destination: url) { Label("Mở trang GitHub", systemImage: "safari") } }
            } else {
                signInButton(kind, busy: copilot.loggingIn)
            }
            if !copilot.loginMessage.isEmpty { Text(copilot.loginMessage).font(.caption).foregroundColor(.secondary) }
        case .cursor:
            if cursor.loggingIn, let url = cursor.loginURL {
                Link(destination: url) { Label("Mở trang đăng nhập Cursor", systemImage: "safari") }
            } else {
                signInButton(kind, busy: cursor.loggingIn)
            }
            if !cursor.loginMessage.isEmpty { Text(cursor.loginMessage).font(.caption).foregroundColor(.secondary) }
        }
    }

    private func signInButton(_ kind: AgentAccountKind, busy: Bool) -> some View {
        Button {
            Task { await service.signIn(kind) }
        } label: {
            HStack {
                Label("Đăng nhập \(service.current(kind).label)", systemImage: "person.badge.key")
                if busy { Spacer(); ProgressView() }
            }
        }
        .disabled(busy || !vm.isConnected)
    }

    private var githubSection: some View {
        Section {
            ForEach(github.accounts) { account in
                Button {
                    github.switchActiveAccount(to: account.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: github.activeAccountID == account.id ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(github.activeAccountID == account.id ? .green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("@" + account.login).foregroundColor(.primary)
                            Text([account.name, account.scopesSummary].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) { github.signOutAccount(id: account.id) } label: { Label("Đăng xuất", systemImage: "trash") }
                }
            }
            if github.accounts.isEmpty {
                Text("Chưa có tài khoản GitHub: đăng nhập trong tab Git › Kho Repo.").font(.footnote).foregroundColor(.secondary)
            }
        } header: {
            Text("GitHub (git, repo, Codespaces)")
        }
    }
}
