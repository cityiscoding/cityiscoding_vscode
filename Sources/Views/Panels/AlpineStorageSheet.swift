import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Chooses where the Alpine root filesystem is stored so installed packages survive re-signing the IPA.
struct AlpineStorageSheet: View {
    @ObservedObject var storage = AlpineStorage.shared
    @ObservedObject var alpine = AlpineRuntimeService.shared
    @ObservedObject var persistence = AlpinePersistenceService.shared
    @ObservedObject var preferences: EditorPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var showFolderPicker = false

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    Label(storage.displayPath, systemImage: "externaldrive")
                        .font(.system(size: 13, weight: .semibold))
                    if storage.isMigrating { ProgressView() }
                    Button {
                        openInFiles(storage.rootDirectory)
                    } label: {
                        Label(preferences.tr("Mở thư mục này trong Files", "Open this folder in Files"), systemImage: "folder")
                    }
                    if !storage.message.isEmpty {
                        Text(storage.message).font(.system(size: 12)).foregroundColor(.secondary)
                    }
                    if !alpine.canChangeStorage {
                        Label(preferences.tr(
                            "Alpine đang chạy: thoát hẳn app, mở lại rồi đổi thư mục trước khi mở terminal.",
                            "Alpine is running: quit the app, reopen it, then change the folder before opening a terminal."
                        ), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12))
                        .foregroundColor(.orange)
                    }
                } header: {
                    Text(preferences.tr("Vị trí hiện tại", "Current location"))
                }

                Section {
                    if let usage = persistence.usage {
                        valueRow(preferences.tr("Dữ liệu Alpine trên ổ đĩa", "Alpine data on disk"),
                                 bytes(usage.dataBytes) + (usage.partial ? "+" : ""))
                        valueRow(preferences.tr("Siêu dữ liệu meta.db (+ nhật ký)", "meta.db metadata (+ log)"),
                                 bytes(usage.metaBytes + usage.walBytes))
                        if let free = usage.volumeFree, let total = usage.volumeTotal {
                            valueRow(preferences.tr("Bộ nhớ trống của máy", "Free device storage"), bytes(free) + " / " + bytes(total))
                        }
                    } else if persistence.isMeasuring {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(preferences.tr("Đang đo dung lượng…", "Measuring…")).font(.system(size: 13)).foregroundColor(.secondary)
                        }
                    }
                    valueRow(preferences.tr("Lần lưu gần nhất", "Last saved"), lastSavedText)
                    Button {
                        Task {
                            _ = await persistence.saveNow(reason: "manual")
                            await persistence.refreshUsage()
                        }
                    } label: {
                        Label(preferences.tr("Lưu ngay xuống ổ đĩa", "Save to disk now"), systemImage: "externaldrive.badge.checkmark")
                    }
                    .disabled(persistence.isSaving || alpine.state != .ready)
                    Toggle(isOn: $persistence.restoreSessions) {
                        Text(preferences.tr("Khôi phục tab terminal khi mở lại app", "Restore terminal tabs when the app reopens"))
                    }
                } header: {
                    Text(preferences.tr("Dữ liệu nằm ở đâu?", "Where does the data live?"))
                } footer: {
                    Text(preferences.tr(
                        "Mọi tệp trong Alpine (/root, /home, /usr, /opt, /tmp…) được ghi thẳng vào thư mục data/ trên ổ đĩa, không nằm trong RAM. Lệnh free chỉ cho biết RAM của máy (iOS luôn dùng gần hết RAM), còn df -h / mới là dung lượng ổ đĩa. Chỉ tiến trình đang chạy nằm trong RAM và sẽ dừng khi iOS đóng app; vì vậy Cityiscoding lưu các tab, thư mục và nội dung terminal để mở lại, đồng thời ép ghi xuống ổ đĩa mỗi khi app xuống nền (giống cách UTM lưu trạng thái máy ảo).",
                        "Every file inside Alpine (/root, /home, /usr, /opt, /tmp…) is written straight into the data/ folder on disk, never held in RAM. The free command only reports the device's RAM (iOS keeps it nearly full), while df -h / shows the disk. Only running processes live in RAM and they stop when iOS closes the app, so Cityiscoding saves your tabs, folders and terminal output to reopen them, and forces a write to disk whenever the app goes to the background (like UTM does for a VM)."
                    ))
                }

                Section {
                    option(.documents,
                           title: preferences.tr("Linux/Alpine — hiện trong Files (mặc định)", "Linux/Alpine — visible in Files (default)"),
                           detail: preferences.tr("Xem/sao lưu được trong Files › Trên iPhone này › Cityiscoding › Linux › Alpine: data/root, data/home, data/usr, data/opt và workspace/. Mọi thứ của Linux (Alpine, VMs, Files) nằm gọn trong thư mục Linux. Giữ nguyên khi cập nhật app cùng bundle ID.", "Browse/back up in Files › On My iPhone › Cityiscoding › Linux › Alpine: data/root, data/home, data/usr, data/opt and workspace/. Everything for Linux (Alpine, VMs, Files) lives inside the one Linux folder. Kept across updates with the same bundle ID."))
                    if !storage.fileSharingEnabled {
                        Label(preferences.tr(
                            "Bản đã ký này chưa bật “Chia sẻ tệp” nên Files chưa thấy thư mục 3012. Hãy bật Chia sẻ tệp khi ký (ESign) hoặc dùng thư mục tự chọn bên dưới.",
                            "This signed copy has no “File Sharing”, so Files cannot see the Cityiscoding folder. Enable File Sharing when signing (ESign) or use a custom folder below."
                        ), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12))
                        .foregroundColor(.orange)
                    }
                    option(.appSupport,
                           title: preferences.tr("Bộ nhớ trong app (ẩn khỏi Files)", "Inside the app (hidden from Files)"),
                           detail: preferences.tr("Không xem được trong Files và mất khi ký lại IPA với bundle ID khác.", "Not visible in Files and lost when the IPA is re-signed with another bundle ID."))
                    Button {
                        showFolderPicker = true
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Image(systemName: storage.location == .custom ? "checkmark.circle.fill" : "circle")
                                Text(preferences.tr("Thư mục dùng chung trong Files…", "Shared folder in Files…")).fontWeight(.semibold)
                            }
                            Text(preferences.tr(
                                "Chọn một thư mục trong “Trên iPhone này” (không dùng iCloud Drive). Dữ liệu nằm ngoài app nên vẫn còn sau khi ký lại bằng ESign/AltStore/Sideloadly, và bản ký mới chỉ cần chọn lại đúng thư mục này để dùng tiếp.",
                                "Pick a folder under “On My iPhone” (not iCloud Drive). Data lives outside the app, so it survives re-signing with ESign/AltStore/Sideloadly; the new copy just picks the same folder again."
                            ))
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        }
                    }
                    .disabled(!alpine.canChangeStorage || storage.isMigrating)
                } header: {
                    Text(preferences.tr("Nơi lưu dữ liệu Alpine", "Where Alpine data is stored"))
                } footer: {
                    Text(preferences.tr(
                        "Dữ liệu gồm toàn bộ gói đã cài (apk, pip…). Đừng chạy hai bản app cùng lúc trên một thư mục. Khi đổi nơi lưu, dữ liệu hiện có được chép sang; nếu thư mục đích đã có Alpine thì dùng lại luôn.",
                        "This holds every installed package (apk, pip…). Do not run two app copies on one folder at the same time. Changing location copies the existing install; if the target already has Alpine it is reused."
                    ))
                }
            }
            .navigationTitle(preferences.tr("Lưu trữ Alpine", "Alpine storage"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(preferences.tr("Xong", "Done")) { dismiss() }
                }
            }
        }
        .task { await persistence.refreshUsage() }
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let folder = urls.first else { return }
            Task { _ = await storage.switchLocation(to: .custom, folder: folder) }
        }
    }

    private var lastSavedText: String {
        guard let date = persistence.lastSaved else { return "—" }
        return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func valueRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.system(size: 13))
            Spacer()
            Text(value).font(.system(size: 13, design: .monospaced)).foregroundColor(.secondary)
        }
    }

    /// `shareddocuments://` opens the Files app at an absolute path (needs File Sharing for the app container).
    private func openInFiles(_ url: URL) {
        let encoded = url.path.addingPathPercentEncoding()
        if let link = URL(string: "shareddocuments://" + encoded) {
            UIApplication.shared.open(link)
        }
    }

    @ViewBuilder
    private func option(_ location: AlpineStorageLocation, title: String, detail: String) -> some View {
        Button {
            Task { _ = await storage.switchLocation(to: location) }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Image(systemName: storage.location == location ? "checkmark.circle.fill" : "circle")
                    Text(title).fontWeight(.semibold)
                }
                Text(detail).font(.system(size: 11.5)).foregroundColor(.secondary)
            }
        }
        .disabled(!alpine.canChangeStorage || storage.isMigrating)
    }
}

private extension String {
    func addingPathPercentEncoding() -> String {
        addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? self
    }
}
