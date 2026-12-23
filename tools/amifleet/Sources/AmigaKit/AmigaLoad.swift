// AmigaLoad.swift — how busy the CPU is and how long the Amiga has been up
// (agent 0.18). The agent measures only while somebody asks.

import Foundation

public struct AmigaLoad: Equatable, Sendable {
    public var uptime: Int?            // seconds
    /// CPU load in percent since the last question; nil on the first.
    public var percent: Int?

    static func parse(_ text: String) -> AmigaLoad {
        var out = AmigaLoad()
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, let n = Int(pair[1]), n >= 0 else { continue }
            if pair[0] == "uptime" { out.uptime = n } else if pair[0] == "load", n <= 100 { out.percent = n }
        }
        return out
    }

    /// "3 d 4 h", "4 h 12 min", "12 min".
    public static func duration(_ seconds: Int) -> String {
        let (d, h, m) = (seconds / 86400, seconds / 3600 % 24, seconds / 60 % 60)
        if d > 0 { return Language.t("\(d) d \(h) h", "\(d) \(d == 1 ? "Tag" : "Tage") \(h) h") }
        return h > 0 ? "\(h) h \(m) min" : "\(m) min"
    }
}

/// The last few minutes of CPU load.
public struct LoadHistory: Equatable, Sendable {
    public struct Point: Equatable, Sendable { public let at: Date, percent: Int }
    public static let span: TimeInterval = 300
    public private(set) var points: [Point] = []
    private var uptime = 0

    public init() {}

    public mutating func add(_ load: AmigaLoad, at now: Date = Date()) {
        if let up = load.uptime {
            if up < uptime { points = [] }          // restarted
            uptime = up
        }
        // Within a second the agent only repeats itself.
        if let p = load.percent, now.timeIntervalSince(points.last?.at ?? .distantPast) >= 1 {
            points.append(Point(at: now, percent: p))
        }
        points.removeAll { now.timeIntervalSince($0.at) > Self.span }
    }
}
