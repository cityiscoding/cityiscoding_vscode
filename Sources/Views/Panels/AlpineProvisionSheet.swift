import SwiftUI

/// Shows and controls the automatic installation of the programming toolchain inside Alpine.
struct AlpineProvisionSheet: View {
    @ObservedObject var provisioner = AlpineProvisioner.shared
    @ObservedObject var alpine = AlpineRuntimeService.shared
    @ObservedObject var preferences: EditorPreferences
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    HStack(spacing: 8) {
                        if provisioner.isRunning { ProgressView() }
                        Text(statusLine)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    if provisioner.isRunning {
                        ProgressView(value: provisioner.progress)
                        if !provisioner.currentItem.isEmpty {
                            Text(provisioner.currentItem)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Button {
                        Task { await provisioner.run(force: true) }
                    } label: {
                        Label(preferences.tr("Kiểm tra & cài các gói còn thiếu", "Check & install missing packages"), systemImage: "arrow.down.circle")
                    }
                    .disabled(provisioner.isRunning || alpine.state != .ready)
                    if alpine.state != .ready {
                        Text(preferences.tr("Mở một terminal Alpine trước để khởi động hệ thống.", "Open an Alpine terminal first to boot the system."))
                            .font(.system(size: 12))
                            .foregroundColor(.orange)
                    }
                } header: {
                    Text(preferences.tr("Trạng thái", "Status"))
                }

                Section {
                    Toggle(preferences.tr("Tự động cài/bổ sung sau khi bật Alpine", "Install / top up automatically after Alpine starts"), isOn: $provisioner.autoProvision)
                    Toggle(preferences.tr("Chỉ tải khi có Wi-Fi", "Download on Wi-Fi only"), isOn: $provisioner.wifiOnly)
                    Picker(preferences.tr("Bộ công cụ", "Toolchain"), selection: $provisioner.profile) {
                        ForEach(AlpineProvisionProfile.allCases) { profile in
                            Text(preferences.tr(profile.viTitle, profile.enTitle)).tag(profile)
                        }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text(preferences.tr("Cài đặt", "Settings"))
                } footer: {
                    Text(preferences.tr(
                        "Chỉ những gói còn thiếu mới được cài; nếu đã đủ thì không làm gì. “Đầy đủ” gồm cả Rust và Java (nặng, có thể mất rất lâu vì Alpine chạy trên bộ giả lập).",
                        "Only missing packages are installed; nothing happens when everything is present. “Full” also installs Rust and Java (heavy, can take very long because Alpine runs in an emulator)."
                    ))
                }

                Section {
                    ForEach(provisioner.activeGroups) { group in
                        HStack(alignment: .top, spacing: 8) {
                            icon(for: provisioner.groupStates[group.id] ?? .pending)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preferences.tr(group.viTitle, group.enTitle)).font(.system(size: 13, weight: .semibold))
                                Text(group.packages.joined(separator: " "))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(3)
                                if case .failed(let reason) = provisioner.groupStates[group.id] ?? .pending {
                                    Text(reason).font(.system(size: 11)).foregroundColor(.red)
                                }
                                if case .partial(let skipped) = provisioner.groupStates[group.id] ?? .pending {
                                    Text(preferences.tr("Không có trên bản Alpine này: ", "Not on this Alpine release: ") + skipped.joined(separator: ", "))
                                        .font(.system(size: 11)).foregroundColor(.orange)
                                }
                            }
                        }
                    }
                } header: {
                    Text(preferences.tr("Các nhóm công cụ", "Tool groups"))
                }

                if !provisioner.unavailablePackages.isEmpty {
                    Section {
                        Text(provisioner.unavailablePackages.joined(separator: ", "))
                            .font(.system(size: 11, design: .monospaced))
                        Button(preferences.tr("Thử lại các gói này", "Retry these packages")) {
                            Task { await provisioner.resetAndRun() }
                        }
                        .disabled(provisioner.isRunning || alpine.state != .ready)
                    } header: {
                        Text(preferences.tr("Gói không có trên bản Alpine này (đã bỏ qua)", "Packages missing on this Alpine release (skipped)"))
                    }
                }

                if !provisioner.log.isEmpty {
                    Section {
                        ForEach(Array(provisioner.log.suffix(40).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 10.5, design: .monospaced)).foregroundColor(.secondary)
                        }
                    } header: {
                        Text("Log")
                    }
                }
            }
            .navigationTitle(preferences.tr("Bộ công cụ lập trình", "Programming toolchain"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Xong", "Done")) { dismiss() }
                }
            }
        }
    }

    private var statusLine: String {
        let text = provisioner.statusText
        return text.isEmpty ? preferences.tr("Chưa kiểm tra", "Not checked yet") : text
    }

    @ViewBuilder
    private func icon(for state: AlpineProvisioner.GroupState) -> some View {
        switch state {
        case .pending: Image(systemName: "circle").foregroundColor(.secondary)
        case .installing: ProgressView().scaleEffect(0.7)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        case .partial: Image(systemName: "checkmark.circle").foregroundColor(.orange)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundColor(.red)
        }
    }
}
