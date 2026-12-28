import AppKit
import Foundation
import SpielCore

/// The Listen sidebar: a tall, narrow, always-on-top panel at the right edge of the
/// screen with an editable title, a level meter, a running counter and the transcript
/// growing paragraph by paragraph, newest at the bottom. Designed for glancing at
/// from the chair during a meeting, not for editing.
///
/// Why not `RecordingPanel`: that one is a 420×150 meter whose `tail()` binary
/// search re-lays out the whole string on every change — fine for a sentence,
/// a real cost at 60,000 characters. This panel holds the text in an `NSTextView`
/// and only ever touches the paragraph that changed, plus the one or two whose
/// age just crossed the recency threshold.
///
/// Rules (design §4c): never a modal, never activates the app, never steals focus.
/// The one keyboard interaction is the title field, and only when clicked.
@MainActor
final class ListenPanel {

    var onTitleChanged: ((String) -> Void)?
    var onPause: (() -> Void)?
    var onResume: (() -> Void)?
    var onStop: (() -> Void)?
    var onScreenshot: (() -> Void)?
    var onCopy: (() -> Void)?
    var onOpen: (() -> Void)?

    /// Text newer than this is full brightness; older is dimmed.
    static let recentSeconds: TimeInterval = 30
    static let width: CGFloat = 380
    static let edgeInset: CGFloat = 12

    private var panel: KeyablePanel?
    private var titleField: NSTextField!
    private var meter: LevelBars!
    private var counterLabel: NSTextField!
    private var scrollView: NSScrollView!
    private var textView: NSTextView!
    private var newestPill: NSButton!
    private var pauseButton: NSButton!
    private var stopButton: NSButton!
    private var screenshotButton: NSButton!
    private var copyButton: NSButton!
    private var openButton: NSButton!
    private var doneButton: NSButton!
    private var summaryLabel: NSTextField!
    private var labellingLabel: NSTextField!
    private var titleDelegate: TitleDelegate!
    /// The progress text beside the meter and Stop beside Pause; a file has neither
    /// meter nor Pause, so there both start at the left margin.
    private var liveLayout: [NSLayoutConstraint] = []
    private var fileLayout: [NSLayoutConstraint] = []

    private var doc = TranscriptDocument()
    /// What is currently rendered, per paragraph: its text-storage range and
    /// whether it has been dimmed. Kept so an append touches one range.
    private var rendered: [(text: String, range: NSRange, dimmed: Bool)] = []
    private var autoScroll = true
    private var tintTimer: Timer?
    private var lastMeterDraw = Date.distantPast
    private var isDone = false
    private var copiedResetWork: DispatchWorkItem?

    private static let bodyFont = NSFont.systemFont(ofSize: 16)
    private static let stampFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private static let nameFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let nameColor = NSColor(calibratedWhite: 0.85, alpha: 1)
    private static let bright = NSColor(calibratedWhite: 0.96, alpha: 1)
    private static let dim = NSColor(calibratedWhite: 0.70, alpha: 1)
    private static let stampColor = NSColor(calibratedWhite: 0.55, alpha: 1)
    private static let markerColor = NSColor(calibratedRed: 0.95, green: 0.75, blue: 0.35, alpha: 1)

    // MARK: - Lifecycle

