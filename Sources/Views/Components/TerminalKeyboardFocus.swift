import UIKit
import SwiftTerm

/// Tracks "the software keyboard is up and a terminal (Alpine or SSH) is typing into it".
/// While that is true the IDE gives the terminal panel the whole height (editor and headers step aside), because on a
/// phone the keyboard leaves too little room and the prompt ended up hidden under the panel chrome.
@MainActor
final class TerminalKeyboardFocus: ObservableObject {
    static let shared = TerminalKeyboardFocus()

    @Published private(set) var active = false
    @Published private(set) var keyboardHeight: CGFloat = 0
    private var tokens: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { note in
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            Task { @MainActor in TerminalKeyboardFocus.shared.update(keyboardFrame: frame) }
        })
        tokens.append(center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in TerminalKeyboardFocus.shared.set(active: false, height: 0) }
        })
        tokens.append(center.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: .main) { note in
            // The responder may change after the frame notification (tab switch while the keyboard stays up).
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            Task { @MainActor in TerminalKeyboardFocus.shared.update(keyboardFrame: frame) }
        })
    }

    private func update(keyboardFrame: CGRect) {
        let screen = UIScreen.main.bounds
        let overlap = max(0, screen.maxY - keyboardFrame.minY)
        // With a hardware keyboard only the accessory row (~40 pt) is on screen: nothing to make room for.
        let softKeyboard = overlap > 90 && keyboardFrame.minY < screen.maxY
        let typingInTerminal = FirstResponderProbe.current() is TerminalView
        // Height is tracked for any software keyboard so the iPhone activity bar can sit above it
        // (GeometryReader does not shrink for the keyboard; without this the tab bar is under it).
        set(active: softKeyboard && typingInTerminal, height: softKeyboard ? overlap : 0)
    }

    private func set(active: Bool, height: CGFloat) {
        if self.active != active { self.active = active }
        if abs(keyboardHeight - height) > 0.5 { keyboardHeight = height }
    }
}

/// Finds the current first responder by sending an action to nil (it lands on the first responder).
@MainActor
enum FirstResponderProbe {
    static weak var found: UIResponder?

    static func current() -> UIResponder? {
        found = nil
        UIApplication.shared.sendAction(#selector(UIResponder.a3012_captureFirstResponder), to: nil, from: nil, for: nil)
        return found
    }
}

extension UIResponder {
    @objc func a3012_captureFirstResponder() {
        FirstResponderProbe.found = self
    }
}
