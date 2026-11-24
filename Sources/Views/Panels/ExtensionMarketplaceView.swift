import SwiftUI

/// VS Code-style extension browser over Open VSX: search, sort, details with README and versions, install, update,
/// enable/disable and uninstall. Pushed from `ExtensionsManagerSheet`.
struct ExtensionMarketplaceView: View {
    @ObservedObject var manager: ExtensionManagerService
    @ObservedObject var store: ExtensionStoreService
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var market = ExtensionMarketplaceService.shared

    @State private var query = ""
    @State private var sort: ExtensionMarketplaceService.SortOrder = .relevance

    var body: some View {
        List {
            Section {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField(preferences.tr("Tìm extension trên Open VSX", "Search extensions on Open VSX"), text: $query)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .submitLabel(.search)
                        .onSubmit { market.search(query, sort: sort, debounce: false) }
                    if market.searching { ProgressView() }
                }
                Picker(preferences.tr("Sắp xếp", "Sort"), selection: $sort) {
                    Text(preferences.tr("Liên quan", "Relevance")).tag(ExtensionMarketplaceService.SortOrder.relevance)
                    Text(preferences.tr("Lượt tải", "Downloads")).tag(ExtensionMarketplaceService.SortOrder.downloadCount)
                    Text(preferences.tr("Đánh giá", "Rating")).tag(ExtensionMarketplaceService.SortOrder.rating)
                    Text(preferences.tr("Mới cập nhật", "Recently updated")).tag(ExtensionMarketplaceService.SortOrder.timestamp)
                }
                .pickerStyle(.segmented)
                if !market.message.isEmpty {
                    Text(market.message).font(.system(size: 12)).foregroundColor(.secondary)
                }
            } footer: {
                Text(preferences.tr(
                    "Open VSX là kho extension mở (dùng bởi VSCodium, Gitpod…). Cityiscoding cài bản dành cho Alpine arm64 của máy ảo terminal nếu có, nếu không thì bản linux-arm64 rồi bản chung.",
                    "Open VSX is the open extension registry (used by VSCodium, Gitpod…). Cityiscoding installs the Alpine arm64 build for the terminal VM when there is one, else linux-arm64, else the universal package."
                ))
            }

            Section {
                ForEach(market.results) { item in
                    NavigationLink(destination: ExtensionMarketplaceDetailView(namespace: item.namespace, name: item.name, preview: item,
                                                                               manager: manager, store: store, preferences: preferences)) {
                        MarketplaceRow(item: item, manager: manager, store: store, preferences: preferences)
                    }
                }
            }
        }
        .navigationTitle(preferences.tr("Tìm extension", "Find extensions"))
        .onChange(of: query) { value in market.search(value, sort: sort) }
        .onChange(of: sort) { value in market.search(query, sort: value, debounce: false) }
        .onAppear {
            if market.results.isEmpty { market.search(query, sort: sort, debounce: false) }
        }
    }
}

private struct MarketplaceRow: View {
    let item: MarketplaceExtension
    @ObservedObject var manager: ExtensionManagerService
    @ObservedObject var store: ExtensionStoreService
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var market = ExtensionMarketplaceService.shared

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            MarketplaceIcon(url: item.iconURL)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayName).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(verbatim: "\(item.namespace) · v\(item.version) · \(Self.count(item.downloadCount))")
                    .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                if !item.description.isEmpty {
                    Text(item.description).font(.system(size: 12)).foregroundColor(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            MarketplaceActionButton(namespace: item.namespace, name: item.name, latest: item.version,
                                    manager: manager, store: store, preferences: preferences)
        }
        .padding(.vertical, 2)
    }

    static func count(_ n: Int) -> String {
        switch n {
        case 1_000_000...: return String(format: "%.1fM ↓", Double(n) / 1_000_000)
        case 1_000...: return String(format: "%.0fK ↓", Double(n) / 1_000)
        default: return "\(n) ↓"
        }
    }
}

private struct MarketplaceIcon: View {
    let url: URL?
    var body: some View {
        Group {
            if let url {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Color.secondary.opacity(0.15)
                }
            } else {
                Image(systemName: "puzzlepiece.extension").resizable().scaledToFit().padding(6)
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: 38, height: 38)
        .cornerRadius(6)
    }
}

/// Install / Update / Installed, like the button on a VS Code marketplace entry.
private struct MarketplaceActionButton: View {
    let namespace: String
    let name: String
    let latest: String
    var version: String? = nil
    @ObservedObject var manager: ExtensionManagerService
    @ObservedObject var store: ExtensionStoreService
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var market = ExtensionMarketplaceService.shared

    private var id: String { "\(namespace).\(name)".lowercased() }
    private var installed: InstalledExtension? { manager.installed.first { $0.id == id } }

    var body: some View {
        if market.installingID == id {
            ProgressView()
        } else if let installed, version == nil,
                  latest.compare(installed.version, options: .numeric) != .orderedDescending {
            Text(preferences.tr("Đã cài", "Installed"))
                .font(.system(size: 11, weight: .semibold)).foregroundColor(.green)
        } else {
            Button {
                Task {
                    await market.install(namespace: namespace, name: name, version: version,
                                         manager: manager, store: store, preferences: preferences)
                }
            } label: {
                Text(installed == nil
                     ? preferences.tr("Cài", "Install")
                     : (version == nil ? preferences.tr("Cập nhật", "Update") : preferences.tr("Cài bản này", "Install this")))
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(6)
            }
            .buttonStyle(.borderless)
            .disabled(market.installingID != nil || manager.isBusy)
        }
    }
}

