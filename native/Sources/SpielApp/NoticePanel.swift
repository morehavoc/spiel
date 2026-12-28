import AppKit
import SpielCore
import SwiftUI

/// What a notification would have said, for people who turned notifications off: a
/// small window at the top centre, where the dictation panel shows too (the right corner
/// belongs to macOS's own notifications and their permission prompt). It stays until it is closed, its
/// button is used, or the problem is solved. It never takes focus from the app in use.
@MainActor
final class NoticePanel {
    private var queue = NoticeQueue<Notifier.Action?>()
    private var panel: NSPanel?
    private var timer: Timer?

    func add(title: String, body: String, action: Notifier.Action?, solved: @escaping @MainActor () -> Bool) {
        queue.add(.init(title: title, body: body, payload: action,
                        solved: { MainActor.assumeIsolated { solved() } }))
        queue.dropSolved()
        show()
        if queue.current?.title == title {
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                .announcement: "\(title). \(body)", .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        }
    }

    private func show() {
        guard let n = queue.current else {
            timer?.invalidate(); timer = nil
            panel?.orderOut(nil)
            return
        }
        let view = NSHostingView(rootView: NoticeView(
            title: n.title, message: n.body, actionTitle: n.payload?.title,
            act: { [weak self] in self?.close(); n.payload?.run() },
            close: { [weak self] in self?.close() }))
        let p = panel ?? build()
        panel = p
        p.contentView = view
        let size = view.fittingSize
        // Placed again every time: the main screen can have changed since the last one.
        let screen = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        p.setFrame(NSRect(x: (screen.midX - size.width / 2).rounded(), y: screen.maxY - size.height - 40,
                          width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.queue.dropSolved() else { return }
                    self.show()
                }
            }
        }
    }

    private func close() {
        queue.dismissCurrent()
        show()
    }

    private func build() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = .statusBar
        p.hidesOnDeactivate = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return p
    }
}

private struct NoticeView: View {
    let title: String
    let message: String
    let actionTitle: String?
    let act: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button(actionTitle == nil ? "OK" : "Close", action: close)
                    if let actionTitle { Button(actionTitle, action: act).buttonStyle(.borderedProminent) }
                }
                .padding(.top, 6)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 360)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(nsColor: .separatorColor)))
    }
}
