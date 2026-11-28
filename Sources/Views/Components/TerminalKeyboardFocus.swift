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
    /// True while the user hid the software keyboard but the terminal still has focus (ESC/TAB still work).
    @Published private(set) var keyboardParked = false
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
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue ?? .zero
            Task { @MainActor in TerminalKeyboardFocus.shared.update(keyboardFrame: frame) }
        })
    }

    private func update(keyboardFrame: CGRect) {
        let screen = UIScreen.main.bounds
        let overlap = max(0, screen.maxY - keyboardFrame.minY)
        let softKeyboard = overlap > 90 && keyboardFrame.minY < screen.maxY
        let typingInTerminal = isTerminalTyping(FirstResponderProbe.current())
        set(active: softKeyboard && typingInTerminal, height: softKeyboard ? overlap : 0)
        if softKeyboard { keyboardParked = false }
    }

    private func set(active: Bool, height: CGFloat) {
        if self.active != active { self.active = active }
        if abs(keyboardHeight - height) > 0.5 { keyboardHeight = height }
    }

    static func isTerminalTyping(_ responder: UIResponder?) -> Bool {
        var node: UIResponder? = responder
        while let cur = node {
            if cur is TerminalView { return true }
            node = cur.next
        }
        return false
    }

    private func isTerminalTyping(_ responder: UIResponder?) -> Bool {
        Self.isTerminalTyping(responder)
    }

    func focusedTerminalView() -> TerminalView? {
        var node: UIResponder? = FirstResponderProbe.current()
        while let cur = node {
            if let tv = cur as? TerminalView { return tv }
            node = cur.next
        }
        return AlpineTerminalManager.shared.selectedSession?.terminalView
    }

    /// Hide the software keyboard without dropping terminal focus (key row still sends ESC/TAB/^C).
    func hideSoftwareKeyboard() {
        guard let tv = focusedTerminalView() else {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            keyWindow()?.endEditing(true)
            return
        }
        if tv.inputView == nil {
            let dummy = UIView(frame: .zero)
            dummy.isUserInteractionEnabled = false
            dummy.backgroundColor = .clear
            tv.inputView = dummy
            tv.reloadInputViews()
        }
        keyboardParked = true
        set(active: false, height: 0)
    }

    func showSoftwareKeyboard() {
        guard let tv = focusedTerminalView() else { return }
        tv.inputView = nil
        tv.reloadInputViews()
        if !tv.isFirstResponder { tv.becomeFirstResponder() }
        keyboardParked = false
    }

    func toggleSoftwareKeyboard() {
        if keyboardHeight > 1 || (focusedTerminalView()?.inputView == nil && focusedTerminalView()?.isFirstResponder == true && !keyboardParked) {
            hideSoftwareKeyboard()
        } else {
            showSoftwareKeyboard()
        }
    }

    private func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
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
