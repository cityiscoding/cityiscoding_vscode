import SwiftUI

/// Searchable model list for providers with hundreds of IDs (Cursor ~300).
/// A SwiftUI `Menu` / `Form` builds every row up front and freezes; this sheet uses `LazyVStack`.
struct AIModelPickerSheet: View {
    let title: String
    let models: [AIModelInfo]
    let selectedID: String
    var onSelect: (AIModelInfo) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    private var filtered: [AIModelInfo] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return models }
        return models.filter { ($0.id + " " + $0.displayName).lowercased().contains(q) }
    }

    var body: some View {
        CompatibleNavigationContainer {
            VStack(spacing: 0) {
                TextField("Tìm model (id hoặc tên)", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                Text("\(filtered.count) / \(models.count) model")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(filtered) { model in
                            Button {
                                onSelect(model)
                                dismiss()
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.displayName)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        if model.displayName != model.id {
                                            Text(model.id)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    if model.id == selectedID {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(.green)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 16)
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
    }
}
