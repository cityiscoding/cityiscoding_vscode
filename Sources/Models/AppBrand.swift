import Foundation

/// The app's visible name. Internal identifiers (UserDefaults keys "3012.*", the `3012sync` URL scheme, guest paths
/// such as /opt/3012-ext, the `@@3012` extension-host protocol) keep their old spelling on purpose: renaming them
/// would orphan saved settings and break the VS Code companion and existing virtual machines.
public enum AppBrand {
    public static var name: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "Cityiscoding"
    }
}
