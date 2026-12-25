// Lane.swift — taking turns on one Amiga.
//
// The agent serves one connection at a time. An upload sends its pieces back to
// back, so a key pressed in the live view waited behind them until its request
// timed out, and was lost. With a lane the short requests of a live view wait
// here instead, where nothing times out, and the upload lets them through
// between two of its pieces.

import Foundation
import Combine

@MainActor
public final class Lane: ObservableObject {
    private static var lanes: [String: Lane] = [:]

    /// The one lane of the Amiga this client talks to.
    public static func of(_ client: AmigaClient) -> Lane {
        let key = "\(client.host.lowercased()):\(client.port)"
        if let lane = lanes[key] { return lane }
        let lane = Lane()
        lanes[key] = lane
        return lane
    }

    /// Uploads under way.
    @Published public private(set) var uploads = 0
    /// Live views open: an upload sends smaller pieces while somebody watches.
    public private(set) var watchers = 0

    private var queued = 0, admitted = 0, running = 0
    /// How long an upload waits for those it let through.
    var patience: TimeInterval = 15

    public init() {}

    public var uploading: Bool { uploads > 0 }

    public func watch() { watchers += 1 }
    public func unwatch() { watchers = max(0, watchers - 1) }

    public func began() { uploads += 1 }
    public func ended() {
        uploads = max(0, uploads - 1)
        if uploads == 0 { admitted = 0 }
    }

    /// A short request: at once, or between two pieces of an upload.
    public func turn<T: Sendable>(_ work: @Sendable () async throws -> T) async rethrows -> T {
        queued += 1
        while uploads > 0, admitted == 0, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        queued -= 1
        if admitted > 0 { admitted -= 1 }
        running += 1
        defer { running -= 1 }
        return try await work()
    }

    /// Between two pieces: let through whoever waits right now, and wait until
    /// they are done. Who comes later waits for the next piece.
    public func breathe() async {
        guard queued > 0 else { return }
        admitted = queued
        let end = Date().addingTimeInterval(patience)
        while (admitted > 0 && queued > 0) || running > 0, Date() < end, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        admitted = 0
    }
}
