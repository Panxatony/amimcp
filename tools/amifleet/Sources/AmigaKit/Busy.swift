// Busy.swift — a request the agent keeps until a long command has ended.
//
// Since 0.21 the agent goes on answering status requests while it waits for
// an EXEC or an ARexx script, and keeps everything else until that has ended.
// A request kept longer than its timeout looks like a dead machine. It is not
// one if a PING is still answered: then a request that only reads is asked
// again until it gets its answer.

import Foundation

public enum Busy {
    /// Posted on the main queue when the first request to a host starts
    /// waiting and when the last one has stopped. `object` is the host,
    /// `userInfo["waiting"]` a Bool.
    public static let changed = Notification.Name("AmigaClient.busyChanged")

    /// How long a request is asked again before it fails after all.
    public static var patience: TimeInterval = 300

    /// Requests that change nothing on the Amiga, so asking twice does no harm.
    static let patient: Set<UInt8> = [
        AmigaClient.cmdGet, AmigaClient.cmdList, AmigaClient.cmdShot, AmigaClient.cmdScreens,
        AmigaClient.cmdPointer, AmigaClient.cmdHash, AmigaClient.cmdUITree, AmigaClient.cmdMenus,
        AmigaClient.cmdRexxPorts, AmigaClient.cmdGetRange, AmigaClient.cmdDevices, AmigaClient.cmdClipGet,
    ]

    private static let lock = NSLock()
    private static var waiting: [String: Int] = [:]

    public static func isWaiting(_ host: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (waiting[host] ?? 0) > 0
    }

    static func enter(_ host: String) { step(host, 1) }
    static func leave(_ host: String) { step(host, -1) }

    private static func step(_ host: String, _ by: Int) {
        lock.lock()
        let before = waiting[host] ?? 0
        let after = max(0, before + by)
        waiting[host] = after == 0 ? nil : after
        lock.unlock()
        guard (before == 0) != (after == 0) else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: changed, object: host, userInfo: ["waiting": after > 0])
        }
    }
}

extension AmigaClient {
    /// The agent answers a PING, so it is alive and only keeping the request.
    func isBusy() -> Bool {
        (try? once(Self.cmdPing, timeout: 3)) != nil
    }

    /// Ask again until the answer comes, the agent stops answering at all, or
    /// patience runs out.
    func waitingOut(_ code: UInt8, _ payload: Data, timeout: TimeInterval) throws -> Data {
        Busy.enter(host)
        defer { Busy.leave(host) }
        let end = Date().addingTimeInterval(Busy.patience)
        while true {
            do { return try once(code, payload, timeout: max(timeout, 30)) }
            catch let e as AmigaWireError {
                guard case .unreachable = e else { throw e }
                guard isBusy() else { throw e }
                guard Date() < end else {
                    let minutes = Int(Busy.patience / 60)
                    throw AmigaWireError.unreachable(Language.t(
                        "the Amiga has been busy with a command or a script for \(minutes) minutes",
                        "Der Amiga ist seit \(minutes) Minuten mit einem Befehl oder Skript beschäftigt"))
                }
            }
        }
    }
}
