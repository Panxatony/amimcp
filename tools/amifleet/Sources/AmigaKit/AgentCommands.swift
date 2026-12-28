// AgentCommands.swift — the agent commands beyond the basics: long-running
// shell commands (BREAK/ABANDON), REBOOT, LEASES and checked uploads (PUTRANGE).

import Foundation

/// "amiagent 0.17.1" → 0.17, for hiding what an older agent can't do.
public struct AgentVersion: Comparable, Sendable {
    public let major: Int, minor: Int
    public init(_ major: Int, _ minor: Int) { self.major = major; self.minor = minor }

    public init?(banner: String) {
        guard let word = banner.split(separator: " ").first(where: { $0.first?.isNumber == true }) else { return nil }
        let parts = word.split(separator: ".").map { Int($0.prefix { $0.isNumber }) }
        guard parts.count >= 2, let a = parts[0], let b = parts[1] else { return nil }
        self.init(a, b)
    }

    public static func < (a: Self, b: Self) -> Bool { (a.major, a.minor) < (b.major, b.minor) }

    /// GETRANGE stops at the end of the file (since 0.13.2, to be exact).
    public static let ranges = AgentVersion(0, 14)
    public static let devices = AgentVersion(0, 14)
    public static let reboot = AgentVersion(0, 15)
    public static let leases = AgentVersion(0, 17)
    public static let load = AgentVersion(0, 18)
    public static let last = AgentVersion(0, 19)
    /// Status requests, BREAK and ABANDON are answered beside a waiting EXEC.
    public static let beside = AgentVersion(0, 21)
}

/// Who has reserved the machine, and whether it is paused at the keyboard.
public struct LeaseStatus: Equatable, Sendable {
    public var paused = false
    public var holder = ""
    public var secondsLeft = 0
    public var note = ""
    public var queued = 0
    /// Who waits, best placed first.
    public var waiting: [String] = []
    /// The name this connection gave, if it gave one.
    public var you = ""

    /// This Mac holds the Amiga.
    public var mine: Bool { !you.isEmpty && holder.caseInsensitiveCompare(you) == .orderedSame }
    /// This Mac's place in the queue, 1 being next; nil if it does not wait.
    public var place: Int? {
        guard !you.isEmpty else { return nil }
        return waiting.firstIndex { $0.caseInsensitiveCompare(you) == .orderedSame }.map { $0 + 1 }
    }

    /// Everything but INFO is refused right now.
    public var blocksUs: Bool { paused || (!holder.isEmpty && !mine) }

    static func parse(_ text: String) -> LeaseStatus {
        var s = LeaseStatus()
        for line in text.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            let value = String(line[line.index(after: eq)...])
            switch line[..<eq] {
            case "paused": s.paused = value == "1"
            case "holder": s.holder = value
            case "holder_left": s.secondsLeft = Int(value) ?? 0
            case "holder_note": s.note = value
            case "queue": s.queued = Int(value) ?? 0
            case "you": s.you = value
            case let key where key.hasPrefix("q") && Int(key.dropFirst()) != nil:
                s.waiting.append(String(value.prefix { $0 != " " }))        // "name prio=.. waited=.. note=.."
            default: break
            }
        }
        return s
    }
}

/// The name this Mac gives an Amiga it has reserved or waits for. Sending it
/// costs a request on every connection, so it is given only meanwhile.
public enum Leases {
    private static let lock = NSLock()
    private static var names: [String: String] = [:]

    public static func name(_ host: String, _ port: UInt16) -> String? {
        lock.lock(); defer { lock.unlock() }
        return names["\(host):\(port)"]
    }

    static func set(_ name: String?, _ host: String, _ port: UInt16) {
        lock.lock(); defer { lock.unlock() }
        names["\(host):\(port)"] = name
    }

    /// What the agent takes as a name: up to 31 printable characters of
    /// Latin-1, no spaces (a space ends the name in its listing).
    public static func clean(_ name: String) -> String {
        let kept = name.unicodeScalars.filter { $0.value > 0x20 && $0.value < 0x100 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value) }
        return String(String(String.UnicodeScalarView(kept)).prefix(31))
    }
}

