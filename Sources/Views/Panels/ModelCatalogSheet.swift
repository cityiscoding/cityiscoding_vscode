import SwiftUI

/// Model updates (automatic / manual) for every configured provider, including the Copilot / Cursor CLIs.
struct ModelCatalogSheet: View {
    @ObservedObject var catalog = ModelCatalogService.shared
    @ObservedObject var aiService: AIAgentService
    @Environment(\.dismiss) private var dismiss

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

            }
            .navigationTitle("Cập nhật model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
    }
}