    /// A new session: reset everything, show the panel in the live state.
    func begin(title: String, document: TranscriptDocument) {
        if panel == nil { build() }
        isDone = false
        autoScroll = true
        titleField.stringValue = title
        titleField.placeholderString = "Untitled"
        summaryLabel.isHidden = true
        labellingLabel.isHidden = true
        counterLabel.isHidden = false
        meter.isHidden = false
        setFileLayout(false)
        pauseButton.isHidden = false
        pauseButton.title = "Pause"
        stopButton.isHidden = false
        stopButton.title = "Stop"
        screenshotButton.isHidden = false
        screenshotButton.isEnabled = true
        copyButton.isHidden = true
        openButton.isHidden = true
        doneButton.isHidden = true
        newestPill.isHidden = true
        pauseButton.isEnabled = true
        stopButton.isEnabled = true
        rendered.removeAll()
        textView.textStorage?.setAttributedString(NSAttributedString(string: ""))
        setDocument(document)
        place()
        panel?.orderFrontRegardless()
        tintTimer?.invalidate()
        tintTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.retint() }
        }
    }

    /// The same panel for an audio file: no meter, Pause or Screenshot, and Stop cancels.
    func beginFile(title: String, document: TranscriptDocument) {
        begin(title: title, document: document)
        meter.isHidden = true
        setFileLayout(true)
        pauseButton.isHidden = true
        screenshotButton.isHidden = true
        stopButton.title = "Cancel"
        counterLabel.stringValue = "Transcribing…"
    }

    private func setFileLayout(_ file: Bool) {
        NSLayoutConstraint.deactivate(file ? liveLayout : fileLayout)
        NSLayoutConstraint.activate(file ? fileLayout : liveLayout)
    }

    func setFileProgress(done: TimeInterval, total: TimeInterval, words: Int) {
        let share = total > 0 ? "\(min(100, Int(done / total * 100)))%" : "\(Int(done) / 60) min"
        counterLabel.stringValue = "Transcribing · \(share) · \(words.formatted()) words"
    }

    func setPaused(_ paused: Bool) {
        pauseButton.title = paused ? "Resume" : "Pause"
    }

    func setFinishing() {
        pauseButton.isEnabled = false
        stopButton.isEnabled = false
        screenshotButton.isEnabled = false
        counterLabel.stringValue = "Finishing…"
    }

    /// The top bar swaps to the summary and Copy / Open / Done; the body stays.
    func setDone(summary: String, document: TranscriptDocument) {
        isDone = true
        setDocument(document)
        tintTimer?.invalidate(); tintTimer = nil
        // Everything reads as "past" once the session is over.
        for i in rendered.indices where !rendered[i].dimmed { applyTint(index: i, dimmed: true) }
        if autoScroll { scrollToEnd() }
        summaryLabel.stringValue = summary
        summaryLabel.isHidden = false
        counterLabel.isHidden = true
        meter.isHidden = true
        pauseButton.isHidden = true
        stopButton.isHidden = true
        screenshotButton.isHidden = true
        copyButton.isHidden = false
        copyButton.title = "Copy"
        openButton.isHidden = false
        doneButton.isHidden = false
        panel?.orderFrontRegardless()
    }

    /// "Labelling speakers…" between Open and Done, finished state only. It has its own
    /// space in the button row, so nothing moves when it comes or goes.
    func setLabelling(_ on: Bool) {
        labellingLabel?.isHidden = !(on && isDone)
    }

    func hide() {
        tintTimer?.invalidate(); tintTimer = nil
        panel?.orderOut(nil)
    }

    /// Ends any edit of the title now, so a name typed without Return goes to the
    /// transcript it was typed for, not to the session about to start.
    func commitTitle() {
        guard titleField?.currentEditor() != nil else { return }
        panel?.makeFirstResponder(nil)
    }

    var title: String { titleField?.stringValue ?? "" }

    func setCounter(elapsed: TimeInterval, words: Int, paused: Bool) {
        let mins = Int(elapsed) / 60, secs = Int(elapsed) % 60
        let state = paused ? "Paused" : "Listening"
        counterLabel.stringValue = "\(state) · \(String(format: "%d:%02d", mins, secs)) · \(words.formatted()) words"
    }

    func flashCopied() {
        copyButton.title = "Copied"
        copiedResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.copyButton.title = "Copy" }
        copiedResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Throttled to 15 Hz like `RecordingPanel`; the audio thread calls this often.
    func update(level: Float) {
        guard let meter, !meter.isHidden else { return }
        meter.push(level)
        let now = Date()
        guard now.timeIntervalSince(lastMeterDraw) >= 1.0 / 15.0 else { return }
        lastMeterDraw = now
        meter.needsDisplay = true
    }

    // MARK: - Transcript rendering

    /// Renders the difference between `doc` and what is on screen. The common case
    /// — the last paragraph grew, or one was appended — touches one range. Anything
    /// else (a marker inserted, a pause correction shifting offsets) rebuilds.
    func setDocument(_ newDoc: TranscriptDocument) {
        let oldLines = isDone ? doc.paragraphs.map(PanelLine.init) : []
        doc = newDoc
        guard let storage = textView.textStorage else { return }
        let paragraphs = newDoc.paragraphs
        let common = rendered.count
        let incremental: Bool = {
            guard paragraphs.count >= common else { return false }
            guard common > 0 else { return true }
            // Every already-rendered paragraph except the last must be unchanged.
            for i in 0..<(common - 1) where Self.line(paragraphs[i]) != rendered[i].text { return false }
            return true
        }()
        guard incremental else {
            rebuild(storage, paragraphs, oldLines)
            return
        }
        storage.beginEditing()
        if common > 0 {
            let newLast = Self.line(paragraphs[common - 1])
            if newLast != rendered[common - 1].text {
                // The newest paragraph grew: replace just its range. It is the last
                // range in the storage, so nothing after it shifts.
                let old = rendered[common - 1]
                // (After Stop, labelling can split it: then it stays dimmed.)
                let attributed = Self.attributed(paragraphs[common - 1], dimmed: isDone)
                storage.replaceCharacters(in: old.range, with: attributed)
                rendered[common - 1] = (newLast, NSRange(location: old.range.location, length: attributed.length), isDone)
            }
        }
        for i in common..<paragraphs.count {
            let sep = storage.length == 0 ? "" : "\n\n"
            let start = storage.length + sep.utf16.count
            let attributed = Self.attributed(paragraphs[i], dimmed: isDone)
            storage.append(NSAttributedString(string: sep, attributes: [.font: Self.bodyFont]))
            storage.append(attributed)
            rendered.append((Self.line(paragraphs[i]), NSRange(location: start, length: attributed.length), isDone))
        }
        storage.endEditing()
        if autoScroll { scrollToEnd() }
    }

    private func rebuild(_ storage: NSTextStorage, _ paragraphs: [TranscriptDocument.Paragraph], _ oldLines: [PanelLine]) {
        // Labels landing on a finished transcript someone has scrolled up in: keep the
        // same words at the top. (Replacing the text can itself report a scroll, so
        // whether to follow the end is decided before.)
        let follow = autoScroll
        let keep = !follow && !oldLines.isEmpty && oldLines.count == rendered.count ? topPosition(oldLines) : nil
        rendered.removeAll()
        let out = NSMutableAttributedString()
        let now = Date()
        for (i, p) in paragraphs.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n\n", attributes: [.font: Self.bodyFont])) }
            let dimmed = isDone || now.timeIntervalSince(p.appendedAt) > Self.recentSeconds
            let a = Self.attributed(p, dimmed: dimmed)
            rendered.append((Self.line(p), NSRange(location: out.length, length: a.length), dimmed))
            out.append(a)
        }
        storage.setAttributedString(out)
        if follow { scrollToEnd() } else if let keep { scroll(to: keep, paragraphs.map(PanelLine.init)) }
    }

    private static func line(_ p: TranscriptDocument.Paragraph) -> String { PanelLine(p).string }

    private static func attributed(_ p: TranscriptDocument.Paragraph, dimmed: Bool) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        para.lineSpacing = 2
        if p.isMarker {
            return NSAttributedString(string: p.text, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                .foregroundColor: markerColor, .paragraphStyle: para,
            ])
        }
        let line = PanelLine(p)
        let s = NSMutableAttributedString(string: line.stamp, attributes: [
            .font: stampFont, .foregroundColor: stampColor, .paragraphStyle: para,
        ])
        if !line.name.isEmpty {
            s.append(NSAttributedString(string: line.name, attributes: [
                .font: nameFont, .foregroundColor: nameColor, .paragraphStyle: para,
            ]))
        }
        s.append(NSAttributedString(string: line.text, attributes: [
            .font: bodyFont, .foregroundColor: dimmed ? dim : bright, .paragraphStyle: para,
        ]))
        return s
    }

    // MARK: - Reading position

    private func scrollToEnd() {
        // A finished transcript is dimmed or re-cut all at once, and the text view then
        // only estimates its height: without a full layout "the end" lands pages short.
        // Not while live, where this runs for every sentence.
        if isDone, let tlm = textView.textLayoutManager { tlm.ensureLayout(for: tlm.documentRange) }
        textView.scrollToEndOfDocument(nil)
    }

    /// The transcript position at the top of the visible text (see `PanelLine`).
    private func topPosition(_ shown: [PanelLine]) -> Int {
        // The first line at least half visible. Asked of the layout itself: the text view's
        // own point-to-character lookup answers with the start of a long paragraph.
        guard let tlm = textView.textLayoutManager, let content = tlm.textContentManager else { return 0 }
        tlm.ensureLayout(for: tlm.documentRange)
        let y = scrollView.contentView.bounds.minY - textView.textContainerInset.height
        guard let fragment = tlm.textLayoutFragment(for: CGPoint(x: 1, y: max(0, y))) else { return 0 }
        let start = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        let lines = fragment.textLineFragments
        let line = lines.first { fragment.layoutFragmentFrame.minY + $0.typographicBounds.midY >= y } ?? lines.last
        let index = start + (line?.characterRange.location ?? 0)
        guard let i = rendered.lastIndex(where: { $0.range.location <= index }) else { return 0 }
        return PanelLine.position(in: shown, line: i, offset: index - rendered[i].range.location)
    }

    private func scroll(to position: Int, _ lines: [PanelLine]) {
        guard let at = PanelLine.find(position, in: lines), at.line < rendered.count,
              let tlm = textView.textLayoutManager, let content = tlm.textContentManager else { return }
        tlm.ensureLayout(for: tlm.documentRange)
        let index = rendered[at.line].range.location + at.offset
        guard let loc = content.location(content.documentRange.location, offsetBy: index) else { return }
        var y: CGFloat?
        tlm.enumerateTextSegments(in: NSTextRange(location: loc), type: .standard, options: []) { _, frame, _, _ in
            y = frame.minY
            return false
        }
        guard let y else { return }
        let limit = max(0, textView.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y + textView.textContainerInset.height), limit)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// Once a second: dim paragraphs whose age just crossed the threshold. Walks
    /// back from the newest and stops at the first already-dimmed one, so the
    /// work is one or two paragraphs, never the whole storage.
    private func retint() {
        let now = Date()
        var i = rendered.count - 1
        while i >= 0, !rendered[i].dimmed {
            if now.timeIntervalSince(doc.paragraphs[i].appendedAt) > Self.recentSeconds {
                applyTint(index: i, dimmed: true)
            }
            i -= 1
        }
    }

    private func applyTint(index i: Int, dimmed: Bool) {
        guard let storage = textView.textStorage, i < rendered.count, i < doc.paragraphs.count else { return }
        let p = doc.paragraphs[i]
        rendered[i].dimmed = dimmed
        guard !p.isMarker else { return }
        let stampLength = PanelLine(p).prefixLength
        let r = rendered[i].range
        guard r.length > stampLength, r.location + r.length <= storage.length else { return }
        storage.addAttribute(.foregroundColor, value: dimmed ? Self.dim : Self.bright,
                             range: NSRange(location: r.location + stampLength, length: r.length - stampLength))
    }

    // MARK: - Building

    private func place() {
        guard let p = panel else { return }
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let height = (screen.height * 0.6).rounded()
        let origin = NSPoint(x: screen.maxX - Self.width - Self.edgeInset,
                             y: screen.midY - height / 2)
        p.setFrame(NSRect(origin: origin, size: NSSize(width: Self.width, height: height)), display: true)
    }

    private func build() {
        let size = NSSize(width: Self.width, height: 600)
        let p = KeyablePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        p.isFloatingPanel = true
        p.level = .statusBar
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        // The panel paints its own dark background, so its controls must render in
        // dark appearance too. Under a light system appearance the buttons drew dark
        // labels on a dark bezel — Pause/Stop illegible (Christopher, 2026-09-25).
        p.appearance = NSAppearance(named: .darkAqua)
        p.ignoresMouseEvents = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true

        let root = RoundedDarkView(frame: NSRect(origin: .zero, size: size))
        root.autoresizingMask = [.width, .height]
        p.contentView = root

        // Top bar ---------------------------------------------------------
        let title = NSTextField(frame: .zero)
        title.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        title.textColor = Self.bright
        title.backgroundColor = .clear
        title.isBordered = false
        title.focusRingType = .none
        title.placeholderString = "Untitled"
        title.lineBreakMode = .byTruncatingTail
        title.cell?.usesSingleLineMode = true
        titleDelegate = TitleDelegate { [weak self] text in self?.onTitleChanged?(text) }
        title.delegate = titleDelegate
        titleField = title

        let bars = LevelBars(frame: .zero)
        meter = bars

        let counter = Self.label(size: 12, color: Self.dim)
        counter.stringValue = "Listening · 0:00 · 0 words"
        counterLabel = counter

        let summary = Self.label(size: 12, color: Self.dim)
        summary.isHidden = true
        summaryLabel = summary

        let labelling = Self.label(size: 11, color: Self.stampColor)
        labelling.stringValue = LabellingHint.text
        labelling.isHidden = true
        labellingLabel = labelling

        // Body ------------------------------------------------------------
        // The scroll view starts at its final width (the panel width less the 10 pt
        // margins the constraints below give it). A text view's flexible-width
        // autoresizing keeps its margin to the clip view, so creating it wider than a
        // zero-size clip view left it 348 pt wider than the panel once layout ran:
        // lines ran off the right edge instead of wrapping.
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: Self.width - 20, height: 100))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let tv = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.isRichText = true
        tv.textContainerInset = NSSize(width: 4, height: 8)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        tv.font = Self.bodyFont
        scroll.documentView = tv
        textView = tv
        scrollView = scroll
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrolled() }
        }

        let pill = NSButton(title: "↓ newest", target: nil, action: nil)
        pill.bezelStyle = .inline
        pill.controlSize = .small
        pill.isHidden = true
        pill.target = self
        pill.action = #selector(jumpToNewest)
        newestPill = pill

        // Bottom bar ------------------------------------------------------
        pauseButton = Self.button("Pause", target: self, action: #selector(pauseTapped))
        stopButton = Self.button("Stop", target: self, action: #selector(stopTapped))
        copyButton = Self.button("Copy", target: self, action: #selector(copyTapped))
        openButton = Self.button("Open", target: self, action: #selector(openTapped))
        doneButton = Self.button("Done", target: self, action: #selector(doneTapped))
        stopButton.keyEquivalent = ""
        let camera = NSImage(systemSymbolName: "camera", accessibilityDescription: "Take Screenshot") ?? NSImage()
        screenshotButton = NSButton(image: camera, target: self, action: #selector(screenshotTapped))
        screenshotButton.bezelStyle = .rounded
        screenshotButton.controlSize = .small
        screenshotButton.toolTip = "Take Screenshot"

        for v in [title, bars, counter, summary, scroll, pill, pauseButton, stopButton, screenshotButton, copyButton, openButton, labelling, doneButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        let m: CGFloat = 14
        liveLayout = [
            counter.leadingAnchor.constraint(equalTo: bars.trailingAnchor, constant: 10),
            stopButton.leadingAnchor.constraint(equalTo: pauseButton.trailingAnchor, constant: 8),
        ]
        fileLayout = [
            counter.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            stopButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
        ]
        NSLayoutConstraint.activate(liveLayout + [
            title.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            title.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            title.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),

            bars.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            bars.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            // 108×22 (was 84×16), so the bars read at a glance from across a desk.
            bars.widthAnchor.constraint(equalToConstant: 108),
            bars.heightAnchor.constraint(equalToConstant: 22),

            counter.centerYAnchor.constraint(equalTo: bars.centerYAnchor),
            counter.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),

            summary.centerYAnchor.constraint(equalTo: bars.centerYAnchor),
            summary.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            summary.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),

            scroll.topAnchor.constraint(equalTo: bars.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m - 4),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -(m - 4)),
            scroll.bottomAnchor.constraint(equalTo: pauseButton.topAnchor, constant: -10),

            pill.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -6),
            pill.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),

            pauseButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            pauseButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            stopButton.bottomAnchor.constraint(equalTo: pauseButton.bottomAnchor),
            screenshotButton.leadingAnchor.constraint(equalTo: stopButton.trailingAnchor, constant: 8),
            screenshotButton.centerYAnchor.constraint(equalTo: stopButton.centerYAnchor),

            copyButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: m),
            copyButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            openButton.leadingAnchor.constraint(equalTo: copyButton.trailingAnchor, constant: 8),
            openButton.bottomAnchor.constraint(equalTo: copyButton.bottomAnchor),
            doneButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -m),
            doneButton.bottomAnchor.constraint(equalTo: copyButton.bottomAnchor),
            labelling.trailingAnchor.constraint(equalTo: doneButton.leadingAnchor, constant: -10),
            labelling.leadingAnchor.constraint(greaterThanOrEqualTo: openButton.trailingAnchor, constant: 8),
            labelling.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),
        ])
        panel = p
    }

    private static func label(size: CGFloat, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        return l
    }

    private static func button(_ title: String, target: AnyObject, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: target, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = NSFont.systemFont(ofSize: 12)
        return b
    }

    // MARK: - Scrolling

    private func scrolled() {
        guard let scrollView, let textView else { return }
        let visible = scrollView.contentView.bounds
        let distanceFromBottom = textView.frame.maxY - visible.maxY
        let atBottom = distanceFromBottom <= 40
        if atBottom != autoScroll {
            autoScroll = atBottom
            newestPill.isHidden = atBottom
        }
    }

    @objc private func jumpToNewest() {
        autoScroll = true
        newestPill.isHidden = true
        scrollToEnd()
    }

    @objc private func pauseTapped() {
        if pauseButton.title == "Pause" { onPause?() } else { onResume?() }
    }
    @objc private func stopTapped() { onStop?() }
    @objc private func screenshotTapped() { onScreenshot?() }
    @objc private func copyTapped() { onCopy?() }
    @objc private func openTapped() { onOpen?() }
    @objc private func doneTapped() { hide() }
}

