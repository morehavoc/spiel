import Foundation

/// When the Mac's Listen panel shows "Labelling speakers…": only while the transcript
/// ON the panel is being labelled. Labelling runs in the background and can outlast the
/// panel's session, so each run is known by its session's start time and a run that
/// ends late never touches a newer session's hint. Pure.
public struct LabellingHint: Sendable, Equatable {
    /// The same words as the iPhone app.
    public static let text = "Labelling speakers…"

    private var shown: Date?
    private var running: Set<Date> = []

    public init() {}

    public var isVisible: Bool { shown.map(running.contains) ?? false }

    /// A new session (or none) is on the panel.
    public mutating func show(session: Date?) { shown = session }
    public mutating func began(_ session: Date) { running.insert(session) }
    /// Labelled, failed or skipped: all end the same way.
    public mutating func ended(_ session: Date) { running.remove(session) }
}
