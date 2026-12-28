import Foundation
import SpielCore

/// The Mac's Your Voice window: what happens in which order (VoiceSetupFlow), with a
/// made-up microphone and speaker model.
extension SelfTest {

    /// The outside world, under the test's control.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [String] = [], _handler: (@Sendable ([Float]) -> Void)?
        private var _ready = false, _modelFails = false, _modelHeld = false, _open = false, _openDelay = 0.0
        private var _profile: VoiceProfile?, _enrolled: [Float] = [], _enrollHeld = false, _saveFails = false, _granted: Bool? = true
        private var _result: Result<VoiceProfile, VoiceProfile.EnrollError> = .success(World.voice(20))
        private var _micFails = false
        private func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

        static func voice(_ seconds: Double) -> VoiceProfile { VoiceProfile(embedding: [1, 0], speechSeconds: seconds, model: "test") }

        func note(_ e: String) { locked { _events.append(e) } }
        var events: [String] { locked { _events } }
        var order: String { events.joined(separator: " ") }
        var micOpen: Bool { locked { _open } }
        var modelFails: Bool { get { locked { _modelFails } } set { locked { _modelFails = newValue } } }
        var modelHeld: Bool { get { locked { _modelHeld } } set { locked { _modelHeld = newValue } } }
        var enrollHeld: Bool { get { locked { _enrollHeld } } set { locked { _enrollHeld = newValue } } }
        var saveFails: Bool { get { locked { _saveFails } } set { locked { _saveFails = newValue } } }
        var micFails: Bool { get { locked { _micFails } } set { locked { _micFails = newValue } } }
        var openDelay: Double { get { locked { _openDelay } } set { locked { _openDelay = newValue } } }
        /// nil = already allowed is false and the prompt is answered with false.
        var granted: Bool? { get { locked { _granted } } set { locked { _granted = newValue } } }
        var profile: VoiceProfile? { get { locked { _profile } } set { locked { _profile = newValue } } }
        var enrolled: [Float] { locked { _enrolled } }
        var result: Result<VoiceProfile, VoiceProfile.EnrollError> { get { locked { _result } } set { locked { _result = newValue } } }
        /// Sound from the microphone, `seconds` of it at `level`.
        func hear(_ seconds: Double, _ level: Float = 0.1) {
            let h = locked { _handler }
            let n = Int(seconds * 16_000)
            for i in stride(from: 0, to: n, by: 1600) { h?([Float](repeating: level, count: min(1600, n - i))) }
        }

