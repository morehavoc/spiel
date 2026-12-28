import Foundation
import SpielCore

/// Stable and Dev updates: the choice, its default, the feed it reads and what is said
/// when a copy is ahead of Stable. The release side is tested by scripts/test-bands.sh.
extension SelfTest {

    static func updateBandTests() {
        print("\nUpdate bands — Stable and Dev")
        let suite = "spiel-selftest-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { expect("no defaults", "defaults", "temp UserDefaults suite"); return }
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SpielSettings(defaults: defaults)

        expect(settings.updateBand.rawValue, "stable", "a copy that never chose is on Stable")
        settings.updateBand = .dev
        expect(SpielSettings(defaults: UserDefaults(suiteName: suite)!).updateBand.rawValue, "dev", "the choice is kept")
        expect(defaults.string(forKey: "UpdateBand") ?? "nil", "dev", "…under a key and value that must not change between versions")
        settings.updateBand = .stable
        expect(settings.updateBand.rawValue, "stable", "and can be taken back")
        defaults.set("beta", forKey: "UpdateBand")
        expect(settings.updateBand.rawValue, "stable", "an unknown value is Stable, never Dev")

        expect(UpdateBand.stable.suffix + "|" + UpdateBand.dev.suffix, "| (Dev)", "only Dev is named in About and the menu")

        let info: [String: Any] = ["SUFeedURL": "https://x/stable.xml", "SpielDevFeedURL": "https://x/dev.xml"]
        expect(UpdateBand.stable.feedURL(info: info) ?? "nil", "https://x/stable.xml", "Stable reads the Stable feed")
        expect(UpdateBand.dev.feedURL(info: info) ?? "nil", "https://x/dev.xml", "Dev reads the Dev feed")
        expect(UpdateBand.dev.feedURL(info: ["SUFeedURL": "https://x/stable.xml"]) ?? "nil", "https://x/stable.xml", "an app without a Dev feed reads Stable on both")

        typealias V = UpdateBand.Version
        let v1 = V(short: "2.13.0", build: 25), v2 = V(short: "2.13.1", build: 26), v3 = V(short: "2.13.2", build: 27)
        expect(UpdateBand.stable.notice(installed: v2, stable: v1) ?? "nil",
               "You have 2.13.1, newer than Stable (2.13.0). It stays until Stable catches up.",
               "ahead of Stable: says it stays, nothing older is installed")
        expect(UpdateBand.stable.notice(installed: v1, stable: v1) ?? "nil", "nil", "level with Stable: nothing to say")
        expect(UpdateBand.stable.notice(installed: v1, stable: v2) ?? "nil", "nil", "Stable has passed it: nothing to say, it updates")
        expect(UpdateBand.stable.notice(installed: v2, stable: nil) ?? "nil", "nil", "Stable not read yet: no claim about it")
        expect(UpdateBand.dev.notice(installed: v2, stable: v1) ?? "nil", "nil", "on Dev, being ahead of Stable is normal")
        expect(UpdateBand.stable.notice(installed: V(short: "2.9.0", build: 9), stable: V(short: "2.10.0", build: 10)) ?? "nil", "nil",
               "builds are compared as numbers (9 is older than 10)")
        expect(UpdateBand.stable.notice(installed: v2, stable: v1, onQuit: v3) ?? "nil",
               "2.13.2 was already downloaded from Dev and installs when you quit Spiel. It stays until Stable catches up.",
               "a Dev update already waiting for Quit is said")
        expect(UpdateBand.stable.notice(installed: v2, stable: nil, onQuit: v3)?.prefix(6).description ?? "nil", "2.13.2", "…also before Stable was read")
        expect(UpdateBand.stable.notice(installed: v1, stable: v2, onQuit: v2) ?? "nil", "nil", "a waiting Stable update needs no word")

        settings.updateCheckPending = true
        expect(SpielSettings(defaults: UserDefaults(suiteName: suite)!).updateCheckPending ? "kept" : "lost", "kept", "a check owed after a switch survives a quit")
        func state(_ c: UpdateBand.OwedCheck) -> String { (c.owed ? "owed" : "settled") + (c.due ? ", due" : "") }
        var check = UpdateBand.OwedCheck(owed: false)
        expect(state(check), "settled", "no switch: no check of its own")
        check.switched()
        expect(state(check), "owed, due", "a switch owes a check")
        check.started()
        expect(state(check), "owed", "started, feed not read (offline): still owed, but not tried in circles")
        expect(state(.init(owed: check.owed)), "owed, due", "…and tried again at the next launch")
        check.switched()
        expect(state(check), "owed, due", "a switch during a check owes a new one")
        check.started(); check.loaded()
        expect(state(check), "settled", "the new band's feed was read: settled")
        expect(settings.stableVersionSeen.map(\.short) ?? "nil", "nil", "Stable's version is unknown until the feed was read")
        settings.stableVersionSeen = v1
        expect(settings.stableVersionSeen == v1 ? "same" : "differs", "same", "…and remembered over a relaunch")
        defaults.set(["2.13.0", "x"], forKey: "UpdateStableVersionSeen")
        expect(settings.stableVersionSeen.map(\.short) ?? "nil", "nil", "a damaged one reads as unknown")

        updateBandSourceRules()
    }

    /// The rules that keep a Dev release away from Stable copies, checked in the sources.
    private static func updateBandSourceRules() {
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        while dir.path != "/", !FileManager.default.fileExists(atPath: dir.appendingPathComponent("scripts/bands.sh").path) { dir.deleteLastPathComponent() }
        func read(_ rel: String) -> String? { try? String(contentsOf: dir.appendingPathComponent(rel), encoding: .utf8) }
        guard let bundle = read("scripts/bundle.sh"), let release = read("scripts/release.sh"),
              let yml = read("../.github/workflows/release.yml"), let promote = read("../.github/workflows/promote.yml") else {
            print("  – SKIPPED: sources not found above this binary (nothing asserted)")
            return
        }
        expect(bundle.contains("<key>SUFeedURL</key>\n    <string>https://github.com/morehavoc/spiel/releases/latest/download/appcast.xml</string>") ? "ok" : "changed", "ok",
               "the Stable feed is still the address every older copy reads")
        expect(bundle.contains("<key>SpielDevFeedURL</key>\n    <string>https://github.com/morehavoc/spiel/releases/download/dev-feed/appcast.xml</string>") ? "ok" : "missing", "ok",
               "the app carries the Dev feed's fixed address")
        let creates = release.components(separatedBy: "gh release create").dropFirst()
        expect(creates.allSatisfy { $0.prefix(200).contains("--prerelease") } && !release.contains("--latest") ? "ok" : "latest", "ok",
               "release.sh only ever creates pre-releases")
        expect(yml.contains("needs: guard") && yml.contains("bands.sh guard") && !yml.contains("promote \"") ? "ok" : "missing", "ok",
               "nothing is built before the guard, and the release workflow never promotes")
        let lock = "    concurrency:\n      group: spiel-feeds\n      queue: max\n"
        let guardJob = yml.components(separatedBy: "\n  guard:\n").last?.components(separatedBy: "\n  release:\n").first ?? ""
        expect(yml.contains(lock) && promote.contains(lock) && !yml.contains("\nconcurrency:") && !guardJob.contains("concurrency:") ? "ok" : "wrong", "ok",
               "the Dev feed and Promote take turns, none is dropped, and the guard waits for nobody")
        expect(promote.contains("workflow_dispatch:") && !promote.contains("release:\n") && !promote.contains("secrets.") ? "ok" : "wrong", "ok",
               "promoting is only started by hand and holds no signing keys")
    }
}
