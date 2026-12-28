import Foundation
import SpielCore

/// 2.13.x first-install fixes: messages with notifications off, permission names, the
/// download line, unreadable files.
extension SelfTest {
    static func firstInstallTests() async {
        print("\nFirst install — where a message goes")
        func route(_ a: Bool, _ s: Bool) -> String { "\(NoticeRoute.pick(authorized: a, alertsShown: s))" }
        expect(route(true, true), "notification", "notifications on: only the notification")
        expect(route(false, false), "window", "notifications refused or never answered: Spiel's own window")
        expect(route(true, false), "window", "allowed but with alerts set to None: nothing would appear, so the window")

        print("\nFirst install — the message window's queue")
        final class Flag { var on = false }
        let mic = Flag()
        var q = NoticeQueue<String>()
        expect(q.current?.title ?? "none", "none", "nothing to show at first")
        q.add(.init(title: "mic", body: "a", payload: "", solved: { mic.on }))
        q.add(.init(title: "file", body: "b", payload: "", solved: { false }))
        expect(q.current?.title ?? "none", "file", "the newest message is on screen")
        q.add(.init(title: "mic", body: "a2", payload: "", solved: { mic.on }))
        expect("\(q.count) \(q.current?.body ?? "")", "2 a2", "the same problem again replaces its message and comes to the front")
        expect("\(q.dropSolved())", "false", "nothing solved, nothing removed")
        mic.on = true
        expect("\(q.dropSolved()) \(q.current?.title ?? "none")", "true file", "a solved problem goes; the one before shows again")
        q.dismissCurrent()
        expect(q.current?.title ?? "none", "none", "closing the last one leaves nothing")
        q.dismissCurrent()
        expect("\(q.count)", "0", "closing with nothing there is harmless")

        print("\nFirst install — permission names per macOS version")
        func name(_ major: Int, _ minor: Int) -> String {
            PrivacyPane.typing(OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 1))
        }
        expect(name(14, 0), "Accessibility", "macOS 14")
        expect(name(26, 5), "Accessibility", "macOS 26")
        expect(name(27, 0), "Device Control and Data Access", "macOS 27.0")
        expect(name(27, 2), "Device Control and Data Access", "macOS 27.2")
        expect(name(27, 3), "System & App Protection Override", "macOS 27.3 splits it")
        expect(name(28, 0), "System & App Protection Override", "and later")
        // This Mac's own strings, where System Settings still keeps them in this form.
        let table = "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex/Contents/Resources/Localizable.loctable"
        if let all = NSDictionary(contentsOfFile: table), let en = all["en"] as? [String: Any], let own = en["ACCESSIBILITY"] as? String {
            expect(PrivacyPane.typing(), own, "matches System Settings on this Mac")
            if let screen = en["SCREENANDAUDIOCAPTURE"] as? String { expect(PrivacyPane.screenRecording, screen, "…and so does screen recording") }
            if let mic = en["MICROPHONE"] as? String { expect(PrivacyPane.microphone, mic, "…and the microphone") }
            if let files = en["FILE_ACCESS_COMBINED"] as? String { expect(PrivacyPane.files, files, "…and files") }
        } else {
            print("  – SKIPPED: this macOS keeps System Settings' strings elsewhere (nothing asserted)")
        }

        print("\nFirst install — the download line")
        expect(ModelLoadProgress.line(bytes: 0, fraction: 0.02, files: "1 of 9 files"), "2% · 1 of 9 files", "no \"Zero KB downloaded\"")
        expect(ModelLoadProgress.line(bytes: 123_400_000, fraction: 0.2, files: nil), "123.4 MB downloaded · 20%", "the size once there is one")
        expect(ModelLoadProgress.line(bytes: 0, fraction: nil, files: nil), "", "nothing known, nothing claimed")

        print("\nFirst install — a file that can't be read")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("spiel-fi-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func why(_ url: URL) async -> String {
            do { _ = try await AudioFileReader.read(url) { _ in }; return "read" } catch { return AudioFileReader.problem(error) }
        }
        let broken = dir.appendingPathComponent("broken.m4a")
        try? Data("not audio".utf8).write(to: broken)
        expect(await why(broken), "It's damaged, or not a sound or video format macOS can play.", "a broken file")
        expect(await why(dir.appendingPathComponent("gone.wav")), "The file isn't there any more.", "a file that is gone")
        try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: broken.path)
        expect(await why(broken), "Spiel isn't allowed to open it.", "a file without read permission")
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: broken.path)
    }
}
