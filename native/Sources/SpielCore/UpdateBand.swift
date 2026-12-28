import Foundation

/// Which releases this copy updates to (Settings → Updates). Every release goes to
/// Dev first; Stable gets one when it is promoted (RELEASING.md, "Two update bands").
public enum UpdateBand: String, CaseIterable, Sendable {
    case stable, dev

    public var label: String { self == .dev ? "Dev" : "Stable" }
    /// Added to names in About and the menu; nothing on Stable.
    public var suffix: String { self == .dev ? " (Dev)" : "" }

    public static let explanation = "Stable gets a version once it has been tested. Dev gets every version right away, so it may have bugs."

    /// Info.plist keys. Stable is Sparkle's own key with the address every copy
    /// before bands reads, so those copies are on Stable without knowing it.
    public static let stableFeedKey = "SUFeedURL"
    public static let devFeedKey = "SpielDevFeedURL"

    /// The feed to check, from the app's Info.plist. A bundle without a Dev feed
    /// falls back to Stable, never to nothing.
    public func feedURL(info: [String: Any]) -> String? {
        let stable = info[Self.stableFeedKey] as? String
        guard self == .dev, let dev = info[Self.devFeedKey] as? String, !dev.isEmpty else { return stable }
        return dev
    }

    /// A version as a feed names it. `build` is what Sparkle orders updates by.
    public struct Version: Equatable, Sendable {
        public let short: String
        public let build: Int
        public init(short: String, build: Int) { self.short = short; self.build = build }
    }

    /// The check a band switch owes. It is owed until the new band's feed has loaded, also
    /// over a relaunch (`owed` is kept in defaults), but tried once per launch and switch:
    /// offline it must not run in circles.
    public struct OwedCheck: Sendable {
        public private(set) var owed: Bool
        private var tried = false
        public init(owed: Bool) { self.owed = owed }
        public var due: Bool { owed && !tried }
        public mutating func switched() { owed = true; tried = false }
        /// A check of the current band began.
        public mutating func started() { tried = true }
        /// The current band's feed was read.
        public mutating func loaded() { owed = false }
    }

    /// The line under the switch when this copy is ahead of its band; nil otherwise.
    /// - stable: what the Stable feed offered when last read; nil = not read yet.
    /// - onQuit: a version already downloaded from Dev that Sparkle installs when Spiel quits.
    ///   Sparkle can't take that back, so after a switch to Stable it is said.
    public func notice(installed: Version, stable: Version?, onQuit: Version? = nil) -> String? {
        guard self == .stable else { return nil }
        if let onQuit, onQuit.build > installed.build, onQuit.build > stable?.build ?? 0 {
            return "\(onQuit.short) was already downloaded from Dev and installs when you quit Spiel. It stays until Stable catches up."
        }
        guard let stable, installed.build > stable.build else { return nil }
        return "You have \(installed.short), newer than Stable (\(stable.short)). It stays until Stable catches up."
    }
}
