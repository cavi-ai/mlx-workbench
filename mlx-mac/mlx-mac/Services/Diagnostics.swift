import Foundation
import os

/// Failures the app met while writing, newest `limit` kept in memory and sent to the unified log.
/// Messages never carry a key, a token, a prompt or model output.
final class DiagnosticsLog: Sendable {
    enum Area: String, Sendable { case wiring, quarantine, serving, keys, settings }

    struct Entry: Equatable, Sendable {
        let date: Date
        let area: Area
        let message: String
    }

    static let shared = DiagnosticsLog()
    static let didRecord = Notification.Name("WorkbenchDiagnosticsDidRecord")

    private let limit: Int
    private let home: String
    private let now: @Sendable () -> Date
    /// Oldest first.
    private let stored = OSAllocatedUnfairLock(initialState: [Entry]())

    init(limit: Int = 200, home: String = NSHomeDirectory(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.limit = limit
        self.home = home
        self.now = now
    }

    func record(_ area: Area, _ message: String) {
        let text = Self.singleLine(Self.abbreviatingHome(home, in: message))
        stored.withLock { entries in
            entries.append(Entry(date: now(), area: area, message: text))
            if entries.count > limit { entries.removeFirst(entries.count - limit) }
        }
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.mlx.workbench", category: area.rawValue)
            .error("\(text, privacy: .public)")
        NotificationCenter.default.post(name: Self.didRecord, object: self)
    }

    func record(_ area: Area, _ what: String, error: Error) {
        record(area, "\(what): \(AppHost.render(error))")
    }

    /// Newest first.
    var entries: [Entry] { stored.withLock { $0.reversed() } }

    var count: Int { stored.withLock { $0.count } }

    func copyText() -> String {
        entries.map { "\($0.date.formatted(.iso8601))  \($0.area.rawValue)  \($0.message)" }.joined(separator: "\n")
    }

    /// Replaces the home folder only where it is a whole path prefix, so a sibling folder keeps its name.
    private static func abbreviatingHome(_ home: String, in message: String) -> String {
        guard home.count > 1 else { return message }
        let pattern = "(?<![\\w.-])" + NSRegularExpression.escapedPattern(for: home) + "(?![\\w-]|\\.\\w)"
        return message.replacingOccurrences(of: pattern, with: "~", options: .regularExpression)
    }

    private static func singleLine(_ message: String) -> String {
        message.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
