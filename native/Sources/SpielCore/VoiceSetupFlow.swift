import Combine
import Foundation

/// The order of events behind the Mac's Your Voice window. No UI and no hardware in
/// here (the microphone, the speaker model and the profile file are passed in), so
/// selftest can drive it.
///
/// Until 2.12 Start loaded the speaker model before it opened the microphone.
/// Christopher, 2026-12-28: "I started talking, but then like 10 seconds later it was
/// like oh listening now". Recording needs only the microphone, so:
///
/// - the model loads in the background from the moment the window opens, and is waited
///   for after the reading, not before it;
/// - `.recording` ("Speak now") begins only once the microphone delivers sound, and
///   nothing heard before that is used;
/// - the reading stays in memory (about 2 MB, never on disk). If the model fails, it is
///   kept until Try Again, so he doesn't have to read twice;
/// - the saved profile is only ever replaced by a new good one.
@MainActor
public final class VoiceSetupFlow: ObservableObject {

    public enum Phase: Equatable, Sendable {
        case idle
        /// Start was clicked; the microphone isn't delivering yet. Don't speak.
        case waiting(askingPermission: Bool)
        case recording
        /// The reading is over. `modelReady` is false while the speaker model still loads.
        case learning(modelReady: Bool)
        case saved
        case failed(Problem)
    }

    public enum Problem: Equatable, Sendable {
        case busy, noPermission, micFailed, micSilent, micStopped
        /// The reading is kept: Try Again doesn't mean reading again.
        case modelFailed, analysisFailed, saveFailed
        case rejected(VoiceProfile.EnrollError)

        public var message: String {
            switch self {
            case .busy: return "Spiel is using the microphone for something else. Stop Listen or dictation, then try again."
            case .noPermission: return "Spiel isn't allowed to use the microphone. Turn it on in System Settings → Privacy & Security → Microphone, then try again."
            case .micFailed: return "The microphone didn't start. Check that one is connected and chosen in Spiel's Settings, then try again."
            case .micSilent: return "The microphone started but sent no sound. Check it, or choose another one in Spiel's Settings, then try again."
            case .micStopped: return "The microphone stopped partway through. Check that it's still connected, then read the text again."
            case .modelFailed: return "Spiel heard you, but the speaker model (about 21 MB) didn't download. Check the internet connection and click Try Again. You don't need to read it again."
            case .analysisFailed: return "Spiel heard you, but couldn't work out your voice. Click Try Again. You don't need to read it again."
            case .saveFailed: return "Spiel learned your voice, but couldn't save it to this Mac's disk. Click Try Again. You don't need to read it again."
            case .rejected(let e): return e.description
            }
        }

        /// Try Again works on the reading already made.
        public var keepsReading: Bool {
            switch self {
            case .modelFailed, .analysisFailed, .saveFailed: return true
            default: return false
            }
        }

        /// One of each, so the window can reserve room for the longest.
        public static let all: [Problem] = [
            .busy, .noPermission, .micFailed, .micSilent, .micStopped, .modelFailed, .analysisFailed, .saveFailed,
            .rejected(.noSpeech), .rejected(.tooShort(seconds: 7)), .rejected(.mixed(share: 0.55)),
        ]
    }

    /// Everything outside the flow.
    public struct Environment: Sendable {
        public var authorized: @Sendable () -> Bool
        public var requestAccess: @Sendable () async -> Bool
        /// Opens the microphone (may block; never called on the main thread) and
        /// returns its name. The handler gets 16 kHz mono on the audio thread.
        public var openMicrophone: @Sendable (_ deviceUID: String?, _ handler: @escaping @Sendable ([Float]) -> Void) throws -> String?
        public var closeMicrophone: @Sendable () -> Void
        /// Loads (first time: downloads) the speaker model. Returns at once when loaded.
        public var prepareModel: @Sendable () async throws -> Void
        public var modelReady: @Sendable () async -> Bool
        public var enroll: @Sendable ([Float]) async throws -> Result<VoiceProfile, VoiceProfile.EnrollError>
        public var loadProfile: @Sendable () -> VoiceProfile?
        public var saveProfile: @Sendable (VoiceProfile) throws -> Void
        public var deleteProfile: @Sendable () -> Void

        public init(authorized: @escaping @Sendable () -> Bool,
                    requestAccess: @escaping @Sendable () async -> Bool,
                    openMicrophone: @escaping @Sendable (String?, @escaping @Sendable ([Float]) -> Void) throws -> String?,
                    closeMicrophone: @escaping @Sendable () -> Void,
                    prepareModel: @escaping @Sendable () async throws -> Void,
                    modelReady: @escaping @Sendable () async -> Bool,
                    enroll: @escaping @Sendable ([Float]) async throws -> Result<VoiceProfile, VoiceProfile.EnrollError>,
                    loadProfile: @escaping @Sendable () -> VoiceProfile?,
                    saveProfile: @escaping @Sendable (VoiceProfile) throws -> Void,
                    deleteProfile: @escaping @Sendable () -> Void) {
            self.authorized = authorized; self.requestAccess = requestAccess
            self.openMicrophone = openMicrophone; self.closeMicrophone = closeMicrophone
            self.prepareModel = prepareModel; self.modelReady = modelReady; self.enroll = enroll
            self.loadProfile = loadProfile; self.saveProfile = saveProfile; self.deleteProfile = deleteProfile
        }
    }

