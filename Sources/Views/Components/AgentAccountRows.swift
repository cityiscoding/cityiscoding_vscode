import SwiftUI

/// The accounts of one agent, as rows of a list section: tap a row to switch; the ⋯ button renames, signs in,
/// signs out or deletes; the last row adds an account.
struct AgentAccountRows: View {
    let kind: AgentAccountKind
    @ObservedObject private var service = AgentAccountService.shared
    @ObservedObject private var vm = VMGuestSSH.shared
    @State private var editing: String?
    @State private var adding = false
    @State private var name = ""
    @State private var deleting: AgentAccount?

    var body: some View {
        ForEach(service.accounts(kind)) { account in
            if editing == account.id {
                nameRow("Tên tài khoản", action: "Lưu") {
                    service.rename(account, to: name)
                    editing = nil
                } cancel: {
                    editing = nil
                }
            } else {
                row(account)
            }
        }
        // One stable row owns the dialog and the identity check, whichever of the two forms it shows.
        VStack(alignment: .leading, spacing: 0) {
            if adding {
                nameRow("Tên tài khoản mới (vd: Công ty)", action: "Thêm") {
                    let label = name
                    adding = false
                    Task { await service.add(kind, label: label) }
                } cancel: {
                    adding = false
                }
            } else {
                Button {
                    name = ""
                    editing = nil
                    adding = true
                } label: {
                    Label("Thêm tài khoản \(kind.title)", systemImage: "plus.circle")
                }
                .buttonStyle(.borderless)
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
        .task(id: vm.isConnected) { await service.readIdentity(kind) }
        if service.messageKind == kind, !service.message.isEmpty {
            Text(service.message).font(.footnote).foregroundColor(.secondary)
        }
    }

    private func nameRow(_ prompt: String, action: String, save: @escaping () -> Void, cancel: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            TextField(prompt, text: $name)
                .disableAutocorrection(true)
            Button(action, action: save)
                .font(.system(size: 14, weight: .semibold))
                .buttonStyle(.borderless)
            Button("Huỷ", action: cancel)
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                .buttonStyle(.borderless)
        }
    }

    private func row(_ account: AgentAccount) -> some View {
        let active = (service.active[kind] ?? "") == account.id
        return HStack(spacing: 10) {
            Button {
                Task { await service.select(account) }
            } label: {
                HStack(spacing: 10) {
                    AgentAccountAvatar(account: account, active: active)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(account.label)
                                .font(.system(size: 14.5, weight: active ? .semibold : .regular))
                                .foregroundColor(.primary)
                            if active {
                                Text("đang dùng")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.green.opacity(0.18))
                                    .foregroundColor(.green)
                                    .cornerRadius(4)
                            }
                        }
                        Text(account.info.isEmpty ? "Chưa kiểm tra đăng nhập" : account.info)
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if service.switchingID == kind.rawValue + account.id { ProgressView() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            Menu {
                Button {
                    name = account.label
                    adding = false
                    editing = account.id
                } label: {
                    Label("Đổi tên", systemImage: "pencil")
                }
                Button {
                    Task {
                        await service.select(account)
                        await service.signIn(kind)
                    }
                } label: {
                    Label("Đăng nhập / đăng nhập lại", systemImage: "person.badge.key")
                }
                .disabled(!vm.isConnected)
                if kind.canSignOut {
                    Button {
                        Task { await service.signOut(account) }
                    } label: {
                        Label("Đăng xuất", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    .disabled(!vm.isConnected)
                }
                if !account.isDefault {
                    Button(role: .destructive) {
                        deleting = account
                    } label: {
                        Label("Xoá tài khoản", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 18))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
        }
    }
}

struct AgentAccountAvatar: View {
    let account: AgentAccount
    let active: Bool

    var body: some View {
        ZStack {
            Circle().fill(active ? Color.accentColor : Color.secondary.opacity(0.22))
            Text(String(account.label.prefix(1)).uppercased())
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(active ? .white : .primary)
        }
        .frame(width: 30, height: 30)
    }
}

/// Top of the AI settings: which account every agent uses now, switched from a menu in one tap.
struct AgentAccountQuickSection: View {
    @ObservedObject private var service = AgentAccountService.shared
    @ObservedObject private var github = GitHubAccountService.shared

    var body: some View {
        Section {
            ForEach(AgentAccountKind.allCases) { kind in
                Menu {
                    ForEach(service.accounts(kind)) { account in
                        Button {
                            Task { await service.select(account) }
                        } label: {
                            Label(account.label + (account.info.isEmpty ? "" : " · " + account.info),
                                  systemImage: (service.active[kind] ?? "") == account.id ? "checkmark" : "person")
                        }
                    }
                    Button {
                        Task { await service.add(kind, label: "") }
                    } label: {
                        Label("Thêm tài khoản", systemImage: "plus")
                    }
                } label: {
                    summary(kind.title, service.current(kind).label, service.current(kind).info,
                            busy: service.switchingID.hasPrefix(kind.rawValue))
                }
            }
            if !github.accounts.isEmpty {
                Menu {
                    ForEach(github.accounts) { account in
                        Button {
                            github.switchActiveAccount(to: account.id)
                        } label: {
                            Label("@" + account.login, systemImage: github.activeAccountID == account.id ? "checkmark" : "person")
                        }
                    }
                } label: {
                    let current = github.accounts.first { $0.id == github.activeAccountID } ?? github.accounts.first
                    summary("GitHub (git, repo, Codespaces)", "@" + (current?.login ?? ""), current?.name ?? "", busy: false)
                }
            }
        } header: {
            Text("Tài khoản đang dùng")
        } footer: {
            Text("Chạm một dòng để đổi nhanh. Đổi tên, đăng nhập, đăng xuất, xoá: danh sách trong mục của từng agent bên dưới. Thêm tài khoản GitHub trong tab Git.")
        }
    }

    private func summary(_ title: String, _ label: String, _ info: String, busy: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundColor(.primary)
                Text(info.isEmpty ? label : label + " · " + info)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if busy { ProgressView() }
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
        }
        .contentShape(Rectangle())
    }
}
