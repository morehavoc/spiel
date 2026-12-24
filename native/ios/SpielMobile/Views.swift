import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct SpielMobileApp: App {
    @StateObject private var model = ListenModel()
    var body: some Scene {
        WindowGroup {
            NavigationStack { HomeView() }
                .environmentObject(model)
                .preferredColorScheme(.dark)
                .tint(Theme.cyan)
        }
    }
}

/// Transcript text size, shared by the live and saved views. 21 pt default —
/// readable on a phone lying on a meeting table.
enum TextSize {
    static let key = "transcriptTextSize"
    static let range: ClosedRange<Double> = 16...32
    static let standard: Double = 21
}

/// A transcript line as the views show it: live paragraphs and saved files both
/// reduce to this.
struct Line: Identifiable, Equatable {
    let id: Int
    let stamp: String?
    /// Where tapping the stamp plays from: in a saved transcript, its place in the recording.
    let seconds: TimeInterval?
    let text: String
    let isMarker: Bool
    /// "Speaker 1", "Me" (0.6); nil when unlabelled.
    var speaker: String? = nil
}

extension TranscriptDocument {
    var lines: [Line] {
        paragraphs.enumerated().map { i, p in
            Line(id: i, stamp: p.isMarker ? nil : TranscriptDocument.formatOffset(p.offset),
                 seconds: p.isMarker ? nil : p.offset, text: p.text, isMarker: p.isMarker, speaker: p.speaker)
        }
    }
}

/// Parses a saved transcript body (`[MM:SS] text` paragraphs, blank-line separated).
/// `timeline` turns each stamp into its place in the recording, which has no pauses.
func lines(fromBody body: String, timeline: RecordingTimeline?) -> [Line] {
    var pauses = 0
    return body.components(separatedBy: "\n\n").enumerated().compactMap { i, raw in
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            let inside = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...].trimmingCharacters(in: .whitespaces)
            if let stamp = RecordingTimeline.stamp(of: s), !rest.isEmpty {
                let secs = timeline?.position(stamp: stamp, pausesAbove: pauses) ?? stamp
                let said = SpeakerLabels.split(rest)
                return Line(id: i, stamp: inside, seconds: secs, text: said.text, isMarker: false, speaker: said.speaker)
            }
            if RecordingTimeline.isPause(s) { pauses += 1 }
            return Line(id: i, stamp: nil, seconds: nil, text: s, isMarker: true)
        }
        let said = SpeakerLabels.split(s)
        return Line(id: i, stamp: nil, seconds: nil, text: said.text, isMarker: false, speaker: said.speaker)
    }
}

// MARK: - Transcript list (shared by live and saved)

struct TranscriptList: View {
    let lines: [Line]
    let query: String
    /// Live only: keep the newest line in view unless he has scrolled up.
    var follow: Binding<Bool>? = nil
    var revision: Int = 0
    @Binding var jumpTo: Int?
    /// Saved transcripts with audio: tapping a timestamp plays from there.
    var onStamp: ((TimeInterval) -> Void)? = nil
    @AppStorage(TextSize.key) private var size = TextSize.standard
    /// iOS 17 only (no scroll-phase API): when he last dragged the list.
    @State private var lastDrag: Date?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if shown.isEmpty && !query.isEmpty {
                        Text("No matches for “\(query)”").foregroundStyle(Theme.dim).padding(.top, 40)
                            .frame(maxWidth: .infinity)
                    }
                    ForEach(shown) { line in
                        LineView(line: line, query: query, size: size,
                                 isNewest: follow != nil && line.id == lines.last?.id, onStamp: onStamp)
                            .id(line.id)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                // Tapping a search hit jumps to it in the full transcript.
                                if !query.isEmpty { jumpTo = line.id }
                            }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                        .onAppear { follow?.wrappedValue = true }
                        .onDisappear {
                            // iOS 17 fallback: stop following only when HE scrolled away.
                            // New text pushing the marker off screen is not a reason to stop.
                            if #unavailable(iOS 18), let d = lastDrag, Date().timeIntervalSince(d) < 2 {
                                follow?.wrappedValue = false
                            }
                        }
                }
                .padding(.horizontal, 22).padding(.vertical, 16)
            }
            .modifier(FollowTracker(follow: follow, lastDrag: $lastDrag))
            .onChange(of: revision) {
                if query.isEmpty, follow?.wrappedValue == true {
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
            // A tapped hit clears the search (the parent does that); once the full
            // transcript is back, scroll to the line that was tapped.
            .onChange(of: query) {
                guard query.isEmpty, let id = jumpTo else { return }
                DispatchQueue.main.async {
                    withAnimation { proxy.scrollTo(id, anchor: .center) }
                    jumpTo = nil
                }
            }
            .overlay(alignment: .bottom) {
                if let follow, !follow.wrappedValue, query.isEmpty {
                    Button {
                        follow.wrappedValue = true
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        Label("Back to live", systemImage: "arrow.down")
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(Theme.wave, in: Capsule())
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
                    }
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }

    private var shown: [Line] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return lines }
        return lines.filter { $0.text.localizedCaseInsensitiveContains(q) }
    }
}

/// Live only. Following stops when HE scrolls up away from the newest line, and starts
/// again when he scrolls back to the bottom or taps Back to live. Text arriving never
/// changes it (0.5.1: a burst of caught-up text used to switch it off for good).
struct FollowTracker: ViewModifier {
    let follow: Binding<Bool>?
    @Binding var lastDrag: Date?
    @State private var touching = false

    func body(content: Content) -> some View {
        if let follow {
            if #available(iOS 18, *) {
                content
                    .onScrollPhaseChange { _, phase in
                        touching = phase == .interacting || phase == .decelerating
                    }
                    .onScrollGeometryChange(for: Bool.self) { g in
                        g.visibleRect.maxY >= g.contentSize.height - 80
                    } action: { _, nearBottom in
                        if nearBottom { follow.wrappedValue = true }
                        else if touching { follow.wrappedValue = false }
                    }
            } else {
                content.simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in lastDrag = Date() })
            }
        } else {
            content
        }
    }
}