/// A command the agent has stopped waiting for but that is still running.
public struct RunningCommand: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let command: String
    public let started: Date
    /// The agent's capture file in T:, or nil if it could not be found.
    let output: String?
}

public enum ExecResult: Sendable {
    case finished(rc: Int32, output: String)
    /// Still going after the short wait; follow it with `output(of:)`.
    case running(RunningCommand)
    /// Refused, because this earlier command has not ended yet.
    case blocked(RunningCommand)
}

extension AmigaClient {
    static let cmdBreak: UInt8 = 0x09
    static let cmdAbandon: UInt8 = 0x17
    static let cmdReboot: UInt8 = 0x18
    static let cmdPutRange: UInt8 = 0x19
    static let cmdAs: UInt8 = 0x1A
    static let cmdClaim: UInt8 = 0x1B
    static let cmdRelease: UInt8 = 0x1C
    static let cmdLeases: UInt8 = 0x1D
    static let cmdLoad: UInt8 = 0x1E
    static let cmdLast: UInt8 = 0x1F

    private func send(_ code: UInt8, _ payload: Data = Data(),
                      timeout: TimeInterval = 10) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try request(code, payload, timeout: timeout)
        }.value
    }

    // ---- shell commands that may take long -------------------------------

    /// Run a command, waiting only `wait` seconds for it.
    ///
    /// Before 0.21 the agent accepts nothing — no BREAK, no status poll — while
    /// it waits for an EXEC, and from 0.21 it still keeps everything but status
    /// requests, BREAK and ABANDON until then. So the wait is kept short, and a
    /// command that outlives it is followed through its output file. A longer
    /// wait gets the return code, at the price of files and screen standing
    /// still meanwhile.
    public func execFollowing(_ command: String, wait: UInt16 = 5) async throws -> ExecResult {
        do {
            let (rc, out) = try await exec(command, deadline: wait)
            return .finished(rc: rc, output: out)
        } catch AmigaWireError.refused(let msg) {
            if msg.hasPrefix("still running after") {
                return .running(RunningCommand(command: command,
                                               started: Date().addingTimeInterval(-Double(wait)),
                                               output: await newestCapture()))
            }
            if msg.hasPrefix("a command is still running") {
                // … at a time: "Copy A B". Send BREAK …
                let parts = msg.components(separatedBy: "\"")
                let name = parts.count >= 3 ? parts[1..<(parts.count - 1)].joined(separator: "\"") : "?"
                return .blocked(RunningCommand(command: name, started: Date(),
                                               output: await newestCapture()))
            }
            throw AmigaWireError.refused(msg)
        }
    }

    /// What a followed command printed, or nil while it is still running. The
    /// agent keeps no return code for it.
    public func output(of job: RunningCommand) async throws -> String? {
        guard let path = job.output else { return nil }
        guard var text = try await capture(path) else { return nil }
        // stderr (OS 3.2+) is closed right after stdout and before the end.
        let errPath = String(path.dropLast(4)) + ".err"
        if let err = try await capture(errPath), !err.isEmpty {
            text += "\n--- stderr ---\n" + err
        }
        return text
    }

    /// A capture file's contents; nil while the command holds it open.
    private func capture(_ path: String) async throws -> String? {
        do {
            return AmigaText.decode(try await getFile(path, timeout: 60))
        } catch AmigaWireError.refused(let msg) {
            if msg.contains("DOS error 202") { return nil }         // object in use
            if msg.contains("DOS error 205") { return "" }          // already cleared away
            throw AmigaWireError.refused(msg)
        }
    }

    /// The agent names its captures T:amiagent-<task>-<n>.out, counting up.
    private func newestCapture() async -> String? {
        guard let files = try? await listDir("T:") else { return nil }
        let numbered = files.compactMap { f -> (Int, String)? in
            guard f.name.hasPrefix("amiagent-"), f.name.hasSuffix(".out"),
                  let n = f.name.dropLast(4).split(separator: "-").last.flatMap({ Int($0) })
            else { return nil }
            return (n, f.name)
        }
        return numbered.max { $0.0 < $1.0 }.map { "T:" + $0.1 }
    }

    /// Send Ctrl-C to the running command. Not every program obeys it.
    public func breakCommand() async throws { _ = try await send(Self.cmdBreak) }

    /// Leave the running command alone and make the shell usable again (0.15+).
    public func abandonCommand() async throws { _ = try await send(Self.cmdAbandon) }

    // ---- machine ---------------------------------------------------------

    /// Restart the Amiga; it goes down about two seconds after this returns.
    public func reboot() async throws { _ = try await send(Self.cmdReboot) }

    public func leases() async throws -> LeaseStatus {
        LeaseStatus.parse(AmigaText.decode(try await send(Self.cmdLeases)))
    }

    /// Reserve the Amiga under `name`, or queue for it; again, to keep either.
    /// From then on every request of this Mac to that Amiga carries the name.
    /// Priority 0 asks for the highest the Amiga allows that name.
    @discardableResult
    public func claim(as name: String, note: String = "", ttl: UInt16 = 600) async throws -> LeaseStatus {
        Leases.set(name, host, port)
        var payload = Data([0, 0, UInt8(ttl >> 8), UInt8(ttl & 0xFF)])
        payload.append(try AmigaText.encode(note))
        do {
            return LeaseStatus.parse(AmigaText.decode(try await send(Self.cmdClaim, payload)))
        } catch {
            if case AmigaWireError.refused = error { Leases.set(nil, host, port) }   // not taken: no name to carry
            throw error
        }
    }

    /// The same without waiting long, for when the app is about to quit.
    public func releaseNow() {
        guard Leases.name(host, port) != nil else { return }
        _ = try? request(Self.cmdRelease, timeout: 2)
        Leases.set(nil, host, port)
    }

    /// Give the Amiga back, or leave the queue, and stop giving a name.
    public func release() async throws {
        defer { Leases.set(nil, host, port) }
        guard Leases.name(host, port) != nil else { return }
        _ = try await send(Self.cmdRelease)
    }

    public func load() async throws -> AmigaLoad {
        AmigaLoad.parse(AmigaText.decode(try await send(Self.cmdLoad)))
    }

    /// The last alert, and what the agent wrote down before a crash.
    public func last() async throws -> AmigaLast {
        AmigaLast.parse(AmigaText.decode(try await send(Self.cmdLast)))
    }

    // ---- delete ----------------------------------------------------------

    /// What AmigaDOS reads as a pattern, a quote or an escape in a name.
    static let patternCharacters = Set("#?*()|~[]%'\"")

    /// The Shell line that deletes exactly `path`: one file, or one empty
    /// drawer. The agent has no command of its own for it, and `Delete` matches
    /// patterns, so a name that could be read as one is refused rather than
    /// escaped — getting an escape wrong would delete more than was asked.
    static func deleteCommand(for path: String) throws -> String {
        let name = path.split(separator: "/", omittingEmptySubsequences: false).last
            .map { $0.split(separator: ":", omittingEmptySubsequences: false).last ?? "" } ?? ""
        guard !name.isEmpty else {
            throw AmigaWireError.refused(Language.t("a volume cannot be deleted", "ein Laufwerk lässt sich nicht löschen"))
        }
        if let bad = path.first(where: { patternCharacters.contains($0) || $0.asciiValue.map { $0 < 32 } == true }) {
            throw AmigaWireError.refused(Language.t(
                "the name contains “\(bad)”, which AmigaDOS reads as a pattern; delete it in the Shell",
                "der Name enthält „\(bad)“, das AmigaDOS als Muster liest; bitte in der Shell löschen"))
        }
        _ = try AmigaText.encode(path)
        return "Delete \"\(path)\""
    }

    /// Delete one file or one empty drawer. Throws what the Amiga said if it
    /// would not.
    public func delete(_ path: String) async throws {
        let (rc, out) = try await exec(try Self.deleteCommand(for: path), deadline: 30)
        guard rc == 0 else {
            let said = out.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AmigaWireError.refused(said.isEmpty ? "Delete: rc \(rc)" : said)
        }
    }

    // ---- checked upload --------------------------------------------------

    /// 1 MiB, like the Python client: larger pieces stalled on slow NICs.
    public static let uploadChunk = 1 << 20
    /// The piece while a live view of the same Amiga is open.
    public static let watchedChunk = 1 << 18

    /// Write `data` at `offset`; checks position and checksum. Returns the file size.
    @discardableResult
    func putRange(_ path: String, offset: Int, _ data: Data) async throws -> Int {
        let name = try AmigaText.encode(path)
        var payload = Data()
        withUnsafeBytes(of: UInt32(offset).bigEndian) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(name.count).bigEndian) { payload.append(contentsOf: $0) }
        payload.append(name)
        payload.append(data)
        let reply = [UInt8](try await send(Self.cmdPutRange, payload, timeout: 120))
        guard reply.count >= 12 else { throw AmigaWireError.unreachable("short PUTRANGE reply") }
        func u32(_ i: Int) -> Int { reply[i..<(i + 4)].reduce(0) { $0 << 8 | Int($1) } }
        guard u32(0) == offset + data.count, u32(8) == Int(Self.adler32(data)) else {
            throw AmigaWireError.refused(Language.t("\(path) arrived damaged at byte \(offset)",
                                                    "\(path) kam ab Byte \(offset) beschädigt an"))
        }
        return u32(4)
    }

    /// Where the pieces of an upload to `path` are collected: a short name in
    /// the same drawer, so that it fits the old file systems and Rename need not
    /// copy. Nil for a target whose name AmigaDOS could read as a pattern: that
    /// one is written in place, as before.
    static func partName(for path: String, tag: UInt16 = .random(in: 0...UInt16.max)) -> String? {
        guard (try? deleteCommand(for: path)) != nil,
              let cut = path.lastIndex(where: { $0 == "/" || $0 == ":" }) else { return nil }
        return String(path[...cut]) + String(format: "amifleet-%04x.part", tag)
    }

    /// Upload in checked pieces. False if the agent is too old (before 0.16);
    /// nothing has been written then. The pieces go to a helper file that takes
    /// the target's name only when all of them have arrived, so an upload that
    /// breaks off leaves the file that was there untouched.
    func uploadRanges(_ path: String, _ data: Data,
                      progress: (@Sendable (Double) -> Void)?) async throws -> Bool {
        let part = Self.partName(for: path)
        do {
            try await putRange(part ?? path, offset: 0, Data())     // creates it empty
        } catch AmigaWireError.refused(let msg) where msg.contains("unknown command") {
            return false
        }
        guard let part else {
            do {
                try await sendRanges(path, data, progress: progress)
            } catch is CancellationError {
                // Written in place, and AmigaDOS would read this name as a
                // pattern, so it cannot be deleted from here: left empty
                // rather than as half a file.
                let me = self
                Task.detached { _ = try? await me.putRange(path, offset: 0, Data()) }
                throw CancellationError()
            }
            return true
        }
        do {
            try await sendRanges(part, data, progress: progress)
            try await putInPlace(part, as: path)
        } catch {
            // Not awaited: an Amiga that has gone would hold up the message.
            let me = self
            Task.detached { _ = try? await me.exec("Delete \"\(part)\" QUIET", deadline: 30) }
            throw error
        }
        return true
    }

    /// Rename fails if the name is taken, so the old file goes first. Both take
    /// a moment; all the minutes before, the old file was whole.
    private func putInPlace(_ part: String, as path: String) async throws {
        let (_, gone) = try await exec("Delete \"\(path)\" QUIET", deadline: 30)   // fails if there is none
        let (rc, out) = try await exec("Rename \"\(part)\" \"\(path)\"", deadline: 30)
        guard rc == 0 else {
            let said = (out + "\n" + gone).trimmingCharacters(in: .whitespacesAndNewlines)
            throw AmigaWireError.refused(Language.t("\(path) could not be replaced: \(said)",
                                                    "\(path) ließ sich nicht ersetzen: \(said)"))
        }
    }

    private func sendRanges(_ path: String, _ data: Data,
                            progress: (@Sendable (Double) -> Void)?) async throws {
        let lane = await Lane.of(self)
        var size = 0, offset = 0
        while offset < data.count {
            try Task.checkCancellation()        // given up: no further piece
            // Smaller pieces while a live view is open: it gets its turn after each.
            let step = await lane.watchers > 0 ? Self.watchedChunk : Self.uploadChunk
            let lo = data.startIndex + offset
            let piece = data.subdata(in: lo..<min(lo + step, data.endIndex))
            // Each piece names its own offset, so sending one again is harmless.
            for attempt in 1... {
                do {
                    size = try await putRange(path, offset: offset, piece)
                    break
                } catch AmigaWireError.unreachable(let why) {
                    if attempt == 3 { throw AmigaWireError.unreachable(why) }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                }
            }
            offset += piece.count
            // The last step is the renaming.
            progress?(Double(offset) / Double(data.count) * 0.99)
            if offset < data.count { await lane.breathe() }
        }
        guard size == data.count else {
            throw AmigaWireError.refused(Language.t("\(path) is \(size) bytes on the Amiga, expected \(data.count)",
                                                    "\(path) hat auf dem Amiga \(size) statt \(data.count) Bytes"))
        }
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        data.withUnsafeBytes { raw in
            var i = 0
            while i < raw.count {
                let end = min(i + 5552, raw.count)              // no overflow before this
                while i < end { a &+= UInt32(raw[i]); b &+= a; i += 1 }
                a %= 65521; b %= 65521
            }
        }
        return b << 16 | a
    }
}