        var environment: VoiceSetupFlow.Environment {
            .init(authorized: { self.granted == true },
                  requestAccess: { self.note("asked"); return self.granted ?? false },
                  openMicrophone: { _, handler in
                      Thread.sleep(forTimeInterval: self.openDelay)
                      if self.micFails { throw AudioCapture.CaptureError.engineFailed("test") }
                      self.note("mic-on")
                      self.locked { self._handler = handler; self._open = true }
                      return "Test Mic"
                  },
                  closeMicrophone: { self.note("mic-off"); self.locked { self._handler = nil; self._open = false } },
                  prepareModel: {
                      self.note("load")
                      while self.modelHeld { try await Task.sleep(nanoseconds: 2_000_000) }
                      if self.modelFails { throw URLError(.notConnectedToInternet) }
                      self.locked { self._ready = true }
                  },
                  modelReady: { self.locked { self._ready } },
                  enroll: { x in
                      self.note("enroll")
                      self.locked { self._enrolled = x }
                      while self.enrollHeld { try await Task.sleep(nanoseconds: 2_000_000) }
                      return self.result
                  },
                  loadProfile: { self.profile },
                  saveProfile: { p in
                      if self.saveFails { throw CocoaError(.fileWriteOutOfSpace) }
                      self.note("saved"); self.profile = p
                  },
                  deleteProfile: { self.profile = nil })
        }
    }

    @MainActor private static func flow(_ w: World) -> VoiceSetupFlow {
        var t = VoiceSetupFlow.Timing()
        t.tick = 0.005; t.zerosGrace = 0.15; t.firstBuffer = 0.3; t.stall = 0.3
        let f = VoiceSetupFlow(environment: w.environment, timing: t)
        f.log = { _ in }
        return f
    }

    @MainActor private static func until(_ ok: () -> Bool) async -> Bool {
        for _ in 0..<600 { if ok() { return true }; try? await Task.sleep(nanoseconds: 5_000_000) }
        return ok()
    }

    /// Opened, started, and told to speak.
    @MainActor private static func reading(_ w: World) async -> VoiceSetupFlow {
        let f = flow(w)
        f.windowOpened(); f.start()
        _ = await until { w.micOpen }
        w.hear(0.1, 0.001)
        _ = await until { f.phase == .recording }
        return f
    }

    @MainActor static func voiceSetupTests() async {
        print("\nMac — Your Voice: speak when told, saved or not saved")

        do {  // The order of events, with a model that takes its time.
            let w = World(); w.modelHeld = true; w.openDelay = 0.1
            let f = flow(w)
            f.windowOpened()
            expectTrue(await until { w.events.contains("load") }, "opening the window starts on the speaker model")
            f.start()
            expectTrue(f.phase == .waiting(askingPermission: false), "Start says wait at once")
            expectTrue(await until { w.micOpen }, "the microphone opens while the model is still loading")
            try? await Task.sleep(nanoseconds: 50_000_000)
            expectTrue(f.phase == .waiting(askingPermission: false), "no \"Speak now\" before the microphone delivers sound")
            w.hear(0.5, 0.7)  // talking too early
            expectTrue(await until { f.phase == .recording }, "sound arrives: speak now, still without the model")
            expectTrue(f.elapsed == 0, "the count starts at speak now")
            w.hear(2, 0.1)
            expectTrue(await until { f.elapsed >= 2 && f.level > 0 }, "the level and the seconds move")
            expectTrue(!f.canFinish, "Done is off until there is enough")
            f.finishReading()
            expectTrue(f.phase == .recording, "…and does nothing if pressed anyway")
            w.hear(16, 0.1)
            expectTrue(await until { f.canFinish }, "then it is on")
            f.finishReading()
            expectTrue(!w.micOpen, "Done turns the microphone off")
            expectTrue(await until { f.phase == .learning(modelReady: false) }, "the reading waits for the model and says so")
            w.modelHeld = false
            expectTrue(await until { f.phase == .saved }, "then it is saved")
            expectInt(w.enrolled.count, 18 * 16_000, "exactly the 18 s after speak now were used")
            expectTrue(!w.enrolled.contains { $0 > 0.5 }, "nothing said before it")
            expectTrue(w.profile != nil && f.profile == w.profile, "the profile is on disk and in the window")
        }
        do {  // Stops by itself.
            let w = World(); let f = await reading(w)
            w.hear(40)
            expectTrue(await until { f.phase == .saved }, "it stops by itself")
            expectInt(w.enrolled.count, Int(VoiceSetupFlow.maxSeconds) * 16_000, "after 30 s, no more")
            expectInt(w.events.filter { $0 == "mic-off" }.count, 1, "the microphone is turned off once")
        }
        do {  // The model never arrives, then does.
            let w = World(); w.modelFails = true
            let f = await reading(w)
            expectTrue(f.phase == .recording, "a failed download doesn't get in the way of reading")
            w.hear(20); _ = await until { f.canFinish }; f.finishReading()
            expectTrue(await until { f.phase == .failed(.modelFailed) }, "the failure is reported after the reading")
            f.tryAgain()
            expectTrue(await until { f.phase == .failed(.modelFailed) && w.events.filter { $0 == "load" }.count >= 4 }, "Try Again tries the download again")
            w.modelFails = false
            f.tryAgain()
            expectTrue(await until { f.phase == .saved }, "and with a connection it saves")
            expectInt(w.events.filter { $0 == "mic-on" }.count, 1, "without reading again")
            expectInt(w.enrolled.count, 20 * 16_000, "from the whole first reading")
        }
        do {  // An existing profile survives everything but a new good one.
            let old = World.voice(17)
            let w = World(); w.profile = old
            var f = await reading(w)
            expectTrue(f.profile == old, "an existing profile is known when the window opens")
            w.hear(20); f.cancel()
            expectTrue(f.phase == .idle && !w.micOpen && w.profile == old, "cancel mid-reading: microphone off, profile kept")
            f = await reading(w)
            w.result = .failure(.tooShort(seconds: 5))
            w.hear(20); _ = await until { f.canFinish }; f.finishReading()
            expectTrue(await until { f.phase == .failed(.rejected(.tooShort(seconds: 5))) }, "too little speech is refused")
            expectTrue(w.profile == old && f.profile == old, "a refused reading leaves the profile alone")
            w.result = .success(World.voice(20)); w.saveFails = true
            f.tryAgain(); _ = await until { w.micOpen }; w.hear(0.1, 0.001); _ = await until { f.phase == .recording }
            w.hear(20); _ = await until { f.canFinish }; f.finishReading()
            expectTrue(await until { f.phase == .failed(.saveFailed) }, "a disk error isn't called saved")
            expectTrue(w.profile == old, "and leaves the profile alone")
            w.saveFails = false; w.enrollHeld = true
            f.tryAgain()
            expectTrue(await until { f.phase == .learning(modelReady: true) && w.events.last == "enroll" }, "learning again from the kept reading")
            f.cancel(); w.enrollHeld = false
            try? await Task.sleep(nanoseconds: 60_000_000)
            expectTrue(f.phase == .idle && w.profile == old, "cancel while learning: nothing is saved later")
        }
        do {  // Closing the window.
            let w = World(); var f = await reading(w)
            w.hear(5); f.windowClosed()
            expectTrue(!w.micOpen && f.phase == .idle, "closing mid-reading turns the microphone off")
            expectTrue(!w.events.contains("enroll"), "and learns nothing")
            f = flow(w); w.openDelay = 0.15
            f.windowOpened(); f.start()
            try? await Task.sleep(nanoseconds: 40_000_000)
            f.windowClosed()
            expectTrue(await until { w.events.filter { $0 == "mic-on" }.count == 2 && !w.micOpen }, "closing while it opens: off as soon as it is on")
            expectTrue(f.phase == .idle, "and it never says speak now")
            f.start(); f.cancel(); f.start()
            expectTrue(await until { w.micOpen }, "Start, Cancel, Start: one microphone, on")
            w.openDelay = 0; w.hear(0.1); expectTrue(await until { f.phase == .recording }, "and it listens")
            w.hear(20); _ = await until { f.canFinish }; w.enrollHeld = true; f.finishReading(); f.windowClosed()
            w.enrollHeld = false
            expectTrue(await until { f.phase == .saved && w.profile != nil }, "closing after the reading still saves it")
        }
        do {  // Microphones that don't work.
            let w = World(); w.granted = nil
            var f = flow(w)
            f.windowOpened(); f.start()
            expectTrue(f.phase == .waiting(askingPermission: true), "the permission prompt is mentioned")
            expectTrue(await until { f.phase == .failed(.noPermission) }, "no permission is explained")
            w.granted = true; w.micFails = true; f.tryAgain()
            expectTrue(await until { f.phase == .failed(.micFailed) }, "a microphone that won't start is explained")
            w.micFails = false; f.tryAgain()
            expectTrue(await until { f.phase == .failed(.micSilent) } && !w.micOpen, "one that sends nothing is given up on, and turned off")
            f.tryAgain(); _ = await until { w.micOpen }; w.hear(0.1, 0)
            expectTrue(f.phase == .waiting(askingPermission: false), "exact zeros are a microphone still waking up")
            for _ in 0..<40 where f.phase != .recording { w.hear(0.1, 0); try? await Task.sleep(nanoseconds: 10_000_000) }
            expectTrue(f.phase == .recording, "but not for ever")
            for _ in 0..<4 { w.hear(1, 0) }
            expectTrue(await until { f.hearsNothing || f.phase != .recording } && f.hearsNothing, "and it says it hears nothing")
            expectTrue(await until { f.phase == .failed(.micStopped) } && !w.micOpen && !w.events.contains("enroll"),
                       "a microphone that stops partway is not a finished reading")
            f = flow(w); f.canStart = { false }; f.start()
            expectTrue(f.phase == .failed(.busy) && !w.micOpen, "Listen running: it says so and doesn't start")
        }
    }
}
