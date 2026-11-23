import SwiftUI

/// Model updates (automatic / manual) and the Cursor model catalogue, similar to Cursor's model settings.
struct ModelCatalogSheet: View {
    @ObservedObject var catalog = ModelCatalogService.shared
    @ObservedObject var aiService: AIAgentService
    @Environment(\.dismiss) private var dismiss
    @State private var cursorKey = ""
    @State private var search = ""
    @State private var revealKey = false

    var body: some View {
        CompatibleNavigationContainer {
            List {
                Section {
                    Toggle("Tự động cập nhật danh sách model", isOn: $catalog.autoUpdate)
                    if catalog.autoUpdate {
                        Picker("Tần suất", selection: $catalog.interval) {
                            ForEach(ModelCatalogService.Interval.allCases) { interval in
                                Text(interval.title).tag(interval)
                            }
                        }
                    }
                    Button {
                        Task { await catalog.updateAll(aiService: aiService) }
                    } label: {
                        HStack {
                            Label("Cập nhật tất cả ngay", systemImage: "arrow.clockwise")
                            Spacer()
                            if catalog.isUpdating { ProgressView() }
                        }
                    }
                    .disabled(catalog.isUpdating)
                    if !catalog.message.isEmpty {
                        Text(catalog.message).font(.caption).foregroundColor(.secondary)
                    }
                    if let last = catalog.lastAllUpdate {
                        Text("Lần cập nhật gần nhất: \(last.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                } header: {
                    Text("Cập nhật model")
                } footer: {
                    Text("Danh sách model của từng nhà cung cấp được tải lại theo lịch (hoặc khi bạn bấm cập nhật), nên model mới xuất hiện mà không cần cập nhật app. Cấu hình ở chế độ “Mới nhất” tự chuyển sang model mới.")
                }

                Section {
                    HStack {
                        Group {
                            if revealKey {
                                TextField("Cursor API Key", text: $cursorKey)
                            } else {
                                SecureField("Cursor API Key", text: $cursorKey)
                            }
                        }
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 13, design: .monospaced))
                        Button {
                            revealKey.toggle()
                        } label: {
                            Image(systemName: revealKey ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                    }
                    Button {
                        catalog.cursorAPIKey = cursorKey
                        Task { await catalog.updateCursorCatalog() }
                    } label: {
                        HStack {
                            Label("Lưu khóa & tải danh mục Cursor", systemImage: "square.and.arrow.down")
                            Spacer()
                            if catalog.isUpdating { ProgressView() }
                        }
                    }
                    .disabled(catalog.isUpdating || cursorKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let date = catalog.cursorUpdatedAt {
                        Text("\(catalog.cursorModels.count) model • cập nhật \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                } header: {
                    Text("Danh mục model của Cursor")
                } footer: {
                    Text("Lấy API key trong Cursor Dashboard. App gọi API chính thức GET api.cursor.com/v0/models. Cursor không có endpoint chat công khai, nên danh mục này dùng để chọn đúng tên model cho cấu hình AI đang dùng (cổng/gateway hoặc nhà cung cấp hỗ trợ tên đó).")
                }

                if !catalog.cursorModels.isEmpty {
                    Section {
                        TextField("Tìm model…", text: $search)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        ForEach(filteredModels.prefix(300)) { model in
                            Button {
                                if let active = aiService.activeProfile {
                                    aiService.selectFixedModel(model.id, for: active.id)
                                }
                            } label: {
                                HStack {
                                    Text(model.id)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .foregroundColor(.primary)
                                    Spacer()
                                    if let active = aiService.activeProfile,
                                       active.selectionMode == .fixed, active.fixedModelID == model.id {
                                        Image(systemName: "checkmark").foregroundColor(.green)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text("Chạm để dùng cho cấu hình “\(aiService.activeProfile?.name ?? "—")”")
                    }
                }
            }
            .navigationTitle("Cập nhật & danh mục model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
            .onAppear { cursorKey = catalog.cursorAPIKey }
        }
    }

    private var filteredModels: [AIModelInfo] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return catalog.cursorModels }
        return catalog.cursorModels.filter { $0.id.lowercased().contains(q) }
    }
}
