import UIKit
import UniformTypeIdentifiers
import ObjectiveC

/// Fixes "pick a file in Files, tap Open, nothing happens" on sideloaded (ESign/AltStore/…) installs.
/// Same idea as LiveContainer's "Fix File Picker": open-in-place hands back security-scoped URLs that a
/// re-signed app is not allowed to use, so file pickers are switched to copy mode (the system copies the
/// file into the app sandbox) and `startAccessingSecurityScopedResource` never reports failure.
/// Folder pickers stay in open-in-place mode because a folder cannot be copied.
enum FilePickerFix {
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        swap(UIDocumentPickerViewController.self,
             #selector(UIDocumentPickerViewController.init(forOpeningContentTypes:asCopy:)),
             #selector(UIDocumentPickerViewController.a3012_init(forOpeningContentTypes:asCopy:)))
        swap(UIDocumentPickerViewController.self,
             #selector(UIDocumentPickerViewController.init(forOpeningContentTypes:)),
             #selector(UIDocumentPickerViewController.a3012_init(forOpeningContentTypes:)))
        swap(NSURL.self,
             #selector(NSURL.startAccessingSecurityScopedResource),
             #selector(NSURL.a3012_startAccessing))
    }

    private static func swap(_ cls: AnyClass, _ original: Selector, _ replacement: Selector) {
        guard let a = class_getInstanceMethod(cls, original),
              let b = class_getInstanceMethod(cls, replacement) else { return }
        method_exchangeImplementations(a, b)
    }

    static func wantsFolder(_ types: [UTType]) -> Bool {
        types.contains { $0.conforms(to: .folder) || $0.conforms(to: .directory) }
    }
}

extension UIDocumentPickerViewController {
    @objc func a3012_init(forOpeningContentTypes types: [UTType], asCopy: Bool) -> UIDocumentPickerViewController {
        // After the exchange this calls the ORIGINAL implementation.
        a3012_init(forOpeningContentTypes: types, asCopy: FilePickerFix.wantsFolder(types) ? asCopy : true)
    }

    @objc func a3012_init(forOpeningContentTypes types: [UTType]) -> UIDocumentPickerViewController {
        if FilePickerFix.wantsFolder(types) {
            return a3012_init(forOpeningContentTypes: types)
        }
        // Route through the (swizzled) copy initializer.
        return a3012_init(forOpeningContentTypes: types, asCopy: true)
    }
}

extension NSURL {
    @objc func a3012_startAccessing() -> Bool {
        _ = a3012_startAccessing()
        return true
    }
}
