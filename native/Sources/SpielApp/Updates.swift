import Foundation
import Sparkle
import SpielCore

/// Sparkle with its standard windows, pointed at the feed of the chosen band.
/// Feeds and public key come from Info.plist (bundle.sh). SUEnableAutomaticChecks is
/// deliberately absent, so Sparkle asks once, on the second launch, whether to check
/// automatically.
@MainActor
final class Updates: NSObject, SPUUpdaterDelegate {
    private let settings: SpielSettings
    private(set) var controller: SPUStandardUpdaterController!
    /// The band the running (or last) check was started for. A switch can land while a
    /// feed is loading; that answer must not be taken for the new band's.
    private var checkedBand: UpdateBand?
    /// Downloaded by an automatic update and waiting for Spiel to quit.
    private var onQuit: UpdateBand.Version?
    /// Settings shows `notice`; called when it may have changed.
    var changed: () -> Void = {}

    init(settings: SpielSettings) {
        self.settings = settings
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    var band: UpdateBand { settings.updateBand }

    var notice: String? {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let short = info["CFBundleShortVersionString"] as? String,
              let build = (info["CFBundleVersion"] as? String).flatMap(Int.init) else { return nil }
        return band.notice(installed: .init(short: short, build: build), stable: settings.stableVersionSeen, onQuit: onQuit)
    }

    func setBand(_ band: UpdateBand) {
        guard band != self.band else { return }
        settings.updateBand = band
        DiagnosticLog.write("update band → \(band.rawValue)")
        changed()
        check()
    }

    /// Silent unless there is an update. While another check or update window is up,
    /// `didFinishUpdateCycleFor` does it afterwards.
    private func check() {
        guard !controller.updater.sessionInProgress else { return }
        controller.updater.checkForUpdatesInBackground()
    }

    // MARK: SPUUpdaterDelegate

    func feedURLString(for updater: SPUUpdater) -> String? {
        band.feedURL(info: Bundle.main.infoDictionary ?? [:])
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        checkedBand = band
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        guard checkedBand == .stable else { return }
        let versions = appcast.items.compactMap { item in
            Int(item.versionString).map { UpdateBand.Version(short: item.displayVersionString, build: $0) }
        }
        guard let newest = versions.max(by: { $0.build < $1.build }) else { return }
        settings.stableVersionSeen = newest
        changed()
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard checkedBand != band else { return }
        throw NSError(domain: "com.morehavoc.spiel.updates", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "You switched to \(band.label) while Spiel was checking.",
            NSLocalizedRecoverySuggestionErrorKey: "Spiel is checking \(band.label) now.",
        ])
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        onQuit = Int(item.versionString).map { .init(short: item.displayVersionString, build: $0) }
        changed()
        return false
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // Switched while this ran: the new band has not been checked yet.
        guard let checkedBand, checkedBand != band else { return }
        DispatchQueue.main.async { self.check() }
    }
}
