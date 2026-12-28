import Foundation
import SpielCore
import FluidAudio

// A headless harness for SpielCore. It exists so transcription can be proven without
// a GUI, without the microphone, and without anyone present to click a TCC prompt --
// file in, text out, timing printed.

func usage() -> Never {
    FileHandle.standardError.write("""
    spiel-cli — headless harness for SpielCore

      spiel-cli transcribe <audiofile> [--engine unified|unified-fp16|v3|v2|apple] [--no-glossary]
      spiel-cli glossary "<text>"
      spiel-cli doctor
      spiel-cli selftest
      spiel-cli live [--seconds N] [--rounds N] [--engine unified|v3|v2|apple]
          --rounds runs N consecutive dictations on ONE session, which is what the
          app does across hotkey presses. Round 2 is the one that used to go deaf.
      spiel-cli replay <audiofile> [--engine unified|v3|v2|apple] [--no-boost] [--no-glossary] [--paragraph-gap N] [--vocab builtin|<file>]
          feed a file through the real VAD + segmenter + engine in mic-sized buffers
          and print it beside a one-shot transcription of the same file — words the
          one-shot has and the replay lacks were lost by segmentation.
      spiel-cli boost-eval <audiofile>... [--vocab builtin|<file>]
          run each file through the real VAD + segmenter, transcribe every segment
          once unboosted, then rescore that same text three ways — as 2.3.0 shipped,
          with the rescue pass off, and with it off plus the non-word guard (what
          ships now) — and print every rewrite each one made or refused.
          --vocab builtin = the compiled-in list only (what a Mac with no
          vocabulary.txt, or only the Edit Vocabulary… template, dictates with).
      spiel-cli meter-eval <audiofile> [--gain dB] [--csv]
          read a recording in mic-sized buffers and print how the level bars would
          move: the fixed window used before 2.7.4 beside LevelMeter. --gain -20
          stands in for a quieter mic or a speaker farther away.

    """.data(using: .utf8)!)
    exit(2)
}

