import Foundation

/// The names System Settings → Privacy & Security uses, so Spiel never sends anyone
/// looking for a pane that is called something else on their Mac.
public enum PrivacyPane {
    /// The permission to type into other apps (`AXIsProcessTrusted`).
    /// - macOS 26 and older: "Accessibility".
    /// - macOS 27.0 to 27.2: "Device Control and Data Access" (read on 27.0.1);
    ///   "Accessibility" in System Settings is the assistive-features page there.
    /// - macOS 27.3: split in two; apps without Apple's assistive-technology
    ///   entitlement, like Spiel, are under "System & App Protection Override"
    ///   (support.apple.com/148830, not yet seen on a Mac).
    public static func typing(_ v: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        if v.majorVersion < 27 { return "Accessibility" }
        if v.majorVersion == 27, v.minorVersion < 3 { return "Device Control and Data Access" }
        return "System & App Protection Override"
    }

    /// General → this one; macOS 15 added "& Extensions".
    public static func loginItems(_ v: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        v.majorVersion < 15 ? "Login Items" : "Login Items & Extensions"
    }

    public static let microphone = "Microphone"
    public static let screenRecording = "Screen & System Audio Recording"
    public static let files = "Files & Folders"
}