struct LineView: View {
    let line: Line
    let query: String
    let size: Double
    var isNewest = false
    var onStamp: ((TimeInterval) -> Void)? = nil

    var body: some View {
        if line.isMarker {
            Text(line.text)
                .font(.system(size: size * 0.7, design: .rounded))
                .foregroundStyle(Theme.dim)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Theme.card, in: Capsule())
                .frame(maxWidth: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    if let stamp = line.stamp {
                        if let onStamp, let s = line.seconds {
                            Button { onStamp(s) } label: {
                                Label(stamp, systemImage: "play.fill").labelStyle(StampLabel())
                            }
                        } else {
                            Text(stamp).modifier(StampStyle(size: size))
                        }
                    }
                    if let who = line.speaker { SpeakerChip(name: who, size: size) }
                }
                Text(highlighted)
                    .font(.system(size: size, weight: .regular, design: .rounded))
                    .lineSpacing(size * 0.28)
                    .foregroundStyle(Theme.ink.opacity(isNewest ? 1 : 0.86))
                    .textSelection(.enabled)
            }
            .padding(.leading, 14)
            .overlay(alignment: .leading) {
                Capsule().fill(isNewest ? AnyShapeStyle(Theme.wave) : AnyShapeStyle(Color.white.opacity(0.08)))
                    .frame(width: 3)
            }
            .animation(.easeOut(duration: 0.4), value: isNewest)
        }
    }

    private var highlighted: AttributedString {
        var a = AttributedString(line.text)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return a }
        var search = a.startIndex..<a.endIndex
        while let r = a[search].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            a[r].backgroundColor = Theme.violet.opacity(0.55)
            a[r].foregroundColor = .white
            search = r.upperBound..<a.endIndex
        }
        return a
    }
}

/// "Speaker 2" above a paragraph (0.6): one steady colour per speaker.
struct SpeakerChip: View {
    let name: String
    var size: Double = TextSize.standard
    static let palette: [Color] = [Theme.cyan, Theme.violet, .orange, .green, .pink, .yellow, .mint, .teal]
    var color: Color {
        if name == "Me" { return .white }
        let n = Int(name.split(separator: " ").last ?? "1") ?? 1
        return Self.palette[(n - 1) % Self.palette.count]
    }
    var body: some View {
        Text(name)
            .font(.system(size: max(12, size * 0.6), weight: .bold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule())
            .accessibilityLabel("Said by \(name)")
    }
}

struct StampStyle: ViewModifier {
    var size: Double = TextSize.standard
    func body(content: Content) -> some View {
        content.font(.system(size: max(12, size * 0.6), weight: .semibold, design: .monospaced))
            .foregroundStyle(Theme.cyan)
    }
}

struct StampLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 9, weight: .bold))
            configuration.title
        }
        .font(.system(size: 13, weight: .semibold, design: .monospaced))
        .foregroundStyle(Theme.cyan)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Theme.cyan.opacity(0.12), in: Capsule())
    }
}

// MARK: - Live

// MARK: - Home (0.5): where the app opens and always comes back to

struct HomeView: View {
    @EnvironmentObject var model: ListenModel
    @ObservedObject private var labels = SpeakerLabelWorker.shared
    @ObservedObject private var recordings = RecordingFinisher.shared
    @State private var items: [SavedTranscript] = []
    @State private var query = ""
    @State private var showNew = false
    @State private var pickingFile = false
    @State private var askDownload = false
    @State private var askedDownload = false
    @State private var editingShortcut = false
    @State private var showModels = false
    @State private var showVoice = false
    @State private var shortcutName = ""
    @State private var toast: String?
    @State private var sharing: SavedTranscript?
    @AppStorage(TextSize.key) private var size = TextSize.standard