struct ExtensionMarketplaceDetailView: View {
    let namespace: String
    let name: String
    let preview: MarketplaceExtension?
    @ObservedObject var manager: ExtensionManagerService
    @ObservedObject var store: ExtensionStoreService
    @ObservedObject var preferences: EditorPreferences
    @ObservedObject private var market = ExtensionMarketplaceService.shared

    @State private var detail: MarketplaceDetail?
    @State private var readme = ""
    @State private var error = ""
    @State private var confirmRemove = false

    private var id: String { "\(namespace).\(name)".lowercased() }
    private var installed: InstalledExtension? { manager.installed.first { $0.id == id } }

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    MarketplaceIcon(url: detail?.item.iconURL ?? preview?.iconURL)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(detail?.item.displayName ?? preview?.displayName ?? name).font(.system(size: 17, weight: .bold))
                        Text(verbatim: "\(namespace).\(name)").font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
                        if let item = detail?.item ?? preview {
                            Text(verbatim: "v\(item.version) · \(MarketplaceRow.count(item.downloadCount))"
                                 + (item.rating.map { String(format: " · ★ %.1f", $0) } ?? ""))
                                .font(.system(size: 11)).foregroundColor(.secondary)
                        }
                    }
                }
                if let text = (detail?.item ?? preview)?.description, !text.isEmpty {
                    Text(text).font(.system(size: 13))
                }
                HStack(spacing: 12) {
                    MarketplaceActionButton(namespace: namespace, name: name, latest: detail?.item.version ?? preview?.version ?? "",
                                            manager: manager, store: store, preferences: preferences)
                    if let installed {
                        Toggle(preferences.tr("Bật", "Enabled"), isOn: Binding(
                            get: { installed.enabled },
                            set: { manager.setEnabled($0, id: installed.id, store: store, preferences: preferences) }
                        ))
                        .fixedSize()
                        Spacer()
                        Button(role: .destructive) { confirmRemove = true } label: {
                            Label(preferences.tr("Gỡ", "Uninstall"), systemImage: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                if let installed {
                    Text(preferences.tr("Đang cài v\(installed.version)", "Installed v\(installed.version)"))
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
                if !market.message.isEmpty, market.installingID != nil || !market.message.isEmpty {
                    Text(market.message).font(.system(size: 12)).foregroundColor(.secondary)
                }
            }

            if let detail {
                Section(preferences.tr("Thông tin", "Details")) {
                    row(preferences.tr("Bản cho nền tảng", "Platform build"), detail.targetPlatform)
                    if let engine = detail.engineVSCode { row("VS Code engine", engine) }
                    if let license = detail.license { row(preferences.tr("Giấy phép", "License"), license) }
                    if let by = detail.publishedBy { row(preferences.tr("Đăng bởi", "Published by"), by) }
                    if !detail.categories.isEmpty { row(preferences.tr("Danh mục", "Categories"), detail.categories.joined(separator: ", ")) }
                    if let repo = detail.repository, let url = URL(string: repo) {
                        Link(destination: url) { Label(repo, systemImage: "link").font(.system(size: 12)).lineLimit(1) }
                    }
                }
                if detail.versions.count > 1 {
                    Section(preferences.tr("Phiên bản khác", "Other versions")) {
                        ForEach(detail.versions.prefix(12), id: \.self) { version in
                            HStack {
                                Text(verbatim: "v\(version)").font(.system(size: 13, design: .monospaced))
                                if installed?.version == version {
                                    Text(preferences.tr("đang dùng", "current")).font(.system(size: 11)).foregroundColor(.green)
                                }
                                Spacer()
                                if installed?.version != version {
                                    MarketplaceActionButton(namespace: namespace, name: name, latest: version, version: version,
                                                            manager: manager, store: store, preferences: preferences)
                                }
                            }
                        }
                    }
                }
            }

            if !error.isEmpty {
                Section { Text(error).font(.system(size: 12)).foregroundColor(.orange) }
            }

            if !readme.isEmpty {
                Section("README") {
                    Text(Self.markdown(readme))
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle(detail?.item.displayName ?? preview?.displayName ?? name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            do {
                let info = try await market.detail(namespace: namespace, name: name)
                detail = info
                readme = await market.readme(info)
            } catch {
                self.error = error.localizedDescription
            }
        }
        .alert(isPresented: $confirmRemove) {
            Alert(
                title: Text(preferences.tr("Gỡ \(installed?.displayName ?? name)?", "Uninstall \(installed?.displayName ?? name)?")),
                message: Text(preferences.tr("Theme, snippet và tệp extension sẽ bị xóa.", "Its themes, snippets and files will be removed.")),
                primaryButton: .destructive(Text(preferences.tr("Gỡ", "Uninstall"))) {
                    manager.uninstall(id: id, store: store, preferences: preferences)
                },
                secondaryButton: .cancel()
            )
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title).font(.system(size: 12)).foregroundColor(.secondary)
            Spacer()
            Text(value).font(.system(size: 12)).multilineTextAlignment(.trailing)
        }
    }

    /// README as inline Markdown (headings and images are shown as plain text; long files are cut).
    static func markdown(_ raw: String) -> AttributedString {
        let text = String(raw.prefix(30_000))
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}
