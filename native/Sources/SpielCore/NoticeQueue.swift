import Foundation

/// The messages Spiel's own notice window still has to show when macOS notifications
/// are off. The newest is on screen; closing it brings back the one before, so two
/// problems in a row don't hide each other. Pure.
public struct NoticeQueue<Payload> {
    public struct Notice {
        public let title: String
        public let body: String
        public let payload: Payload
        /// True once the reason for the message is gone.
        public let solved: () -> Bool
        public init(title: String, body: String, payload: Payload, solved: @escaping () -> Bool) {
            self.title = title; self.body = body; self.payload = payload; self.solved = solved
        }
    }

    private var notices: [Notice] = []
    public init() {}

    public var current: Notice? { notices.last }
    public var count: Int { notices.count }

    /// The same problem again replaces its earlier message.
    public mutating func add(_ n: Notice) {
        notices.removeAll { $0.title == n.title }
        notices.append(n)
    }

    public mutating func dismissCurrent() { _ = notices.popLast() }

    /// Drops what has been solved; true when something went.
    @discardableResult
    public mutating func dropSolved() -> Bool {
        let before = notices.count
        notices.removeAll { $0.solved() }
        return notices.count != before
    }
}

/// Where a message goes: a macOS notification or Spiel's own window. Never both.
public enum NoticeRoute: Sendable, Equatable {
    case notification, window

    /// `authorized` alone is not enough: with the alert style set to None macOS files
    /// the message in Notification Centre and shows nothing.
    public static func pick(authorized: Bool, alertsShown: Bool) -> NoticeRoute {
        authorized && alertsShown ? .notification : .window
    }
}