    public struct Timing: Sendable {
        /// How often the window is updated.
        public var tick = 0.05
        /// A microphone waking up (Bluetooth) sends exact zeros first: wait this long
        /// for real sound, then go anyway (some send zeros whenever nobody speaks).
        public var zerosGrace = 1.5
        /// No buffers at all for this long after opening: it isn't going to work.
        public var firstBuffer = 6.0
        /// Buffers stopped mid-reading for this long. A change of microphone restarts
        /// capture in about a second.
        public var stall = 4.0
        public init() {}
    }

    /// The text takes 19 to 28 s at 130 to 190 words a minute. It used to stop at 20,
    /// mid-sentence for a slower reader. Done ends it earlier.
    nonisolated public static let maxSeconds = 30.0
    /// Done works from here: the least speech a profile needs, plus some pauses.
    nonisolated public static let minSeconds = VoiceProfile.minSpeechSeconds + 2
    /// A profile from less speech than this is saved, but the window says it's short.
    nonisolated public static let fullReadingSeconds = 14.0

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var profile: VoiceProfile?
    /// 0…1, how loud he is right now.
    @Published public private(set) var level: Float = 0
    /// Seconds recorded since "Speak now", counted from the sound itself.
    @Published public private(set) var elapsed = 0.0
    /// Nothing like a voice for the first few seconds of the recording.
    @Published public private(set) var hearsNothing = false
    public private(set) var microphoneName: String?

    /// The app must not be listening while this records (same microphone).
    public var canStart: () -> Bool = { true }
    public var preferredDeviceUID: () -> String? = { nil }
    public var log: (String) -> Void = { DiagnosticLog.write("voice setup: \($0)") }

    private let env: Environment
    private let timing: Timing
    /// Bumped by every start, cancel and close: work begun under an older number
    /// finds out it is stale and undoes itself.
    private var attempt = 0
    private var inbox: SampleInbox?
    /// The latest microphone opening. A new one waits for it, so two can't overlap.
    private var opening: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var reading: [Float]?

    public init(environment: Environment, timing: Timing = Timing()) {
        env = environment
        self.timing = timing
        profile = environment.loadProfile()
    }

    public var isBusy: Bool {
        switch phase {
        case .waiting, .recording, .learning: return true
        default: return false
        }
    }

    public var canFinish: Bool { phase == .recording && elapsed >= Self.minSeconds }

    // MARK: - The window

    /// Opening the window: show what is saved now, and start on the model.
    public func windowOpened() {
        if !isBusy { profile = env.loadProfile() }
        warmModel()
    }

    /// Closing it, by whichever button: the microphone goes off. A finished reading is
    /// still learned and saved; the window says so when it is opened again.
    public func windowClosed() {
        if case .learning = phase { return }
        cancel()
    }