    var body: some View {
        content
            .themed()
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        TextSizeItems(size: $size)
                        Divider()
                        Button { showModels = true } label: { Label("Speech Model…", systemImage: "cpu") }
                        Button { showVoice = true } label: { Label("Your Voice…", systemImage: "person.wave.2") }
                        Button { shortcutName = ListenModel.stopShortcut ?? ""; editingShortcut = true } label: {
                            Label("Shortcut When Listen Stops", systemImage: "square.2.layers.3d")
                        }
                        Divider()
                        // Events and counts only, never transcript text.
                        ShareLink(item: DiagnosticLog.url) { Label("Send Diagnostics…", systemImage: "stethoscope") }
                    } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showNew) { NewMeetingSheet().environmentObject(model) }
            .sheet(isPresented: $showModels) { SpeechModelSheet().environmentObject(model) }
            .sheet(isPresented: $showVoice) { VoiceSetupSheet(diarizer: model.diarizer) }
            .fullScreenCover(isPresented: Binding(get: { model.inSession }, set: { _ in })) {
                NavigationStack { MeetingView() }
                    .environmentObject(model)
                    .preferredColorScheme(.dark)
                    .tint(Theme.cyan)
            }
            .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.audio, .movie]) { result in
                if case .success(let url) = result { model.transcribeFile(url) }
            }
            .alert("Download the speech model?", isPresented: $askDownload) {
                Button("Download Now") { model.downloadModel() }
                Button("Later", role: .cancel) {}
            } message: {
                Text("Spiel transcribes on this iPhone, so it needs its speech model first: a one-time download of \(model.speechModel.sizeText). Wi-Fi is recommended. After that, Spiel works with no internet.")
            }
            .alert("Shortcut when Listen stops", isPresented: $editingShortcut) {
                TextField("Shortcut name", text: $shortcutName)
                Button("Save") { ListenModel.stopShortcut = shortcutName; toast = ListenModel.stopShortcut == nil ? "No Shortcut" : "Saved" }
                Button("None") { ListenModel.stopShortcut = nil; toast = "No Shortcut" }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Type the exact name of a Shortcut. Every time you stop, Spiel opens Shortcuts, runs it, then comes back. Start the Shortcut with the Get Latest Spiel Transcript action to read the transcript.")
            }
            .overlay(alignment: .top) { Toast(text: $toast) }
            .onAppear {
                items = SavedTranscript.all()
                if model.phase == .needsDownload && !askedDownload { askedDownload = true; askDownload = true }
            }
            .onChange(of: model.savedCount) { items = SavedTranscript.all() }
            .onChange(of: labels.finishedCount) { items = SavedTranscript.all() }
            .onChange(of: recordings.finishedCount) { items = SavedTranscript.all() }
            #if DEBUG
            .onAppear { if ProcessInfo.processInfo.environment["SPIEL_SHOW_NEW"] == "1" { showNew = true } }
            .onAppear { if ProcessInfo.processInfo.environment["SPIEL_SHOW_MODELS"] == "1" { showModels = true } }
            .onAppear { if ProcessInfo.processInfo.environment["SPIEL_SHOW_VOICE"] == "1" { showVoice = true } }
            #endif
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .loading(let text):
            VStack(spacing: 22) {
                WaveBars(level: 0.6, live: true, barWidth: 8, height: 70)
                if let step = model.loadStep {
                    LoadProgress(step: step, text: text).padding(.horizontal, 36)
                } else {
                    Text(text).font(.system(.callout, design: .rounded)).multilineTextAlignment(.center)
                        .foregroundStyle(Theme.dim).padding(.horizontal, 40)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsDownload:
            HomeHero(onNew: { askDownload = true }, buttonTitle: "Download speech model", buttonIcon: "arrow.down.circle.fill",
                     note: "Spiel needs a one-time download of \(model.speechModel.sizeText) before it can listen. Wi-Fi recommended.")
        case .failed(let text):
            VStack(spacing: 18) {
                Text(text).foregroundStyle(Theme.record).multilineTextAlignment(.center)
                Button { model.downloadModel() } label: { Label("Try again", systemImage: "arrow.clockwise") }
                    .buttonStyle(GradientButtonStyle()).padding(.horizontal, 30)
            }
            .padding(30).frame(maxWidth: .infinity, maxHeight: .infinity)
        default:
            home
        }
    }

    private var home: some View {
        List {
            Section {
                VStack(spacing: 16) {
                    Text("Spiel").font(.system(size: 34, weight: .bold, design: .rounded)).foregroundStyle(Theme.ink)
                    Button { showNew = true } label: { Label("Record a meeting", systemImage: "mic.fill") }
                        .buttonStyle(GradientButtonStyle())
                        .disabled(model.phase != .ready)
                    Button { pickingFile = true } label: { Label("Transcribe Audio File", systemImage: "waveform.badge.plus") }
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .disabled(model.phase != .ready || !model.engineReady)
                    status
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            Section {
                ForEach(filtered) { item in
                    NavigationLink { SavedTranscriptView(item: item) } label: {
                        TranscriptCard(item: item, chevron: false, labelling: labels.isPending(item.url))
                    }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) { delete(item) } label: { Label("Delete", systemImage: "trash") }
                            ShareLink(item: item.url) { Label("Share", systemImage: "square.and.arrow.up") }.tint(Theme.violet)
                        }
                }
            } header: {
                if !items.isEmpty {
                    Text("TRANSCRIPTS").font(.caption.weight(.semibold)).foregroundStyle(Theme.dim).tracking(1.2)
                }
            }
            if items.isEmpty {
                Text("Your transcripts will show up here.").font(.footnote).foregroundStyle(Theme.dim)
                    .frame(maxWidth: .infinity).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .searchable(text: $query, prompt: "Search all transcripts")
    }

    @ViewBuilder private var status: some View {
        if let note = model.homeNote {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: note.hasPrefix("Saved") ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(note.hasPrefix("Saved") ? Theme.cyan : Theme.record)
                Text(note).font(.footnote).foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Button { model.homeNote = nil } label: { Image(systemName: "xmark").font(.caption) }
                    .buttonStyle(.plain).foregroundStyle(Theme.dim).accessibilityLabel("Dismiss")
            }
            .card(padding: 12, radius: 12)
        }
        if let err = model.engineError {
            VStack(spacing: 8) {
                Text(err).font(.footnote).foregroundStyle(Theme.record).multilineTextAlignment(.center)
                Button { model.downloadModel() } label: { Label("Try again", systemImage: "arrow.clockwise") }.font(.footnote)
            }
        } else if let p = model.preparing {
            PreparingLine(text: p + " You can start recording now.")
        }
    }

    private var filtered: [SavedTranscript] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter { item in
            item.title.localizedCaseInsensitiveContains(q)
                || (item.location?.localizedCaseInsensitiveContains(q) ?? false)
                || ((try? String(contentsOf: item.url, encoding: .utf8))?.localizedCaseInsensitiveContains(q) ?? false)
        }
    }

    private func delete(_ item: SavedTranscript) {
        labels.cancel(transcript: item.url)
        try? FileManager.default.removeItem(at: item.url)
        if let a = item.audioName { RecordingFinisher.shared.discard(a) }
        items = SavedTranscript.all()
    }
}

/// A small spinner and one line: the model is loading in the background.
struct PreparingLine: View {
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ProgressView().tint(Theme.cyan)
            Text(text).font(.footnote).foregroundStyle(Theme.dim).multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .card(padding: 12, radius: 12)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Meeting / file screen (shown over Home while one is open)

struct MeetingView: View {
    @EnvironmentObject var model: ListenModel
    @State private var query = ""
    @State private var follow = true
    @State private var jumpTo: Int?
    @State private var toast: String?
    @State private var renaming = false
    @State private var newTitle = ""
    @AppStorage(TextSize.key) private var size = TextSize.standard