/// A borderless, non-activating panel that can still take keyboard focus for the
/// title field. `nonactivatingPanel` means becoming key does NOT activate Spiel,
/// so Teams stays frontmost.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class RoundedDarkView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        NSColor(calibratedWhite: 0.09, alpha: 1).setFill()
        bg.fill()
    }
}

/// Twelve bars, same drawing idea as `RecordingPanel`'s meter, small enough to
/// sit beside the counter.
private final class LevelBars: NSView {
    private var levels: [Float] = Array(repeating: 0, count: 12)
    func push(_ level: Float) {
        levels.removeFirst()
        levels.append(min(max(level, 0), 1))
    }
    override func draw(_ dirtyRect: NSRect) {
        let barWidth = bounds.width / CGFloat(levels.count) - 2
        NSColor(calibratedRed: 0.35, green: 0.78, blue: 0.98, alpha: 1).setFill()
        for (i, level) in levels.enumerated() {
            let h = max(3, CGFloat(level) * bounds.height)
            let x = CGFloat(i) * (barWidth + 2)
            let r = NSRect(x: x, y: (bounds.height - h) / 2, width: barWidth, height: h)
            NSBezierPath(roundedRect: r, xRadius: barWidth / 2, yRadius: barWidth / 2).fill()
        }
    }
}

/// Reports the title on every edit end (Return or focus loss), so the file on
/// disk follows the title.
private final class TitleDelegate: NSObject, NSTextFieldDelegate {
    private let onChange: (String) -> Void
    init(onChange: @escaping (String) -> Void) { self.onChange = onChange }
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        onChange(field.stringValue)
    }
}