// ---- Amiga-specific pixel formats -----------------------------------------

/// Palette indices → RGBA, including the two modes where they aren't plain
/// indices: HAM and Extra Half-Brite (flagged by agents from 0.17 on).
enum AmigaPixels {
    static let ham: UInt8 = 0x01, ehb: UInt8 = 0x02

    static func rgba(_ px: UnsafeBufferPointer<UInt8>, palette: [[UInt8]],
                     width: Int, flags: UInt8) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: px.count * 4)
        let black: [UInt8] = [0, 0, 0]
        if flags & ham != 0 {
            // The top two bits choose: palette colour, or the left neighbour
            // with one component replaced. Every line starts from colour 0.
            let deep = palette.count > 64                       // HAM8, else HAM6
            let bits = deep ? 6 : 4, mask = deep ? 63 : 15
            var c = black
            for i in 0..<px.count {
                if i % width == 0 { c = palette.first ?? black }
                let v = Int(px[i]) & mask
                let component = [-1, 2, 0, 1][(Int(px[i]) >> bits) & 3]
                if component < 0 { c = v < palette.count ? palette[v] : black }
                else { c[component] = deep ? UInt8(v << 2) | (c[component] & 3) : UInt8(v * 17) }
                out[i * 4] = c[0]; out[i * 4 + 1] = c[1]; out[i * 4 + 2] = c[2]
            }
            return out
        }
        var colours = palette
        if flags & ehb != 0 {
            colours = (0..<32).map { $0 < palette.count ? palette[$0] : black }
            colours += colours.map { $0.map { $0 >> 1 } }
        }
        let n = max(colours.count, 1)
        if colours.isEmpty { colours = [black] }
        // Agents before 0.13.2 left noise in the unused high bits.
        let mask = n & (n - 1) == 0 ? n - 1 : 255
        for i in 0..<px.count {
            let c = colours[min(Int(px[i]) & mask, n - 1)]
            out[i * 4] = c[0]; out[i * 4 + 1] = c[1]; out[i * 4 + 2] = c[2]
        }
        return out
    }
}