    /// A failure here is not shown: after the reading it is tried again, and that counts.
    private func warmModel() {
        let env = env, log = log
        Task {
            if await env.modelReady() { return }
            let t0 = Date()
            do {
                try await env.prepareModel()
                log("speaker model ready in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
            } catch { log("speaker model did not load yet: \(error)") }
        }
    }

    // MARK: - Recording

    public func start() {
        guard !isBusy else { return }
        reading = nil
        guard canStart() else { phase = .failed(.busy); return }
        attempt += 1
        let mine = attempt
        level = 0; elapsed = 0; hearsNothing = false
        let ask = !env.authorized()
        phase = .waiting(askingPermission: ask)
        warmModel()
        let previous = opening
        opening = Task {
            await previous?.value
            guard mine == attempt else { return }
            if ask {
                let granted = await env.requestAccess()
                guard mine == attempt else { return }
                guard granted else { fail(.noPermission); return }
                phase = .waiting(askingPermission: false)
            }
            let box = SampleInbox(limit: Int(Self.maxSeconds * AudioCapture.sampleRate))
            let env = env, uid = preferredDeviceUID(), t0 = Date()
            let opened = await Task.detached { Result { try env.openMicrophone(uid) { box.take($0) } } }.value
            guard mine == attempt else {
                // Cancelled or closed while it was opening.
                if case .success = opened { env.closeMicrophone() }
                return
            }
            switch opened {
            case .failure(let error):
                log("microphone didn't start: \(error)")
                fail(.micFailed)
            case .success(let name):
                microphoneName = name
                inbox = box
                log("microphone open in \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                watch(box, openedAt: Date(), attempt: mine)
            }
        }
    }

    private func watch(_ box: SampleInbox, openedAt: Date, attempt mine: Int) {
        ticker?.cancel()
        ticker = Task { [weak self, timing] in
            while !Task.isCancelled {
                guard let self, mine == self.attempt else { return }
                self.tick(box, openedAt: openedAt)
                try? await Task.sleep(nanoseconds: UInt64(timing.tick * 1e9))
            }
        }
    }

    private func tick(_ box: SampleInbox, openedAt: Date) {
        let s = box.state
        let now = Date()
        switch phase {
        case .waiting:
            if s.heardSound || (s.lastArrival != nil && now.timeIntervalSince(openedAt) >= timing.zerosGrace) {
                phase = .recording
                box.keep()
                log("speak now, \(Int(now.timeIntervalSince(openedAt) * 1000)) ms after the microphone opened")
            } else if s.lastArrival == nil, now.timeIntervalSince(openedAt) >= timing.firstBuffer {
                stopMicrophone()
                fail(.micSilent)
            }
        case .recording:
            level = s.level
            elapsed = Double(s.kept) / AudioCapture.sampleRate
            hearsNothing = elapsed >= 3 && !s.heardVoice
            if elapsed >= Self.maxSeconds {
                endReading()
            } else if now.timeIntervalSince(s.lastArrival ?? openedAt) >= timing.stall {
                stopMicrophone()
                fail(.micStopped)
            }
        default:
            break
        }
    }

    /// Done. Too early it does nothing (the button is off then).
    public func finishReading() {
        guard phase == .recording, let inbox else { return }
        elapsed = Double(inbox.state.kept) / AudioCapture.sampleRate
        if canFinish { endReading() }
    }

    private func endReading() {
        let samples = inbox?.samples ?? []
        stopMicrophone()
        reading = samples
        learn()
    }

    private func stopMicrophone() {
        ticker?.cancel(); ticker = nil
        if inbox != nil { env.closeMicrophone() }
        inbox = nil
        level = 0
    }

    private func fail(_ p: Problem) {
        if !p.keepsReading { reading = nil }
        log("not saved: \(p)")
        phase = .failed(p)
    }

    // MARK: - Learning

    /// The button after a failure: the same reading again when there is one, else a new one.
    public func tryAgain() {
        if case .failed(let p) = phase, p.keepsReading, reading != nil { learn() } else { start() }
    }

    private func learn() {
        guard let samples = reading else { return }
        attempt += 1
        let mine = attempt
        phase = .learning(modelReady: true)
        let env = env
        Task {
            if !(await env.modelReady()) {
                guard mine == attempt else { return }
                phase = .learning(modelReady: false)
                do { try await env.prepareModel() } catch {
                    guard mine == attempt else { return }
                    log("speaker model did not load: \(error)")
                    fail(.modelFailed)
                    return
                }
                guard mine == attempt else { return }
                phase = .learning(modelReady: true)
            }
            do {
                let result = try await env.enroll(samples)
                // Cancelled meanwhile: the saved profile stays as it was.
                guard mine == attempt else { return }
                switch result {
                case .failure(let e): fail(.rejected(e))
                case .success(let p):
                    do { try env.saveProfile(p) } catch {
                        log("could not write the profile: \(error)")
                        fail(.saveFailed)
                        return
                    }
                    reading = nil
                    profile = p
                    phase = .saved
                    log("saved (\(Int(p.speechSeconds)) s of speech)")
                }
            } catch {
                guard mine == attempt else { return }
                log("analysis failed: \(error)")
                fail(.analysisFailed)
            }
        }
    }

    // MARK: - Cancel, forget

    public func cancel() {
        attempt += 1
        stopMicrophone()
        reading = nil
        elapsed = 0; hearsNothing = false
        phase = .idle
    }

    public func forget() {
        guard !isBusy else { return }
        env.deleteProfile()
        profile = nil
        reading = nil
        phase = .idle
        log("profile deleted")
    }
}

/// What the audio thread hands over. Sound is thrown away until `keep()`.
final class SampleInbox: @unchecked Sendable {
    struct State {
        var lastArrival: Date?
        var heardSound = false
        var heardVoice = false
        var kept = 0
        var level: Float = 0
    }

    private let lock = NSLock()
    private let limit: Int
    private var keeping = false
    private var buffer: [Float] = []
    private var meter = LevelMeter()
    private var s = State()

    init(limit: Int) { self.limit = limit }

    func take(_ x: [Float]) {
        guard !x.isEmpty else { return }
        let rms = (x.reduce(Float(0)) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
        lock.lock(); defer { lock.unlock() }
        s.lastArrival = Date()
        if rms > 0 { s.heardSound = true }
        let l = meter.level(dB: LevelMeter.dBFS(rms: rms))
        s.level = max(l, s.level * 0.8)
        guard keeping else { return }
        if l >= 0.3 { s.heardVoice = true }
        buffer.append(contentsOf: x.prefix(max(0, limit - buffer.count)))
        s.kept = buffer.count
    }

    func keep() { lock.lock(); keeping = true; lock.unlock() }
    var state: State { lock.lock(); defer { lock.unlock() }; return s }
    var samples: [Float] { lock.lock(); defer { lock.unlock() }; return buffer }
}
