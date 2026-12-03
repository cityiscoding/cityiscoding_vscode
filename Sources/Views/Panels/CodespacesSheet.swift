import SwiftUI
import UIKit

/// Create and open GitHub Codespaces, or clone a repository to the device with real git.
struct CodespacesSheet: View {
    let suggestedRepository: String
    /// The projects folder a clone goes into.
    let parent: URL
    let onOpenProject: (URL) -> Void

    @ObservedObject private var service = CodespacesService.shared
    @ObservedObject private var github = GitHubAccountService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var branch = ""
    @State private var folder = ""
    @State private var deleting: GitHubCodespace?
    @State private var machine = ""
    @State private var connecting = false

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    Text(github.activeAccount.map { "@" + $0.login } ?? "Chưa đăng nhập GitHub")
                        .font(.system(size: 13, weight: .semibold))
                    TextField("chủ/repo hoặc link GitHub", text: $repository)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    TextField("Nhánh (bỏ trống = mặc định)", text: $branch)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    if !service.machines.isEmpty {
                        Picker("Cấu hình máy", selection: $machine) {
                            Text("Mặc định của repo").tag("")
                            ForEach(service.machines) { Text($0.label).tag($0.name) }
                        }
                    }
                    Button {
                        connecting = true
                        Task {
                            defer { connecting = false }
                            guard let command = await service.createAndConnect(repository: repository, branch: branch, machine: machine) else { return }
                            NotificationCenter.default.post(name: .cityiscodingRunInTerminal, object: nil, userInfo: ["command": command])
                            dismiss()
                        }
                    } label: {
                        HStack {
                            Label("Tạo codespace và mở terminal", systemImage: "terminal.fill")
                            if connecting { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(repository.isEmpty || !service.busy.isEmpty || connecting)
                    Button {
                        Task { await service.create(repository: repository, branch: branch, machine: machine) }
                    } label: {
                        Label("Chỉ tạo codespace", systemImage: "cloud.fill")
                    }
                    .disabled(repository.isEmpty || !service.busy.isEmpty || connecting)
                } header: {
                    Text("Repo")
                }
                Section {
                    TextField("Tên thư mục trên máy (bỏ trống = tên repo)", text: $folder)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    Button {
                        Task {
                            if let url = await service.clone(repository: repository, folder: folder, parent: parent) {
                                onOpenProject(url)
                                dismiss()
                            }
                        }
                    } label: {
                        Label("git clone về máy và mở", systemImage: "square.and.arrow.down")
                    }
                    .disabled(repository.isEmpty || !service.busy.isEmpty)
                } header: {
                    Text("Clone về máy ảo")
                }
                Section {
                    ForEach(service.codespaces) { codespace in
                        row(codespace)
                    }
                    Button { Task { await service.refresh() } } label: { Label("Tải lại", systemImage: "arrow.clockwise") }
                } header: {
                    Text("Codespaces của bạn")
                }
                if !service.busy.isEmpty || !service.message.isEmpty {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            if !service.busy.isEmpty { ProgressView() }
                            Text(service.busy.isEmpty ? service.message : service.busy)
                                .font(.footnote)
                                .textSelection(.enabled)
                        }
                    }
                }
                Section {} footer: {
                    Text("Codespaces chạy trên máy chủ GitHub và tính vào hạn mức / chi phí của tài khoản bạn; nhớ dừng khi xong. Terminal dùng gh codespace ssh chính thức (image của codespace cần có SSH server, image mặc định có sẵn). Codespace mới tự tắt sau 30 phút không dùng.")
                }
            }
            .navigationTitle("Codespaces & Clone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Xong") { dismiss() } }
            }
        }
        .task {
            if repository.isEmpty { repository = suggestedRepository }
            await service.refresh()
            await service.loadMachines(repository: repository)
        }
        .onChange(of: repository) { value in
            machine = ""
            Task {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard value == repository else { return }
                await service.loadMachines(repository: value)
            }
        }
        .confirmationDialog("Xoá codespace “\(deleting?.displayName ?? "")”? Thay đổi chưa push sẽ mất.",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Xoá", role: .destructive) {
                if let codespace = deleting { Task { await service.delete(codespace) } }
                deleting = nil
            }
            Button("Huỷ", role: .cancel) { deleting = nil }
        }
    }

    private func row(_ codespace: GitHubCodespace) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(codespace.isRunning ? Color.green : Color.gray).frame(width: 8, height: 8)
                Text(codespace.displayName).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            }
            Text([codespace.repository, codespace.branch, codespace.state, codespace.machine].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(2)
            HStack(spacing: 14) {
                Button {
                    Task {
                        // A stopped codespace is started first (gh would wait silently for it).
                        if !codespace.isRunning {
                            await service.control(codespace, action: "start")
                            guard await service.waitUntilAvailable(codespace) else { return }
                        }
                        guard let command = await service.terminalCommand(codespace) else { return }
                        NotificationCenter.default.post(name: .cityiscodingRunInTerminal, object: nil, userInfo: ["command": command])
                        dismiss()
                    }
                } label: {
                    Label("Terminal", systemImage: "terminal")
                }
                Button {
                    Task { await service.control(codespace, action: codespace.isRunning ? "stop" : "start") }
                } label: {
                    Label(codespace.isRunning ? "Dừng" : "Bật", systemImage: codespace.isRunning ? "stop.circle" : "play.circle")
                }
                if let url = codespace.webURL {
                    Link(destination: url) { Label("Web", systemImage: "safari") }
                }
                Spacer()
                Button(role: .destructive) { deleting = codespace } label: { Image(systemName: "trash") }
            }
            .font(.system(size: 12, weight: .semibold))
            .buttonStyle(.borderless)
            .disabled(!service.busy.isEmpty)
        }
        .padding(.vertical, 2)
    }
}
