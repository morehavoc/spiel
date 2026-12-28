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
    private var check: UpdateBand.OwedCheck { didSet { settings.updateCheckPending = check.owed } }
    /// Downloaded from Dev by an automatic update and waiting for Spiel to quit.
    private var onQuit: UpdateBand.Version?
    /// Settings shows `notice`; called when it may have changed.
    var changed: () -> Void = {}

    init(settings: SpielSettings) {
        self.settings = settings
        check = .init(owed: settings.updateCheckPending)
        super.init()
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        checkIfPending()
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
        check.switched()
        checkIfPending()
    }

    /// Silent unless there is an update. Sparkle does one thing at a time: during another
    /// check, an open update window or its scheduling, the delegate calls below try again.
    /// With a Dev version waiting for Quit, Sparkle would only offer that one again, so
    /// Stable is checked at the next launch.
    private func checkIfPending() {
        guard check.due, !controller.updater.sessionInProgress else { return }
        guard band == .dev || onQuit == nil else { return }
        controller.updater.checkForUpdatesInBackground()
    }

    // MARK: SPUUpdaterDelegate

    func feedURLString(for updater: SPUUpdater) -> String? {
        band.feedURL(info: Bundle.main.infoDictionary ?? [:])
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        checkedBand = band
        check.started()
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        if checkedBand == band { check.loaded() }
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
        if checkedBand == .dev { onQuit = Int(item.versionString).map { .init(short: item.displayVersionString, build: $0) } }
        changed()
        return false
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        // Not later: Sparkle schedules its next check right after this, which counts as a session.
        checkIfPending()
    }

    func updater(_ updater: SPUUpdater, willScheduleUpdateCheckAfterDelay delay: TimeInterval) {
        DispatchQueue.main.async { self.checkIfPending() }
    }

    func updaterWillNotScheduleUpdateCheck(_ updater: SPUUpdater) {
        DispatchQueue.main.async { self.checkIfPending() }
    }
}
