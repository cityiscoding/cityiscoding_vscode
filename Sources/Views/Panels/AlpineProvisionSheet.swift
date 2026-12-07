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
                        ProvisionProgressDetail(preferences: preferences)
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
                        "Đổi bộ công cụ bất cứ lúc nào: các gói còn thiếu được cài ngay (đang cài thì cài tiếp sau lượt hiện tại). Gói đã có giữ nguyên. “Đầy đủ” gồm cả Rust và Java (nặng, có thể mất rất lâu vì máy ảo chạy trên bộ giả lập).",
                        "Change the toolchain at any time: missing packages are installed right away (after the current run if one is going). Installed packages stay. “Full” also installs Rust and Java (heavy, can take very long because the VM runs in an emulator)."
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
                                    Text(preferences.tr("Không có trên hệ thống này: ", "Not available on this system: ") + skipped.joined(separator: ", "))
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
                        Text(preferences.tr("Gói không có trên hệ thống này (đã bỏ qua)", "Packages missing on this system (skipped)"))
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

/// Percentage, current package and elapsed time of the running install.
struct ProvisionProgressDetail: View {
    @ObservedObject var provisioner = AlpineProvisioner.shared
    @ObservedObject var node = AlpineNodeCompat.shared
    @ObservedObject var preferences: EditorPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ProgressView(value: min(max(provisioner.progress, 0), 1))
                .animation(.linear(duration: 0.3), value: provisioner.progress)
            HStack(spacing: 6) {
                Text(detail)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let started = provisioner.startedAt {
                    // The clock keeps moving through long steps that print nothing.
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text("\(Int(provisioner.progress * 100))% · \(Self.clock(context.date.timeIntervalSince(started)))")
                            .monospacedDigit()
                    }
                }
            }
            .font(.system(size: 11))
            .foregroundColor(.secondary)
        }
    }

    private var detail: String {
        // Node.js is prepared before any package list exists.
        if provisioner.currentItem.isEmpty { return node.detail.isEmpty ? preferences.tr("Đang chuẩn bị…", "Preparing…") : node.detail }
        return provisioner.currentItem
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The strip above the terminal while tools install; tapping it shows every group.
struct ProvisionBanner: View {
    // Not private: that would make the generated initialiser private to this file.
    @ObservedObject var provisioner = AlpineProvisioner.shared
    @ObservedObject var preferences: EditorPreferences
    var open: () -> Void

    var body: some View {
        let palette = preferences.activePalette
        Button(action: open) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "shippingbox.fill")
                        .foregroundColor(Color(hex: palette.accent))
                    Text(provisioner.statusText)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(hex: palette.foreground))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                }
                ProvisionProgressDetail(preferences: preferences)
                Text(preferences.tr("Bạn vẫn dùng terminal được trong lúc cài.", "The terminal stays usable while this runs."))
                    .font(.system(size: 10))
                    .foregroundColor(Color(hex: palette.gutterForeground))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(hex: palette.accent).opacity(0.10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
