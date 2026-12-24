import Foundation
import UIKit

/// Keep audio: a meeting is recorded to a crash-safe stream in Application Support,
/// and its `.m4a` is put beside the transcript once the meeting is over. After Stop
/// that takes under a second. If Spiel was killed mid-meeting, or before the `.m4a`
/// was in place, the stream is still here and the next launch finishes it.
///
/// The stream's name is the recording's: `X.aac` becomes `Transcripts/X.m4a`, the name
/// already in the transcript's `audio:` line, so there is no other state to lose.
@MainActor
final class RecordingFinisher: ObservableObject {
    static let shared = RecordingFinisher()

    /// Bumped when a recording lands beside its transcript, so Home and an open transcript reload.
    @Published private(set) var finishedCount = 0
    /// Told when a recording could not be finished yet (its stream is kept for another try).
    var onFailure: ((String) -> Void)?

    private var running = false
    private var again = false
    /// The stream being recorded right now: never touched here.
    private var live: URL?
    /// Recordings whose transcript was deleted while they were being finished.
    private var discarded: Set<String> = []

    /// Out of backups (the finished recording is in them) and out of the Files app.
    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var url = base.appendingPathComponent("Spiel/Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    private static func stream(for recording: String) -> URL {
        folder.appendingPathComponent((recording as NSString).deletingPathExtension + ".aac")
    }

    // MARK: - During a meeting

    /// Starts recording a meeting. Returns the recorder and where its `.m4a` will be.
    func begin(title: String, startedAt: Date) throws -> (AudioRecorder, URL) {
        let base = String(TranscriptStore.fileName(title: title, startedAt: startedAt).dropLast(3))
        let fm = FileManager.default
        var name = base + ".m4a", n = 2
        // Two meetings with one title in the same minute must not share a file.
        while fm.fileExists(atPath: TranscriptStore.defaultFolder.appendingPathComponent(name).path)
            || fm.fileExists(atPath: Self.stream(for: name).path) {
            name = "\(base) (\(n)).m4a"; n += 1
        }
        let recorder = try AudioRecorder(url: Self.stream(for: name), kind: .recording)
        live = recorder.url
        discarded.remove(name)
        return (recorder, TranscriptStore.defaultFolder.appendingPathComponent(name))
    }

    /// The meeting is over and its recorder is closed.
    func end() {
        live = nil
        finishAll()
    }

    /// The meeting never started (no microphone): nothing worth keeping.
    func abandon(_ recorder: AudioRecorder) {
        live = nil
        recorder.finish()
        try? FileManager.default.removeItem(at: recorder.url)
    }

    // MARK: - Finishing

    /// Finishes every recording left in the folder except the one being made. Called
    /// after Stop, at launch, and when Spiel comes back to the foreground.
    func finishAll() {
        guard !running else { again = true; return }
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        let waiting = files.filter { $0.pathExtension == "aac" && $0.lastPathComponent != live?.lastPathComponent }
        guard !waiting.isEmpty else { return }
        running = true
        // Locking the phone right after Stop must not cut it short. If it does anyway,
        // the stream is still there for next time.
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask(withName: "Recording") {
            UIApplication.shared.endBackgroundTask(bg)
            bg = .invalid
        }
        Task {
            for stream in waiting { await finish(stream) }
            running = false
            if bg != .invalid { UIApplication.shared.endBackgroundTask(bg); bg = .invalid }
            if again { again = false; finishAll() }
        }
    }

    private func finish(_ stream: URL) async {
        let name = stream.deletingPathExtension().lastPathComponent + ".m4a"
        let destination = TranscriptStore.defaultFolder.appendingPathComponent(name)
        let started = Date()
        let result = await Task.detached {
            Result {
                try RecordingFile.finish(stream, to: destination) {
                    #if DEBUG
                    // Test hook: time to kill the app with the .m4a written but not in place.
                    if let d = Double(ProcessInfo.processInfo.environment["SPIEL_FINISH_DELAY"] ?? "") { Thread.sleep(forTimeInterval: d) }
                    #endif
                }
            }
        }.value
        if discarded.remove(name) != nil {
            try? FileManager.default.removeItem(at: stream)
            try? FileManager.default.removeItem(at: destination)
            return
        }
        switch result {
        case .success(let seconds):
            DiagnosticLog.write("recording finished: \(Int(seconds)) s of audio in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            finishedCount += 1
        case .failure(RecordingFile.FinishError.empty):
            DiagnosticLog.write("recording dropped: it held no audio")
            try? FileManager.default.removeItem(at: stream)
        case .failure(let error):
            DiagnosticLog.write("recording not finished, kept for another try: \((error as? RecordingFile.FinishError)?.description ?? ListenModel.logSafe(error))")
            onFailure?("A meeting's recording couldn't be saved yet. Check that this iPhone has free space; Spiel tries again each time you open it.")
        }
    }

    /// The transcript was deleted: its recording goes too, finished or not.
    func discard(_ recording: String) {
        let name = (recording as NSString).lastPathComponent
        let stream = Self.stream(for: name)
        if running, FileManager.default.fileExists(atPath: stream.path) { discarded.insert(name) }
        try? FileManager.default.removeItem(at: stream)
        try? FileManager.default.removeItem(at: TranscriptStore.defaultFolder.appendingPathComponent(name))
    }
}