    var body: some View {
        VStack(spacing: 0) {
            banner
            content
            controls
        }
        .themed()
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // Always on: adding .searchable only once the first words arrived changed the view's
        // identity and rebuilt the transcript list mid-meeting, which left it not following (0.5.0).
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search this meeting")
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(model.title).font(.system(.headline, design: .rounded)).lineLimit(1)
                    HStack(spacing: 4) {
                        if let place = model.location {
                            Image(systemName: "mappin.and.ellipse"); Text(place).lineLimit(1)
                        } else if let s = model.startedAt {
                            Text(s, format: .dateTime.weekday().month().day().hour().minute())
                        }
                        if model.audioURL != nil { Image(systemName: "waveform") }
                    }
                    .font(.caption2).foregroundStyle(Theme.dim)
                }
                .onTapGesture { newTitle = model.title; renaming = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ExportItems(plain: model.doc.body(plain: true), timed: model.doc.body(),
                                file: model.fileURL, audio: nil, toast: $toast)
                    Divider()
                    Button { newTitle = model.title; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                    TextSizeItems(size: $size)
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .alert("Rename", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Save") { if !newTitle.trimmingCharacters(in: .whitespaces).isEmpty { model.title = newTitle } }
            Button("Cancel", role: .cancel) {}
        }
        .overlay(alignment: .top) { Toast(text: $toast) }
        .onChange(of: jumpTo) { if jumpTo != nil { query = "" } }
    }

    /// 0.5: recording before the model is ready is safe; say so, plainly, until it has caught up.
    @ViewBuilder private var banner: some View {
        if model.phase != .transcribing {
            if !model.engineReady {
                PreparingLine(text: model.engineError != nil
                              ? "The speech model did not load. Recording continues; the transcript can't be made yet."
                              : model.isActive
                                ? "Preparing the speech model. Keep going: everything is being recorded, and the words will catch up in a moment."
                                : "Stopped. Writing up the recording as soon as the speech model is ready; this screen closes when it's saved.")
                    .padding(.horizontal, 16).padding(.top, 8)
            } else if model.catchingUp {
                PreparingLine(text: "Catching up on what was said while the model loaded…")
                    .padding(.horizontal, 16).padding(.top, 8)
            } else if model.labellingSpeakers {
                PreparingLine(text: "Working out who said what…")
                    .padding(.horizontal, 16).padding(.top, 8)
            }
        } else if model.labellingSpeakers {
            PreparingLine(text: "Working out who said what…")
                .padding(.horizontal, 16).padding(.top, 8)
        }
    }

    @ViewBuilder private var content: some View {
        if model.doc.isEmpty {
            VStack(spacing: 18) {
                WaveBars(level: model.level, live: model.phase == .recording, barWidth: 8, height: 70)
                Text(model.phase == .transcribing ? "Transcribing…"
                     : model.isActive ? (model.engineReady ? "Listening. Words appear a moment after each pause." : "Recording.")
                     : "Finishing…")
                    .font(.system(.callout, design: .rounded)).foregroundStyle(Theme.dim)
                    .multilineTextAlignment(.center).padding(.horizontal, 40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TranscriptList(lines: model.doc.lines, query: query, follow: $follow,
                           revision: model.revision, jumpTo: $jumpTo)
        }
    }

    @ViewBuilder private var controls: some View {
        if model.reviewing { reviewControls } else if model.phase == .transcribing { fileControls } else { meetingControls }
    }

    @State private var confirmDelete = false

    /// A finished file stays on screen until Save or Delete (0.5.6, his ask).
    private var reviewControls: some View {
        VStack(spacing: 10) {
            if let err = model.lastError {
                Text(err).font(.footnote).foregroundStyle(Theme.record).multilineTextAlignment(.center)
            }
            Text("Done: \(model.doc.wordCount) words. Tap the title to rename it.")
                .font(.footnote).foregroundStyle(Theme.dim)
            HStack(spacing: 12) {
                Button(role: .destructive) { confirmDelete = true } label: {
                    Text("Delete").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).tint(Theme.record)
                Button { model.finishReview() } label: {
                    Text("Save").font(.body.weight(.semibold)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(Theme.cyan)
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 6)
        .background(.ultraThinMaterial.opacity(0.9))
        .overlay(alignment: .top) { Rectangle().fill(Theme.cardStroke).frame(height: 1) }
        .confirmationDialog("Delete this transcript?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.discardReview() }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var fileControls: some View {
        VStack(spacing: 10) {
            if let f = model.fileProgress {
                ProgressBar(fraction: f, label: "Transcribing")
            } else {
                IndeterminateBar()
            }
            HStack {
                Text(model.fileProgress.map { "\(Int($0 * 100))% · \(model.doc.wordCount) words" } ?? "Getting the file…")
                    .font(.caption.monospacedDigit()).foregroundStyle(Theme.dim)
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelFile() }.font(.callout.weight(.semibold))
            }
            Text("Keep Spiel open until it finishes.").font(.footnote).foregroundStyle(Theme.dim)
        }
        .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 6)
        .background(.ultraThinMaterial.opacity(0.9))
        .overlay(alignment: .top) { Rectangle().fill(Theme.cardStroke).frame(height: 1) }
    }

    private var meetingControls: some View {
        VStack(spacing: 10) {
            if let err = model.lastError {
                Text(err).font(.footnote).foregroundStyle(Theme.record).multilineTextAlignment(.center)
            }
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(clock(model.elapsed(now: ctx.date)))
                            .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(Theme.ink)
                    }
                    Text("\(model.doc.wordCount) words").font(.caption).foregroundStyle(Theme.dim)
                }
                .frame(width: 96, alignment: .leading)
                Spacer()
                if model.isActive {
                    RecordButton(recording: model.phase == .recording) { model.stop() }
                } else {
                    ProgressView().frame(width: 70, height: 70)
                }
                Spacer()
                HStack(spacing: 14) {
                    if model.isActive {
                        WaveBars(level: model.level, live: model.phase == .recording, barWidth: 3, height: 26)
                        Button { model.phase == .paused ? model.resume() : model.pause() } label: {
                            Image(systemName: model.phase == .paused ? "play.fill" : "pause.fill")
                                .font(.system(size: 18, weight: .semibold)).foregroundStyle(Theme.ink)
                                .frame(width: 44, height: 44).background(Theme.card, in: Circle())
                        }
                        .accessibilityLabel(model.phase == .paused ? "Resume" : "Pause")
                    } else {
                        Text(model.finishing ? "Catching up" : model.labellingSpeakers ? "Labelling" : "Saving").font(.caption.weight(.semibold)).foregroundStyle(Theme.cyan)
                    }
                }
                .frame(width: 96, alignment: .trailing)
            }
        }
        .padding(.horizontal, 22).padding(.top, 14).padding(.bottom, 6)
        .background(.ultraThinMaterial.opacity(0.9))
        .overlay(alignment: .top) { Rectangle().fill(Theme.cardStroke).frame(height: 1) }
    }

    private func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct RecordButton: View {
    let recording: Bool
    let stop: () -> Void
    @State private var pulse = false
    var body: some View {
        Button(action: stop) {
            ZStack {
                Circle().stroke(Theme.record.opacity(0.35), lineWidth: 6)
                    .scaleEffect(pulse && recording ? 1.18 : 1).opacity(pulse && recording ? 0 : 1)
                Circle().fill(Theme.record)
                RoundedRectangle(cornerRadius: 6).fill(.white).frame(width: 24, height: 24)
            }
            .frame(width: 70, height: 70)
            .shadow(color: Theme.record.opacity(0.45), radius: 12, y: 5)
        }
        .accessibilityLabel("Stop")
        .onAppear { withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { pulse = true } }
    }
}

/// The model load as two steps. Step 1 (download) has a real fraction; step 2 (CoreML
/// compiling for the Neural Engine) reports none, so its bar moves without claiming a
/// percentage and the elapsed time shows it is still working.
struct LoadProgress: View {
    let step: ListenModel.LoadStep
    let text: String

    var body: some View {
        VStack(spacing: 12) {
            Text("Step \(step.step) of 2").font(.caption.weight(.semibold)).tracking(1.2)
                .foregroundStyle(Theme.dim)
            if let f = step.fraction {
                ProgressBar(fraction: f)
                Text("\(Int(f * 100))%").font(.system(.title3, design: .rounded).monospacedDigit().weight(.semibold))
                    .foregroundStyle(Theme.ink)
            } else {
                IndeterminateBar()
                TimelineView(.periodic(from: step.since, by: 1)) { ctx in
                    let secs = max(0, Int(ctx.date.timeIntervalSince(step.since)))
                    Text(String(format: "%d:%02d", secs / 60, secs % 60))
                        .font(.system(.title3, design: .rounded).monospacedDigit().weight(.semibold))
                        .foregroundStyle(Theme.ink)
                }
            }
            Text(text).font(.system(.callout, design: .rounded)).multilineTextAlignment(.center)
                .foregroundStyle(Theme.dim)
        }
    }
}

struct ProgressBar: View {
    let fraction: Double
    var label = "Download"
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.card).overlay(Capsule().stroke(Theme.cardStroke))
                Capsule().fill(Theme.wave).frame(width: max(8, g.size.width * min(max(fraction, 0), 1)))
                    .animation(.easeOut(duration: 0.3), value: fraction)
            }
        }
        .frame(height: 10)
        .accessibilityElement().accessibilityLabel(label).accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

/// A segment sliding along the track: working, with no percentage to claim.
struct IndeterminateBar: View {
    @State private var x: CGFloat = -0.35
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.card).overlay(Capsule().stroke(Theme.cardStroke))
                Capsule().fill(Theme.wave).frame(width: g.size.width * 0.35)
                    .offset(x: g.size.width * x)
            }
            .clipShape(Capsule())
        }
        .frame(height: 10)
        .onAppear { withAnimation(.easeInOut(duration: 1.3).repeatForever(autoreverses: true)) { x = 1.0 } }
        .accessibilityElement().accessibilityLabel("Preparing")
    }
}

