import SwiftUI

/// The running clone with its stage and percentage, or why the last one failed.
struct CloneStatusCard: View {
    let status: CloneStatus
    var onDismiss: () -> Void
    @State private var showDetails = false

    // Written out: with a private property the generated initialiser would be private too.
    init(status: CloneStatus, onDismiss: @escaping () -> Void) {
        self.status = status
        self.onDismiss = onDismiss
    }

    private var failed: Bool { status.error != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: failed ? "exclamationmark.triangle.fill" : "icloud.and.arrow.down")
                    .foregroundColor(failed ? .orange : .accentColor)
                Text(failed ? "Chưa clone được \(status.repo)" : status.repo)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if failed {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .accessibilityLabel("Đóng thông báo")
                } else if let fraction = status.fraction {
                    Text("\(Int(fraction * 100))%")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                }
            }
            if let error = status.error {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)
                    .lineLimit(showDetails ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                Button(showDetails ? "Thu gọn" : "Xem chi tiết") { showDetails.toggle() }
                    .font(.system(size: 11.5, weight: .semibold))
                    .buttonStyle(.borderless)
            } else {
                if let fraction = status.fraction {
                    ProgressView(value: fraction).animation(.linear(duration: 0.25), value: fraction)
                } else {
                    ProgressView().frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(status.detail.isEmpty ? status.stage : status.stage + " · " + status.detail)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((failed ? Color.orange : Color.accentColor).opacity(0.12))
        .cornerRadius(8)
    }
}
