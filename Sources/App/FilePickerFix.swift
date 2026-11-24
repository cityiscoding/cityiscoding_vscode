import UIKit
import UniformTypeIdentifiers
import ObjectiveC

/// Fixes "pick a file in Files, tap Open, nothing happens" on sideloaded (ESign/AltStore/…) installs.
/// Same idea as LiveContainer's "Fix File Picker": open-in-place hands back security-scoped URLs that a
/// re-signed app is not allowed to use, so file pickers are switched to copy mode (the system copies the
/// file into the app sandbox) and `startAccessingSecurityScopedResource` never reports failure.
/// Folder pickers stay in open-in-place mode because a folder cannot be copied; instead, like LiveContainer,
/// a folder-only picker is forced into multiple selection: in single-selection folder mode a re-signed app gets a
/// disabled "Open" button, while in selection mode the user ticks the folder and "Open" works.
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
        swap(UIDocumentPickerViewController.self,
             #selector(setter: UIDocumentPickerViewController.allowsMultipleSelection),
             #selector(UIDocumentPickerViewController.a3012_setAllowsMultipleSelection(_:)))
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

    /// Only folders can be picked (no files): the case where "Open" stays disabled.
    static func folderOnly(_ types: [UTType]) -> Bool {
        !types.isEmpty && types.allSatisfy { $0.conforms(to: .folder) || $0.conforms(to: .directory) }
    }

    static var forcedMultiSelectKey: UInt8 = 0

    static func forceMultipleSelection(_ picker: UIDocumentPickerViewController) {
        objc_setAssociatedObject(picker, &forcedMultiSelectKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        // After the exchange this calls the original setter.
        picker.a3012_setAllowsMultipleSelection(true)
    }
}

extension UIDocumentPickerViewController {
    @objc func a3012_init(forOpeningContentTypes types: [UTType], asCopy: Bool) -> UIDocumentPickerViewController {
        // After the exchange this calls the ORIGINAL implementation.
        let picker = a3012_init(forOpeningContentTypes: types, asCopy: FilePickerFix.wantsFolder(types) ? asCopy : true)
        if FilePickerFix.folderOnly(types) { FilePickerFix.forceMultipleSelection(picker) }
        return picker
    }

    @objc func a3012_init(forOpeningContentTypes types: [UTType]) -> UIDocumentPickerViewController {
        if FilePickerFix.wantsFolder(types) {
            let picker = a3012_init(forOpeningContentTypes: types)
            if FilePickerFix.folderOnly(types) { FilePickerFix.forceMultipleSelection(picker) }
            return picker
        }
        // Route through the (swizzled) copy initializer.
        return a3012_init(forOpeningContentTypes: types, asCopy: true)
    }
}

extension UIDocumentPickerViewController {
    /// Folder-only pickers keep multiple selection on, whatever the app (or SwiftUI's fileImporter) sets later.
    @objc func a3012_setAllowsMultipleSelection(_ allows: Bool) {
        let forced = (objc_getAssociatedObject(self, &FilePickerFix.forcedMultiSelectKey) as? Bool) == true
        a3012_setAllowsMultipleSelection(forced ? true : allows)
    }
}

extension NSURL {
    @objc func a3012_startAccessing() -> Bool {
        _ = a3012_startAccessing()
        return true
    }
}