struct HomeHero: View {
    let onNew: () -> Void
    var onFile: (() -> Void)?
    var buttonTitle = "New meeting"
    var buttonIcon = "mic.fill"
    var note: String?
    @State private var recent: [SavedTranscript] = []

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                VStack(spacing: 14) {
                    WaveBars(barWidth: 9, height: 84)
                        .padding(.vertical, 26).padding(.horizontal, 34)
                        .background(Theme.ink, in: RoundedRectangle(cornerRadius: 40, style: .continuous))
                        .shadow(color: Theme.violet.opacity(0.35), radius: 30, y: 10)
                    Text("Spiel").font(.system(size: 40, weight: .bold, design: .rounded)).foregroundStyle(Theme.ink)
                    Text("Live transcripts of the room you're in.\nTranscribed right here on this iPhone.")
                        .font(.system(.callout, design: .rounded)).foregroundStyle(Theme.dim)
                        .multilineTextAlignment(.center)
                }
                .padding(.top, 30)
                Button(action: onNew) { Label(buttonTitle, systemImage: buttonIcon) }
                    .buttonStyle(GradientButtonStyle())
                    .padding(.horizontal, 30)
                if let onFile {
                    Button(action: onFile) { Label("Transcribe an audio file", systemImage: "waveform.badge.plus") }
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                }
                if let note {
                    Text(note).font(.footnote).foregroundStyle(Theme.dim)
                        .multilineTextAlignment(.center).padding(.horizontal, 40)
                }
                if !recent.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("RECENT").font(.caption.weight(.semibold)).foregroundStyle(Theme.dim).tracking(1.2)
                        ForEach(recent.prefix(4)) { item in
                            NavigationLink { SavedTranscriptView(item: item) } label: { TranscriptCard(item: item) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 30)
        }
        .onAppear { recent = SavedTranscript.all() }
    }
}

