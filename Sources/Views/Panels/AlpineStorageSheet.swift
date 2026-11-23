import SwiftUI
import UIKit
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
                    option(.documents,
                           title: preferences.tr("Documents/Alpine — hiện trong Files (mặc định)", "Documents/Alpine — visible in Files (default)"),
                           detail: preferences.tr("Xem/sao lưu được trong Files › Trên iPhone này › 3012 › Alpine: data/root, data/home, data/usr, data/opt và workspace/. Giữ nguyên khi cập nhật app cùng bundle ID.", "Browse/back up in Files › On My iPhone › 3012 › Alpine: data/root, data/home, data/usr, data/opt and workspace/. Kept across updates with the same bundle ID."))
                    if !storage.fileSharingEnabled {
                        Label(preferences.tr(
                            "Bản đã ký này chưa bật “Chia sẻ tệp” nên Files chưa thấy thư mục 3012. Hãy bật Chia sẻ tệp khi ký (ESign) hoặc dùng thư mục tự chọn bên dưới.",
                            "This signed copy has no “File Sharing”, so Files cannot see the 3012 folder. Enable File Sharing when signing (ESign) or use a custom folder below."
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
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let folder = urls.first else { return }
            Task { _ = await storage.switchLocation(to: .custom, folder: folder) }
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