func arg(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

/// `--vocab builtin` = compiled-in terms only; `--vocab <file>` = that file merged over
/// them; no flag = what the app loads (the user's vocabulary.txt over the built-ins).
func loadVocabulary(_ args: [String]) -> Glossary {
    switch arg("--vocab", in: args) {
    case nil: return Glossary.load()
    case "builtin": return Glossary()
    case let path?:
        // Glossary.load falls back to the built-ins on an unreadable file — right for
        // the app, wrong here: list size decides whether FluidAudio's rescue pass runs,
        // so a typo would silently measure the other regime.
        guard FileManager.default.isReadableFile(atPath: path) else {
            FileHandle.standardError.write("no readable vocabulary file at \(path)\n".data(using: .utf8)!)
            exit(2)
        }
        return Glossary.load(userFile: URL(fileURLWithPath: path))
    }
}

/// boost-eval's engine. DictationSession hands it each segment exactly as the app
/// would; it transcribes the segment ONCE with no boost, then rescores that same text
/// and token timings under every config — so any difference between configs is the
/// rescorer's doing, never a different segmentation or a different first pass.
actor BoostProbe: Transcriber {
    /// Arms, in print order: what 2.3.0 shipped; the rescue pass off alone; the rescue
    /// pass off plus the non-word guard, which is what ships now.
    static let arms = ["2.3.0     ", "rescue off", "2.3.1     "]
    struct Record: Sendable {
        let file: String
        let raw: String
        let texts: [String]
        let repairs: [[ParakeetUnifiedTranscriber.BoostRepair]]
    }
    nonisolated let kind: TranscriberKind = .parakeet
    private let manager: UnifiedAsrManager
    private let shipped230: VocabularyBoostingSession
    private let current: VocabularyBoostingSession
    private var file = ""
    private(set) var records: [Record] = []

    init(manager: UnifiedAsrManager, shipped230: VocabularyBoostingSession, current: VocabularyBoostingSession) {
        self.manager = manager
        self.shipped230 = shipped230
        self.current = current
    }

    func setFile(_ name: String) { file = name }
    func prepare() async throws {}

    func transcribe(samples: [Float]) async throws -> String {
        let input = ParakeetUnifiedTranscriber.padded(samples)
        let first = try await manager.transcribeWithTimings(input)
        let raw = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let old = await shipped230.rescore(
            text: first.text, tokenTimings: first.tokenTimings, audioSamples: input)?.text ?? raw
        let new = await current.rescore(
            text: first.text, tokenTimings: first.tokenTimings, audioSamples: input)?.text ?? raw
        // The unguarded arms print the rescorer's text verbatim — what that setting
        // actually output, deletions and dropped punctuation included — with each
        // aligned hunk listed as applied. Only the last arm goes through the guard.
        func applied(_ rescored: String) -> (text: String, repairs: [ParakeetUnifiedTranscriber.BoostRepair]) {
            let hunks = ParakeetUnifiedTranscriber.align(raw: raw, rescored: rescored).compactMap {
                run -> ParakeetUnifiedTranscriber.BoostRepair? in
                guard case let .hunk(from, to) = run else { return nil }
                return .init(from: from.joined(separator: " "), to: to.joined(separator: " "), kept: true)
            }
            return (rescored.trimmingCharacters(in: .whitespacesAndNewlines), hunks)
        }
        let results = [
            applied(old),
            applied(new),
            ParakeetUnifiedTranscriber.guardRepairs(raw: raw, rescored: new),
        ]
        records.append(Record(file: file, raw: raw, texts: results.map(\.text), repairs: results.map(\.repairs)))
        return raw
    }
}

func makeTranscriber(_ args: [String]) -> any Transcriber {
    let name = arg("--engine", in: args) ?? "parakeet"
    switch name {
    case "apple": return AppleSpeechTranscriber()
    case "v2": return ParakeetTranscriber(version: .v2)
    case "v3": return ParakeetTranscriber()
    case "110m": return ParakeetTranscriber(version: .tdtCtc110m)
    // The iPhone app's engine: fp16 encoder, no acoustic vocabulary boost.
    case "unified-fp16": return ParakeetUnifiedTranscriber(boost: false, precision: .fp16)
    default: return ParakeetUnifiedTranscriber(boost: !args.contains("--no-boost"))
    }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { usage() }

switch command {

case "selftest":
    let sem = DispatchSemaphore(value: 0)
    var code: Int32 = 0
    Task.detached { code = await SelfTest.run(); sem.signal() }
    // Not a plain wait: some tests are @MainActor and need the main run loop.
    while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    exit(code)

case "doctor":
    print("spiel doctor")
    print("  macOS                  : \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("  SpeechAnalyzer (26+)   : \(AppleSpeechTranscriber.isAvailable ? "available" : "NOT available")")
    print("  Accessibility granted  : \(TextInserter.hasAccessibilityPermission())")
    let secure = TextInserter.isSecureInputEnabled()
    print("  Secure Input active    : \(secure)\(secure ? " — held by \(TextInserter.secureInputHolder() ?? "unknown")" : "")")
    print("  Microphone permission  : \(AudioCapture.microphoneAuthorization().rawValue)")
    print("  Default input device   : \(AudioCapture.defaultInputDeviceName())")
    let prefs = SpielSettings()
    let micPick = AudioCapture.resolve(preferredUID: prefs.microphone?.uid, preferredName: prefs.microphone?.name,
                                       devices: AudioCapture.inputDevices())
    print("  Microphone setting     : \(prefs.microphone?.name ?? "system default")\(micPick.note.map { " — \($0)" } ?? "")")
    print("  Input devices          : \(AudioCapture.inputDevices().map(\.name).joined(separator: ", "))")
    print("  Hotkeys                : dictation \(prefs.dictationCombo.description) (\(prefs.dictationMode.rawValue)), listen \(prefs.listenCombo.description)")
    print("  Engine setting         : \(prefs.engine.engineName)")
    print("  Dictation history      : \(prefs.historyEnabled ? "on" : "off") — \(DictationHistory.load().history.entries.count) kept at \(DictationHistory.defaultURL.path)")
    print("  Glossary terms         : \(Glossary.load().count) aliases (built-in \(Glossary().count))")
    print("  Vocabulary file        : \(Glossary.userFileURL.path)\(FileManager.default.fileExists(atPath: Glossary.userFileURL.path) ? "" : " (not created yet — Edit Vocabulary… in the app menu)")")
    print("  Open at Login          : \(LaunchAtLogin.label(LaunchAtLogin.state()))")
    let logOn = DiagnosticLog.isEnabled
    print("  Diagnostic logging     : \(logOn ? "ON" : "off (default) — enable with the app menu → Diagnostic Logging")")
    print("  App log                : \(DiagnosticLog.url.path)\(FileManager.default.fileExists(atPath: DiagnosticLog.url.path) ? "" : " (not written)")")
    exit(0)

case "glossary":
    guard args.count > 1 else { usage() }
    let input = args[1]
    print(Glossary.load().apply(to: input))
    exit(0)

case "transcribe":
    guard args.count > 1 else { usage() }
    let path = args[1]
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
        FileHandle.standardError.write("no such file: \(path)\n".data(using: .utf8)!)
        exit(1)
    }

    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0

    Task.detached {
        defer { semaphore.signal() }
        do {
            let samples = try AudioCapture.loadFile(at: url)
            let audioSeconds = Double(samples.count) / AudioCapture.sampleRate
            print("file          : \(url.lastPathComponent)")
            print("audio         : \(String(format: "%.2f", audioSeconds))s @ 16kHz mono (\(samples.count) samples)")

            let transcriber = makeTranscriber(args)
            print("engine        : \(transcriber.kind.rawValue)")

            let loadStart = Date()
            try await transcriber.prepare()
            print("model load    : \(String(format: "%.0f", Date().timeIntervalSince(loadStart) * 1000))ms")

            let start = Date()
            let raw = try await transcriber.transcribe(samples: samples)
            let wall = Date().timeIntervalSince(start)

            let useGlossary = !args.contains("--no-glossary")
            let final = useGlossary ? Glossary().apply(to: raw) : raw

            print("wall clock    : \(String(format: "%.0f", wall * 1000))ms")
            print("realtime factor: \(String(format: "%.1f", audioSeconds / max(wall, 0.0001)))x")
            print("raw           : \(raw)")
            if useGlossary && final != raw {
                print("glossary      : \(final)")
            }
        } catch {
            FileHandle.standardError.write("ERROR: \(error)\n".data(using: .utf8)!)
            exitCode = 1
        }
    }
    semaphore.wait()
    exit(exitCode)

case "live":
    let seconds = Double(arg("--seconds", in: args) ?? "6") ?? 6
    let rounds = Int(arg("--rounds", in: args) ?? "1") ?? 1
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0

    Task.detached {
        defer { semaphore.signal() }
        do {
            let transcriber = makeTranscriber(args)
            let session = DictationSession(transcriber: transcriber)
            print("preparing \(transcriber.kind.rawValue) + Silero VAD…")
            try await session.prepare()
            print("microphone permission: \(AudioCapture.microphoneAuthorization().rawValue); input: \(AudioCapture.defaultInputDeviceName())")

            await session.setEventHandler { event in
                switch event {
                case .speechStarted: print("  [speech]")
                case .segmentCaptured(let i, let s):
                    print("  [segment \(i): \(String(format: "%.2f", s))s]")
                case .textReleased(let t, let at, let gap, _):
                    print("  > [\(String(format: "%.2f", at))s, gap \(String(format: "%.2f", gap))s] \(t)")
                case .error(let e, _, _): print("  ! \(e)")
                }
            }

            for round in 1...max(rounds, 1) {
                // Same sequence as the app: reset (re-arm) → start mic → stop → finish.
                await session.reset()
                let capture = AudioCapture()
                print("\nround \(round)/\(rounds): listening for \(Int(seconds))s — speak now")
                // Synchronous, ordered handoff — NOT `Task { await feed(...) }`, whose
                // execution order is not guaranteed and would shuffle mic buffers.
                try capture.start(handler: { samples in
                    session.sink.submit(samples)
                }, onRouteChange: { device in
                    // Printed so the route-change restart can be verified by hand:
                    // switch the default input mid-run and watch for this line.
                    print("  [route change → \(device)]")
                })
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                let restarts = capture.restarts
                capture.stop()
                let report = await session.finishWithReport()
                print("  audio \(String(format: "%.2f", report.audioSeconds))s, peak \(String(format: "%.3f", report.peak)), segments \(report.segments), dropped buffers \(report.droppedBuffers), capture restarts \(restarts)")
                print("  diagnosis: \(report.diagnosis)")
                print("  TRANSCRIPT: \(report.text.isEmpty ? "(nothing captured)" : report.text)")
                if report.droppedBuffers > 0 { exitCode = 3 }
            }
        } catch {
            FileHandle.standardError.write("ERROR: \(error)\n".data(using: .utf8)!)
            exitCode = 1
        }
    }
    semaphore.wait()
    exit(exitCode)

case "replay":
    // Feed an audio FILE through the real dictation pipeline (Silero VAD + segmenter
    // + engine) in mic-sized buffers, and print it beside a one-shot transcription of
    // the same file. The one-shot is the reference: words it has and the replay does
    // not were lost by segmentation, not by the engine hearing them wrong. This is
    // how "it drops chunks when I talk a lot" is reproduced without a microphone and
    // without playing anything through a speaker.
    guard args.count > 1 else { usage() }
    let url = URL(fileURLWithPath: args[1])
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0
    Task.detached {
        defer { semaphore.signal() }
        do {
            let samples = try AudioCapture.loadFile(at: url)
            print("audio: \(String(format: "%.2f", Double(samples.count) / AudioCapture.sampleRate))s")
            let reference = makeTranscriber(args)
            try await reference.prepare()
            let whole = try await reference.transcribe(samples: samples)

            var config = DictationSession.Config()
            if let g = arg("--paragraph-gap", in: args).flatMap(Double.init) { config.paragraphGap = g }
            let session = DictationSession(transcriber: makeTranscriber(args), config: config)
            try await session.prepare()
            await session.setEventHandler { event in
                switch event {
                case .speechStarted: break
                case .segmentCaptured(let i, let s):
                    print("  [segment \(i): \(String(format: "%.2f", s))s]")
                case .textReleased(let t, let at, let gap, _):
                    print("  > [\(String(format: "%.2f", at))s, gap \(String(format: "%.2f", gap))s] \(t)")
                case .error(let e, _, _): print("  ! \(e)")
                }
            }
            // Same vocabulary the app loads (user file merged over built-ins), with or
            // without the boost, so a boost comparison changes exactly one thing.
            let g = args.contains("--no-glossary") ? Glossary(entries: [:]) : loadVocabulary(args)
            await session.setGlossary(g)
            // Configure the boost synchronously here (the app does it off the critical
            // path) so the replay measures a boosted run from sample 0.
            if !args.contains("--no-boost") {
                await (session.transcriberForTesting).setVocabulary(g.entries)
            }
            await session.reset()
            let feedStart = Date()
            var i = 0
            while i < samples.count {
                let end = min(i + 341, samples.count)
                session.sink.submit(Array(samples[i..<end]))
                i = end
            }
            let report = await session.finishWithReport()
            let wall = Date().timeIntervalSince(feedStart)
            print("pipeline wall: \(String(format: "%.2f", wall))s for \(report.segments) segments (\(String(format: "%.0f", wall / Double(max(report.segments, 1)) * 1000)) ms/segment)")
            let refWords = whole.split(separator: " ").count
            let gotWords = report.text.split(separator: " ").count
            print("diagnosis : \(report.diagnosis)")
            print("REFERENCE (\(refWords) words): \(whole)")
            print("PIPELINE  (\(gotWords) words): \(report.text)")
        } catch {
            FileHandle.standardError.write("ERROR: \(error)\n".data(using: .utf8)!)
            exitCode = 1
        }
    }
    semaphore.wait()
    exit(exitCode)

case "replay-sweep":
    // `replay` at many start offsets with the engine loaded ONCE: trims the first
    // t seconds (t = 0, step, 2*step … --max) so the 14 s length cut lands on
    // different words. One JSON line per offset: the one-shot reference, the
    // pipeline text and the segment lengths. Built 2026-11-23 to compare engines on
    // Christopher's counting recording (a model load per replay made it hours).
    guard args.count > 1 else { usage() }
    let url = URL(fileURLWithPath: args[1])
    let step = arg("--step", in: args).flatMap(Double.init) ?? 0.5
    let maxOffset = arg("--max", in: args).flatMap(Double.init) ?? 14
    final class Segs: @unchecked Sendable { let lock = NSLock(); var v: [Double] = []
        func add(_ d: Double) { lock.lock(); v.append(d); lock.unlock() }
        func take() -> [Double] { lock.lock(); defer { v = []; lock.unlock() }; return v } }
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0
    Task.detached {
        defer { semaphore.signal() }
        do {
            let all = try AudioCapture.loadFile(at: url)
            let transcriber = makeTranscriber(args)
            let t0 = Date()
            try await transcriber.prepare()
            FileHandle.standardError.write("engine ready in \(Int(Date().timeIntervalSince(t0))) s\n".data(using: .utf8)!)
            let session = DictationSession(transcriber: transcriber)
            try await session.prepare()
            let segs = Segs()
            await session.setEventHandler { event in
                if case .segmentCaptured(_, let s) = event { segs.add(s) }
            }
            await session.setGlossary(Glossary(entries: [:]))
            var k = 0
            while Double(k) * step <= maxOffset + 1e-6 {
                let t = Double(k) * step
                let samples = Array(all[min(all.count, Int(t * AudioCapture.sampleRate))...])
                let whole = try await transcriber.transcribe(samples: samples)
                await session.reset()
                _ = segs.take()
                var i = 0
                while i < samples.count {
                    let end = min(i + 341, samples.count)
                    session.sink.submit(Array(samples[i..<end]))
                    i = end
                }
                let report = await session.finishWithReport()
                let row: [String: Any] = ["t": t, "ref": whole, "pip": report.text, "segs": segs.take()]
                let data = try JSONSerialization.data(withJSONObject: row)
                print(String(data: data, encoding: .utf8)!)
                fflush(stdout)
                k += 1
            }
        } catch {
            FileHandle.standardError.write("ERROR: \(error)\n".data(using: .utf8)!)
            exitCode = 1
        }
    }
    semaphore.wait()
    exit(exitCode)

case "boost-eval":
    // Which words does the acoustic vocabulary boost change, under which settings?
    // Built for the 2026-09-25 misfires ("CEOs" → GeoJSON, "what" → ArcPy): 2.3.0 was
    // measured with a 249-term list, and the rescorer behaves differently at 10 terms
    // or fewer — so the list is a flag here, not whatever this Mac happens to have.
    var files: [String] = []
    var k = 1
    while k < args.count {
        if args[k] == "--vocab" { k += 2; continue }
        files.append(args[k]); k += 1
    }
    guard !files.isEmpty else { usage() }
    let semaphore = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0
    Task.detached {
        defer { semaphore.signal() }
        do {
            let glossary = loadVocabulary(args)
            let manager = UnifiedAsrManager()
            try await manager.loadModels()
            let ctcModels = try await CtcModels.downloadAndLoad(variant: .ctc110m)
            let tokenizer = try await CtcTokenizer.load(
                from: CtcModels.defaultCacheDirectory(for: .ctc110m))
            let terms = ParakeetUnifiedTranscriber.boostTerms(glossary.entries, tokenizer: tokenizer)
            print("vocabulary: \(glossary.entries.count) terms, \(terms.count) boosted: \(terms.map(\.text).joined(separator: ", "))")
            let context = ParakeetUnifiedTranscriber.boostContext(terms)
            let probe = BoostProbe(
                manager: manager,
                shipped230: try await VocabularyBoostingSession(
                    vocabulary: context, ctcModels: ctcModels,
                    config: ParakeetUnifiedTranscriber.rescorerConfig230),
                current: try await VocabularyBoostingSession(
                    vocabulary: context, ctcModels: ctcModels,
                    config: ParakeetUnifiedTranscriber.rescorerConfig))
            let session = DictationSession(transcriber: probe, glossary: Glossary(entries: [:]))
            try await session.prepare()
            for path in files {
                let url = URL(fileURLWithPath: path)
                let samples = try AudioCapture.loadFile(at: url)
                await probe.setFile(url.lastPathComponent)
                await session.reset()
                var i = 0
                while i < samples.count {
                    let end = min(i + 341, samples.count)
                    session.sink.submit(Array(samples[i..<end]))
                    i = end
                }
                let report = await session.finishWithReport()
                if report.segments == 0 { print("! \(url.lastPathComponent): \(report.diagnosis)") }
            }
            let records = await probe.records
            func describe(_ repairs: [ParakeetUnifiedTranscriber.BoostRepair]) -> String {
                repairs.map { "\($0.from) → \($0.to)\($0.kept ? "" : " (refused)")" }.joined(separator: "; ")
            }
            for r in records where r.repairs.contains(where: { !$0.isEmpty }) {
                print("\n[\(r.file)]")
                print("  raw        : \(r.raw)")
                for (c, label) in BoostProbe.arms.enumerated() {
                    print("  \(label) : \(r.repairs[c].isEmpty ? "(unchanged)" : "\(r.texts[c])   [\(describe(r.repairs[c]))]")")
                }
            }
            let words = records.reduce(0) { $0 + $1.raw.split(separator: " ").count }
            print("\n\(files.count) files, \(records.count) segments, \(words) words transcribed")
            func tally(_ repairs: [ParakeetUnifiedTranscriber.BoostRepair]) -> String {
                var t: [String: Int] = [:]
                for x in repairs { t["\(x.from) → \(x.to)", default: 0] += 1 }
                return t.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                    .map { $0.value > 1 ? "\($0.key) ×\($0.value)" : $0.key }.joined(separator: "; ")
            }
            for (c, label) in BoostProbe.arms.enumerated() {
                let all = records.flatMap { $0.repairs[c] }
                let kept = all.filter(\.kept), refused = all.filter { !$0.kept }
                print("\(label) : \(kept.count) rewrite(s)\(kept.isEmpty ? "" : " — \(tally(kept))")")
                if !refused.isEmpty { print("             refused \(refused.count): \(tally(refused))") }
            }
        } catch {
            FileHandle.standardError.write("ERROR: \(error)\n".data(using: .utf8)!)
            exitCode = 1
        }
    }
    semaphore.wait()
    exit(exitCode)

case "meter-eval":
    guard args.count >= 2 else { usage() }
    let gainDB = Float(arg("--gain", in: args) ?? "0") ?? 0
    do {
        let samples = try AudioCapture.loadFile(at: URL(fileURLWithPath: args[1]))
        let scale = powf(10, gainDB / 20)
        // 1024 frames at 48 kHz become ~341 at 16 kHz: the size the app's tap delivers.
        let size = 341
        var meter = LevelMeter()
        var dbs: [Float] = [], fixed: [Float] = [], followed: [Float] = []
        var i = 0
        while i + size <= samples.count {
            var sum: Float = 0
            for s in samples[i..<(i + size)] { let v = s * scale; sum += v * v }
            let db = LevelMeter.dBFS(rms: (sum / Float(size)).squareRoot())
            dbs.append(db)
            fixed.append(LevelMeter.fixedLevel(dB: db))
            followed.append(meter.level(dB: db))
            i += size
        }
        guard !dbs.isEmpty else { print("no audio"); exit(1) }
        if args.contains("--csv") {
            print("buffer,seconds,dbfs,fixed,levelmeter")
            for k in dbs.indices {
                print("\(k),\(String(format: "%.3f", Double(k * size) / 16_000)),\(String(format: "%.1f", dbs[k])),\(String(format: "%.3f", fixed[k])),\(String(format: "%.3f", followed[k]))")
            }
            exit(0)
        }
        func pct(_ v: [Float], _ p: Float) -> Float { let s = v.sorted(); return s[Int(Float(s.count - 1) * p)] }
        func share(_ v: [Float], _ test: (Float) -> Bool) -> String {
            String(format: "%.0f%%", Float(v.filter(test).count) * 100 / Float(v.count))
        }
        let blocks = Array(" ▁▂▃▄▅▆▇█")
        func spark(_ v: [Float]) -> String {
            String(v.prefix(4 * 47).map { blocks[min(Int($0 * 8 + 0.5), 8)] })
        }
        print("\(args[1]) at \(gainDB >= 0 ? "+" : "")\(gainDB) dB: \(dbs.count) buffers, \(String(format: "%.1f", Double(samples.count) / 16_000)) s")
        print(String(format: "input dBFS: quiet end (p10) %.1f, median %.1f, loud end (p90) %.1f", pct(dbs, 0.1), pct(dbs, 0.5), pct(dbs, 0.9)))
        for (label, v) in [("fixed window (2.7.3)", fixed), ("LevelMeter (2.7.4) ", followed)] {
            print("\(label): median \(String(format: "%.2f", pct(v, 0.5))), at a dot (≤0.1) \(share(v) { $0 <= 0.1 }), half height or more \(share(v) { $0 >= 0.5 })")
            print("  first 4 s |\(spark(v))|")
        }
    } catch {
        FileHandle.standardError.write("ERROR: \(error)\n".data(using: .utf8)!)
        exit(1)
    }

default:
    usage()
}