// MARK: - New meeting

struct NewMeetingSheet: View {
    @EnvironmentObject var model: ListenModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var ctx = MeetingContext()

    enum Choice: Hashable { case meeting(MeetingContext.Meeting), dateTime, custom }
    @State private var choice: Choice = .dateTime
    @State private var custom = ""
    @AppStorage("addLocation") private var addLocation = false
    @AppStorage("keepAudio") private var keepAudio = false
    @AppStorage("labelSpeakers") private var labelSpeakers = true
    @AppStorage("voiceHintDismissed") private var voiceHintDismissed = false
    @State private var now = Date()
    @FocusState private var customFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    section("TITLE") {
                        VStack(spacing: 10) {
                            ForEach(ctx.meetings) { m in
                                option(.meeting(m), icon: "calendar", title: m.title,
                                       detail: "\(m.start.formatted(date: .omitted, time: .shortened)) – \(m.end.formatted(date: .omitted, time: .shortened))\(m.location.map { " · \($0)" } ?? "")",
                                       dot: m.calendarColor.map { Color(cgColor: $0) })
                            }
                            if let note = ctx.calendarNote, ctx.meetings.isEmpty {
                                Text(note).font(.footnote).foregroundStyle(Theme.dim).frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4)
                            }
                            option(.dateTime, icon: "clock", title: ListenModel.dateTitle(now), detail: "Date and time")
                            HStack(spacing: 12) {
                                Image(systemName: "pencil").frame(width: 22).foregroundStyle(Theme.cyan)
                                TextField("Custom title", text: $custom)
                                    .focused($customFocused)
                                    .font(.system(.body, design: .rounded))
                                    .submitLabel(.done)
                                    .onChange(of: customFocused) { if customFocused { choice = .custom } }
                            }
                            .card(padding: 14, radius: 14)
                            .overlay(selectedRing(choice == .custom))
                        }
                    }
                    section("OPTIONS") {
                        VStack(spacing: 10) {
                            Toggle(isOn: $addLocation) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label("Add location", systemImage: "mappin.and.ellipse")
                                    if addLocation {
                                        Text(locationText).font(.caption).foregroundStyle(Theme.dim)
                                    }
                                }
                            }
                            .card(padding: 14, radius: 14)
                            Toggle(isOn: $keepAudio) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label("Keep audio", systemImage: "waveform")
                                    Text("Saved with the transcript, about 14 MB an hour.").font(.caption).foregroundStyle(Theme.dim)
                                }
                            }
                            .card(padding: 14, radius: 14)
                            Toggle(isOn: $labelSpeakers) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Label("Label speakers", systemImage: "person.2.wave.2")
                                    Text("Speaker 1, Speaker 2… added when you stop. On this iPhone only.").font(.caption).foregroundStyle(Theme.dim)
                                }
                            }
                            .card(padding: 14, radius: 14)
                            // One quiet hint, shown until the voice is set up or dismissed.
                            if labelSpeakers, !voiceHintDismissed, VoiceProfile.load() == nil {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Image(systemName: "person.wave.2").foregroundStyle(Theme.dim)
                                    Text("Set up your voice (gear → Your Voice) so your lines say “Me”.")
                                        .font(.caption).foregroundStyle(Theme.dim)
                                    Spacer(minLength: 0)
                                    Button { voiceHintDismissed = true } label: { Image(systemName: "xmark").font(.caption2) }
                                        .foregroundStyle(Theme.dim)
                                        .accessibilityLabel("Hide this tip")
                                }
                                .padding(.horizontal, 6)
                            }
                        }
                        .tint(Theme.violet)
                    }
                }
                .padding(20)
            }
            .themed()
            .safeAreaInset(edge: .bottom) {
                Button {
                    let fromCalendar = calendarLocation
                    model.start(title: chosenTitle, location: addLocation ? fromCalendar : nil, keepAudio: keepAudio)
                    // The phone's position is looked up only now, after Start, and only
                    // when the calendar event didn't name a place.
                    if addLocation && fromCalendar == nil { model.addCurrentLocation() }
                    dismiss()
                } label: { Label("Start listening", systemImage: "mic.fill") }
                .buttonStyle(GradientButtonStyle())
                .disabled(choice == .custom && custom.trimmingCharacters(in: .whitespaces).isEmpty)
                .padding(.horizontal, 20).padding(.vertical, 10)
            }
            .navigationTitle("New meeting")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.large])
        .presentationBackground(Theme.navyBottom)
        .task {
            now = Date()
            await ctx.loadMeetings(now: now)
            if let first = ctx.meetings.first, choice == .dateTime { choice = .meeting(first) }
            if addLocation { ctx.requestPermissionIfNeeded() }
        }
        .onChange(of: addLocation) { if addLocation { ctx.requestPermissionIfNeeded() } }
    }

    private var chosenTitle: String {
        switch choice {
        case .meeting(let m): return m.title
        case .dateTime: return ListenModel.dateTitle(now)
        case .custom: return custom.trimmingCharacters(in: .whitespaces)
        }
    }

    /// The calendar event's own location (it names the room), if the title came from one.
    private var calendarLocation: String? {
        if case .meeting(let m) = choice, let l = m.location { return l }
        return nil
    }

    private var locationText: String {
        if case .meeting(let m) = choice, let l = m.location { return "\(l) (from the calendar)" }
        return ctx.locationNote ?? "Where you are, looked up when you start"
    }

    private func section<C: View>(_ label: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(Theme.dim).tracking(1.2)
            c()
        }
    }

    private func option(_ c: Choice, icon: String, title: String, detail: String, dot: Color? = nil) -> some View {
        Button {
            choice = c
            customFocused = false
        } label: {
            HStack(spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: icon).frame(width: 22).foregroundStyle(Theme.cyan)
                    if let dot { Circle().fill(dot).frame(width: 7, height: 7).offset(x: 3, y: 3) }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(.body, design: .rounded).weight(.semibold)).foregroundStyle(Theme.ink)
                        .multilineTextAlignment(.leading)
                    Text(detail).font(.caption).foregroundStyle(Theme.dim).lineLimit(1)
                }
                Spacer()
                if choice == c { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.wave) }
            }
            .card(padding: 14, radius: 14)
            .overlay(selectedRing(choice == c))
        }
        .buttonStyle(.plain)
    }

    private func selectedRing(_ on: Bool) -> some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .stroke(on ? AnyShapeStyle(Theme.wave) : AnyShapeStyle(Color.clear), lineWidth: 1.5)
    }
}

