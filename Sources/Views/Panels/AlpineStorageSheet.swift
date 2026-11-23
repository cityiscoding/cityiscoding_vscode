import SwiftUI
import UniformTypeIdentifiers

/// Chooses where the Alpine root filesystem is stored so installed packages survive re-signing the IPA.
struct AlpineStorageSheet: View {
    @ObservedObject var storage = AlpineStorage.shared
    @ObservedObject var alpine = AlpineRuntimeService.shared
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
                    option(.appSupport,
                           title: preferences.tr("Bộ nhớ trong app (mặc định)", "Inside the app (default)"),
                           detail: preferences.tr("Nhanh nhất, nhưng mất khi ký lại IPA với bundle ID khác.", "Fastest, but lost when the IPA is re-signed with another bundle ID."))
                    option(.documents,
                           title: preferences.tr("Documents/Alpine (hiện trong Files)", "Documents/Alpine (visible in Files)"),
                           detail: preferences.tr("Xem/sao lưu được trong Files › Trên iPhone này › 3012. Giữ nguyên khi cập nhật app cùng bundle ID.", "Browse/back up in Files › On My iPhone › 3012. Kept across updates with the same bundle ID."))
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
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let folder = urls.first else { return }
            Task { _ = await storage.switchLocation(to: .custom, folder: folder) }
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
