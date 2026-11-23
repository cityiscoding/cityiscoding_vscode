import SwiftUI

/// Notification shown when the app is entered with JIT active (debugger / StikDebug attached, or JIT entitlement).
struct JITBannerOverlay: View {
    @ObservedObject var jit = JITStatusService.shared
    @ObservedObject var pip = AppPiPService.shared
    @ObservedObject var preferences: EditorPreferences

    var body: some View {
        Group {
            if let banner = jit.banner {
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(preferences.tr("Chế độ JIT đang bật", "JIT mode is on"))
                                .font(.system(size: 13.5, weight: .bold))
                            Text(detail(for: banner))
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Button {
                            jit.dismissBanner()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.secondary)
                                .padding(4)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.green.opacity(0.45), lineWidth: 1))
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .onTapGesture { jit.dismissBanner() }
                    Spacer(minLength: 0)
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: jit.banner)
    }

    private func detail(for banner: JITStatusService.Banner) -> String {
        let how: String
        switch banner.state {
        case .entitled:
            how = preferences.tr("JIT khả dụng nhờ entitlement.", "JIT is available through the entitlement.")
        default:
            how = preferences.tr("Đã có debugger/JIT enabler gắn vào app.", "A debugger / JIT enabler is attached to the app.")
        }
        guard pip.isSupported, pip.autoEnabled else { return how }
        let tail = preferences.tr(" Rời app sẽ tự thu nhỏ thành PiP (thử nghiệm).", " Leaving the app opens a PiP window (experimental).")
        return how + tail
    }
}