// MARK: - Export, text size, toast

struct ExportItems: View {
    let plain: String
    let timed: String
    let file: URL?
    let audio: URL?
    @Binding var toast: String?

    var body: some View {
        Button { UIPasteboard.general.string = plain; toast = "Copied" } label: {
            Label("Copy text", systemImage: "doc.on.doc")
        }
        Button { UIPasteboard.general.string = timed; toast = "Copied with timestamps" } label: {
            Label("Copy with timestamps", systemImage: "clock")
        }
        ShareLink(item: timed) { Label("Share text…", systemImage: "square.and.arrow.up") }
        if let file {
            ShareLink(item: file) { Label("Share Markdown file…", systemImage: "doc.richtext") }
        }
        if let audio, FileManager.default.fileExists(atPath: audio.path) {
            ShareLink(item: audio) { Label("Share audio…", systemImage: "waveform") }
        }
    }
}

struct TextSizeItems: View {
    @Binding var size: Double
    var body: some View {
        Section("Text size") {
            Button { size = min(TextSize.range.upperBound, size + 2) } label: { Label("Larger", systemImage: "textformat.size.larger") }
            Button { size = max(TextSize.range.lowerBound, size - 2) } label: { Label("Smaller", systemImage: "textformat.size.smaller") }
        }
    }
}

struct Toast: View {
    @Binding var text: String?
    var body: some View {
        if let text {
            Label(text, systemImage: "checkmark.circle.fill")
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task {
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    withAnimation { self.text = nil }
                }
        }
    }
}

// MARK: - Library

struct SavedTranscript: Identifiable, Hashable {
    let url: URL
    let title: String
    let date: Date
    let location: String?
    let duration: TimeInterval?
    let words: Int?
    /// The recording's file name in the transcript, and the file if it is there: it
    /// isn't for a moment after Stop, or if someone deleted it in the Files app.
    let audioName: String?
    let audio: URL?
    var id: URL { url }

    static func all() -> [SavedTranscript] {
        let folder = TranscriptStore.defaultFolder
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return urls.filter { $0.pathExtension == "md" }.map { url in
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let f = TranscriptDocument.parseFrontmatter(text)?.fields ?? [:]
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let started = f["started"].flatMap { ISO8601DateFormatter().date(from: $0) }
            let audio = f["audio"].map { folder.appendingPathComponent($0) }
                .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
            return SavedTranscript(url: url, title: f["title"] ?? url.deletingPathExtension().lastPathComponent,
                                   date: started ?? modified, location: f["location"],
                                   duration: f["duration_s"].flatMap(Double.init), words: f["words"].flatMap(Int.init),
                                   audioName: f["audio"], audio: audio)
        }.sorted { $0.date > $1.date }
    }
}

struct TranscriptCard: View {
    let item: SavedTranscript
    /// Off inside a List row, which draws its own disclosure chevron.
    var chevron = true
    /// Speaker labels are still being worked out in the background (0.6.1).
    var labelling = false
    var body: some View {
        HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 3).fill(Theme.wave).frame(width: 4)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.system(.headline, design: .rounded)).foregroundStyle(Theme.ink).lineLimit(2)
                HStack(spacing: 10) {
                    Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    if let d = item.duration { Text(TranscriptDocument.formatDuration(d)) }
                    if let w = item.words { Text("\(w) words") }
                }
                .font(.caption).foregroundStyle(Theme.dim)
                if let l = item.location {
                    Label(l, systemImage: "mappin.and.ellipse").font(.caption).foregroundStyle(Theme.dim).lineLimit(1)
                }
                if labelling { LabellingTag() }
            }
            Spacer()
            if item.audio != nil { Image(systemName: "waveform").foregroundStyle(Theme.cyan) }
            if chevron { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(Theme.dim) }
        }
        .card(padding: 14, radius: 16)
    }
}

/// "Labelling speakers…": small, on a transcript whose labels are still coming (0.6.1).
struct LabellingTag: View {
    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini).tint(Theme.cyan)
            Text("Labelling speakers…").font(.caption.weight(.semibold)).foregroundStyle(Theme.cyan)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Theme.cyan.opacity(0.12), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

struct SavedTranscriptView: View {
    let item: SavedTranscript
    @ObservedObject private var labels = SpeakerLabelWorker.shared
    @State private var query = ""
    @State private var jumpTo: Int?
    @State private var toast: String?
    @State private var text = ""
    @State private var timeline: RecordingTimeline?
    @State private var audio: URL?
    @ObservedObject private var recordings = RecordingFinisher.shared
    @StateObject private var player = Player()
    @AppStorage(TextSize.key) private var size = TextSize.standard

