import UIKit

/// The terminal's text in an ordinary iOS text view, where selecting and copying works like everywhere else:
/// drag the handles, "Select All", or copy a whole block with one button.
final class TerminalTextSheet: UIViewController {
    struct Content {
        /// The newest command and what it printed.
        var lastCommand: String
        /// What is on screen now.
        var screen: String
        /// The scrollback.
        var all: String
    }

    private let content: Content
    private let textView = UITextView()
    private let picker = UISegmentedControl(items: ["Lệnh cuối", "Màn hình", "Toàn bộ"])

    private init(content: Content) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    static func present(_ content: Content, from view: UIView) {
        let navigation = UINavigationController(rootViewController: TerminalTextSheet(content: content))
        navigation.overrideUserInterfaceStyle = .dark
        var top = view.window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        top?.present(navigation, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        picker.selectedSegmentIndex = content.lastCommand.isEmpty ? 1 : 0
        picker.addAction(UIAction { [weak self] _ in self?.showSelected() }, for: .valueChanged)
        navigationItem.titleView = picker
        navigationItem.leftBarButtonItem = UIBarButtonItem(primaryAction: UIAction(title: "Đóng") { [weak self] _ in
            self?.dismiss(animated: true)
        })
        navigationItem.rightBarButtonItem = UIBarButtonItem(primaryAction: UIAction(title: "Chép hết") { [weak self] _ in
            guard let self else { return }
            UIPasteboard.general.string = self.textView.text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            self.dismiss(animated: true)
        })

        textView.isEditable = false
        textView.isSelectable = true
        textView.alwaysBounceVertical = true
        textView.font = UIFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 16, right: 8)
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        showSelected()
    }

    private func showSelected() {
        switch picker.selectedSegmentIndex {
        case 0: textView.text = content.lastCommand.isEmpty ? "(chưa có lệnh nào)" : content.lastCommand
        case 1: textView.text = content.screen
        default: textView.text = content.all
        }
        // The newest output is at the end.
        textView.layoutIfNeeded()
        textView.scrollRangeToVisible(NSRange(location: max(0, (textView.text as NSString).length - 1), length: 1))
    }

    /// The last command line (`cityiscoding:…# cmd`) and its output, up to the next empty prompt.
    static func lastCommand(in transcript: String) -> String {
        let lines = transcript.components(separatedBy: "\n")
        // The app's prompt, a `user@host:dir#` prompt, or a bare `$ `; a "# comment" in the output is not one.
        let pattern = "^(cityiscoding:[^#$]*[#$] ?|[A-Za-z0-9_.-]+@[A-Za-z0-9_.-]+(:[^#$ ]*)?[#$] ?|\\$ )"
        func command(_ line: String) -> String? {
            guard let prompt = line.range(of: pattern, options: .regularExpression) else { return nil }
            return String(line[prompt.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard let start = lines.lastIndex(where: { !(command($0) ?? "").isEmpty }) else { return "" }
        var block = [lines[start]]
        for line in lines[(start + 1)...] {
            if command(line) != nil { break }
            block.append(line)
        }
        while block.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { block.removeLast() }
        return block.joined(separator: "\n")
    }
}
