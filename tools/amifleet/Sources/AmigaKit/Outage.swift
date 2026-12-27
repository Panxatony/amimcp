// Outage.swift — when to say that an Amiga has stopped answering, and when
// that it is back.
//
// The board asks every few seconds, and one unanswered question is no outage:
// a busy network or a reset of the Amiga's own stack is over in seconds. So
// "down" is said only after the silence has lasted, and "back" only if "down"
// was said. A machine that was never seen on in this run is not called down.

import Foundation

public struct OutageWatch: Sendable {
    public enum Event: Equatable, Sendable {
        /// No answer since then.
        case down(since: Date)
        /// Answers again, after so many seconds of silence.
        case back(after: TimeInterval)
    }

    /// How long the silence must last before it is called an outage.
    public static let patience: TimeInterval = 30

    private var seen = false
    private var silentSince: Date?
    private var told = false

    public init() {}

    /// One look at the machine. Answers with what is worth telling, if anything.
    public mutating func note(online: Bool, at now: Date = Date(), patience: TimeInterval = OutageWatch.patience) -> Event? {
        if online {
            defer { seen = true; silentSince = nil; told = false }
            if told, let since = silentSince { return .back(after: max(0, now.timeIntervalSince(since))) }
            return nil
        }
        guard seen else { return nil }
        guard let since = silentSince, since <= now else { silentSince = now; return nil }
        guard !told, now.timeIntervalSince(since) >= patience else { return nil }
        told = true
        return .down(since: since)
    }

    /// "40 seconds", "3 minutes", "2 hours": how long it was away, in words.
    public static func words(_ seconds: TimeInterval, _ t: Language = .current) -> String {
        let s = Int(seconds.rounded())
        if s < 90 { return t(s == 1 ? "1 second" : "\(s) seconds", s == 1 ? "1 Sekunde" : "\(s) Sekunden") }
        let m = Int((seconds / 60).rounded())
        if m < 90 { return t("\(m) minutes", "\(m) Minuten") }
        let h = Int((seconds / 3600).rounded())
        return t(h == 1 ? "1 hour" : "\(h) hours", h == 1 ? "1 Stunde" : "\(h) Stunden")
    }
}