    var body: some View {
        let all = lines(fromBody: text, timeline: timeline)
        VStack(spacing: 0) {
            if labels.isPending(item.url) {
                HStack { LabellingTag(); Spacer() }.padding(.horizontal, 16).padding(.top, 8)
            }
            TranscriptList(lines: all, query: query, jumpTo: $jumpTo,
                           onStamp: audio == nil ? nil : { player.play(at: $0) })
            if let audio { PlayerBar(player: player, url: audio) }
        }
        .themed()
        .onChange(of: jumpTo) { if jumpTo != nil { query = "" } }
        .searchable(text: $query, prompt: "Search this meeting")
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    ExportItems(plain: all.filter { !$0.isMarker }.map(\.text).joined(separator: "\n\n"),
                                timed: text, file: item.url, audio: audio, toast: $toast)
                    TextSizeItems(size: $size)
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .overlay(alignment: .top) { Toast(text: $toast) }
        .onAppear { reload() }
        // The labels landed while this transcript was open: show them in place.
        .onChange(of: labels.finishedCount) { reload() }
        .onChange(of: recordings.finishedCount) { reload() }
        .onDisappear { player.stop() }
    }

    private func reload() {
        let raw = (try? String(contentsOf: item.url, encoding: .utf8)) ?? ""
        let parsed = TranscriptDocument.parseFrontmatter(raw)
        if audio == nil, let name = item.audioName {
            let url = TranscriptStore.defaultFolder.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { player.load(url); audio = url }
        }
        text = parsed?.body ?? raw
        timeline = parsed.map {
            RecordingTimeline(fields: $0.fields, body: $0.body, recordingSeconds: player.duration > 0 ? player.duration : nil)
        }
    }
}

// MARK: - Audio playback

@MainActor
final class Player: ObservableObject {
    @Published var playing = false
    @Published var time: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    private var p: AVAudioPlayer?
    private var timer: Timer?

    func load(_ url: URL) {
        p = try? AVAudioPlayer(contentsOf: url)
        p?.prepareToPlay()
        duration = p?.duration ?? 0
    }
    func play(at t: TimeInterval? = nil) {
        guard let p else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        if let t { p.currentTime = min(max(0, t), p.duration) }
        p.play(); playing = true
        #if DEBUG
        if let t { DiagnosticLog.write("playback asked for \(String(format: "%.2f", t)) s, player at \(String(format: "%.2f", p.currentTime)) s of \(String(format: "%.2f", p.duration)) s") }
        #endif
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                self.time = self.p?.currentTime ?? 0
                if self.p?.isPlaying == false { self.playing = false }
            }
        }
    }
    func toggle() { playing ? pause() : play() }
    func pause() { p?.pause(); playing = false }
    func seek(_ t: TimeInterval) { p?.currentTime = t; time = t }
    func stop() { p?.stop(); playing = false; timer?.invalidate() }
}

struct PlayerBar: View {
    @ObservedObject var player: Player
    let url: URL
    var body: some View {
        HStack(spacing: 14) {
            Button { player.toggle() } label: {
                Image(systemName: player.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 46, height: 46).background(Theme.wave, in: Circle())
            }
            .accessibilityLabel(player.playing ? "Pause" : "Play")
            VStack(spacing: 4) {
                Slider(value: Binding(get: { player.time }, set: { player.seek($0) }), in: 0...max(1, player.duration))
                HStack {
                    Text(TranscriptDocument.formatOffset(player.time))
                    Spacer()
                    Text(TranscriptDocument.formatOffset(player.duration))
                }
                .font(.caption2.monospacedDigit()).foregroundStyle(Theme.dim)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
        .background(.ultraThinMaterial.opacity(0.9))
        .overlay(alignment: .top) { Rectangle().fill(Theme.cardStroke).frame(height: 1) }
    }
}


/// Settings → Speech Model: the automatic pick, and the "Most accurate" upgrade this
/// iPhone can run. Only the two models that make sense here are listed.
struct SpeechModelSheet: View {
    @EnvironmentObject var model: ListenModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirming: SpeechModel?

    var body: some View {
        NavigationStack {
            List {
                let int8 = model.int8Supported
                do {
                    Section {
                        ForEach(SpeechModel.offered(int8: int8)) { m in
                            Button { if m != model.speechModel { confirming = m } } label: {
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(m.title).font(.body.weight(.semibold))
                                            if m == SpeechModel.recommended(int8: int8) {
                                                Text("Recommended").font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                                    .background(Theme.cyan.opacity(0.2), in: Capsule())
                                            }
                                        }
                                        Text("\(m.note) Download \(m.sizeText).").font(.footnote).foregroundStyle(Theme.dim)
                                    }
                                    Spacer()
                                    if m == model.speechModel {
                                        if model.switchingModel { ProgressView() } else { Image(systemName: "checkmark").foregroundStyle(Theme.cyan) }
                                    }
                                }
                            }
                            .disabled(model.inSession || model.switchingModel)
                        }
                    } footer: {
                        Text(model.inSession ? "Finish the meeting to change the model." :
                             "Spiel picked the recommended model for this iPhone. The other one replaces it after it downloads, and Spiel keeps using the current one until then.")
                    }
                }
            }
            .navigationTitle("Speech Model")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert("Switch to \(confirming?.title ?? "")?", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
                Button("Download \(confirming?.sizeText ?? "")") { if let m = confirming { model.switchModel(to: m) }; confirming = nil }
                Button("Cancel", role: .cancel) { confirming = nil }
            } message: {
                Text("Wi-Fi is recommended. The current model is removed once the new one is ready.")
            }
        }
        .preferredColorScheme(.dark)
    }
}
