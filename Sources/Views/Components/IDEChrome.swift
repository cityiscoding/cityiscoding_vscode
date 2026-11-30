import SwiftUI

/// The small pieces the app's bars are made of, so every bar has the same hit areas, weights and feedback.

/// A press is felt: the control dims and shrinks a little.
struct IDEPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// An icon in a header: 32×32 to tap, medium weight, named for VoiceOver.
struct IDEIconButton: View {
    let icon: String
    let label: String
    let color: Color
    var size: CGFloat = 14
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size, weight: .medium))
                .foregroundColor(color)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(IDEPressStyle())
        .accessibilityLabel(label)
    }
}

/// A chip of a context bar: one height, a quiet fill, colour only where it carries meaning (the icon, or the whole
/// chip when it is the active thing).
struct IDEChipLabel: View {
    let text: String
    var icon: String?
    let tint: Color
    let foreground: Color
    let fill: Color
    var highlighted = false
    var monospaced = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(tint)
            }
            Text(text)
                .font(.system(size: 11, weight: .medium, design: monospaced ? .monospaced : .default))
                .foregroundColor(highlighted ? tint : foreground)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Capsule().fill(highlighted ? tint.opacity(0.16) : fill))
        .overlay(Capsule().stroke(highlighted ? tint.opacity(0.4) : foreground.opacity(0.08), lineWidth: 0.8))
        .contentShape(Capsule())
    }
}
