// SystemTools.swift — tasks and their priorities, through the agent's own ARexx
// port, and the disks behind the mounted drives (DEVICES).

import Foundation

// ---- tasks ----------------------------------------------------------------

public struct AmigaTask: Identifiable, Equatable, Sendable {
    public let id: Int
    public let name: String             // the agent cuts it at 40 characters
    public let priority: Int
}

public struct AmigaTaskList: Equatable, Sendable {
    public var tasks: [AmigaTask] = []
    /// False if the agent's reply was too small even when asked piecemeal.
    public var complete = true

    public init(tasks: [AmigaTask] = [], complete: Bool = true) { self.tasks = tasks; self.complete = complete }

    /// The agent's reply buffer holds 1024 bytes and it leaves out, silently,
    /// what doesn't fit. Below this length nothing can have been left out.
    static let safeLength = 970

    /// One reply per line: all tasks first, then those with an "a", a "b", …
    /// if the first was too long. The same task turns up in several of them.
    static func parse(_ text: String) -> AmigaTaskList {
        let replies = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var best: [String: [Int]] = [:]
        for reply in replies {
            var found: [String: [Int]] = [:]
            for (name, pri) in entries(reply) { found[name, default: []].append(pri) }
            // Several tasks may share a name, so keep the reply showing the most.
            for (name, pris) in found where pris.count > best[name]?.count ?? 0 { best[name] = pris }
        }
        let flat = best.flatMap { name, pris in pris.map { (name, $0) } }
            .sorted { ($1.1, $0.0.lowercased()) < ($0.1, $1.0.lowercased()) }
        let parts = replies.count > 1 ? replies.dropFirst() : replies[...]
        return AmigaTaskList(tasks: flat.enumerated().map { AmigaTask(id: $0, name: $1.0, priority: $1.1) },
                             complete: parts.allSatisfy { $0.count < safeLength })
    }

    /// "input.device (20), ramlib (1)"; a name may itself hold commas or brackets.
    private static func entries(_ reply: String) -> [(String, Int)] {
        let ns = reply as NSString
        let pattern = try! NSRegularExpression(pattern: #"(.+?) \((-?\d+)\)(?:, |$)"#)
        return pattern.matches(in: reply, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            Int(ns.substring(with: m.range(at: 2))).map { (ns.substring(with: m.range(at: 1)), $0) }
        }
    }

    static let program = """
    options results
    if ~show('P','AMIAGENT') then return '!port'
    address 'AMIAGENT'
    drop result
    'TASKLIST'
    if rc ~= 0 then return '!rc' rc
    all = ''
    if symbol('RESULT') = 'VAR' then all = result
    if length(all) < \(safeLength) then return all
    keys = 'abcdefghijklmnopqrstuvwxyz0123456789'
    do i = 1 to length(keys)
      drop result
      'TASKLIST' substr(keys, i, 1)
      if symbol('RESULT') = 'VAR' then all = all || '0a'x || result
    end
    return all
    """
}

extension AmigaClient {
    static let cmdDevices: UInt8 = 0x15

    public func tasks() async throws -> AmigaTaskList {
        AmigaTaskList.parse(try await viaAgentPort(AmigaTaskList.program))
    }

    /// Set a task's priority by name. Returns the agent's "name pri old -> new".
    /// With several tasks of that name it takes the first it finds.
    public func setPriority(of task: String, to priority: Int) async throws -> String {
        // ARexx doubles an apostrophe inside a string.
        let name = task.replacingOccurrences(of: "'", with: "''")
        return try await viaAgentPort("""
        options results
        if ~show('P','AMIAGENT') then return '!port'
        address 'AMIAGENT'
        'TASKPRI "\(name)" \(priority)'
        if rc = 5 then return '!gone'
        if rc ~= 0 then return '!rc' rc
        return result
        """)
    }

    private func viaAgentPort(_ program: String) async throws -> String {
        let (rc, text) = try await arexx(program)
        if rc != 0 { throw AmigaWireError.refused(Language.t("ARexx error \(rc)", "ARexx-Fehler \(rc)")) }
        switch text {
        case "!port": throw AmigaWireError.refused(Language.t(
            "The agent's ARexx port AMIAGENT is missing. It needs amiagent 0.12, and RexxMast running before the agent starts. An agent that was started while another one was running has no port either: before 0.21.1 it has to be started again, from 0.21.1 it gets the port within half a minute after the other one has ended.",
            "Der ARexx-Port AMIAGENT des Agenten fehlt. Nötig ist amiagent 0.12, und RexxMast muss vor dem Agenten laufen. Auch ein Agent, der gestartet wurde, während ein anderer lief, hat keinen Port: Vor 0.21.1 muss er neu gestartet werden, ab 0.21.1 bekommt er den Port binnen einer halben Minute, nachdem der andere beendet ist."))
        case "!gone": throw AmigaWireError.refused(Language.t("That task has ended.", "Diesen Task gibt es nicht mehr."))
        case _ where text.hasPrefix("!rc"): throw AmigaWireError.refused(Language.t("The agent refused the command.", "Der Agent hat den Befehl abgelehnt."))
        default: return text
        }
    }

    public func disks() async throws -> [AmigaDisk] {
        let body = try await Task.detached(priority: .userInitiated) {
            try request(Self.cmdDevices, Data(), timeout: 30)       // it asks every drive
        }.value
        return AmigaDisk.parse(AmigaText.decode(body))
    }
}

// ---- disks ----------------------------------------------------------------

/// One unit of an exec device, with the drives mounted from it.
public struct AmigaDisk: Identifiable, Equatable, Sendable {
    public struct Partition: Identifiable, Equatable, Sendable {
        public var id: String { name }
        public let name: String
        public let bytes: Int64
        public let fileSystem: String
        public let bootPriority: Int
    }
    public var id: String { "\(device) \(unit)" }
    public let device: String
    public let unit: Int
    /// 0 if the drive can't say: no disk inserted, for one.
    public var bytes: Int64 = 0
    public var partitions: [Partition] = []

    static func parse(_ text: String) -> [AmigaDisk] {
        var out: [AmigaDisk] = []
        func index(_ device: String, _ unit: Int) -> Int {
            if let i = out.firstIndex(where: { $0.device == device && $0.unit == unit }) { return i }
            out.append(AmigaDisk(device: device, unit: unit))
            return out.count - 1
        }
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            func n(_ i: Int) -> Int64 { Int64(f[i]) ?? 0 }
            if f[0] == "P", f.count == 15 {
                // block bytes × surfaces × blocks per track × cylinders
                let cylinders = max(0, n(9) - n(8) + 1)
                let (bytes, overflow) = (n(5) * n(6)).multipliedReportingOverflow(by: n(7) * cylinders)
                out[index(f[2], Int(n(3)))].partitions.append(Partition(
                    name: f[1], bytes: overflow ? 0 : bytes,
                    fileSystem: fileSystem(UInt32(f[10], radix: 16) ?? 0), bootPriority: Int(n(11))))
            } else if f[0] == "U", f.count == 6 {
                out[index(f[1], Int(n(2)))].bytes = n(4).multipliedReportingOverflow(by: n(5)).partialValue
            }
        }
        return out
    }

    /// 0x444F5303 → "FFS International"; others as three letters and a number.
    static func fileSystem(_ type: UInt32) -> String {
        guard type != 0 else { return "" }
        let tag = AmigaText.decode((0..<3).map { UInt8(truncatingIfNeeded: type >> (24 - 8 * $0)) })
        let version = Int(type & 0xFF)
        let dos = ["OFS", "FFS", "OFS International", "FFS International",
                   "OFS DirCache", "FFS DirCache", "OFS Long Names", "FFS Long Names"]
        if tag == "DOS", version < dos.count { return dos[version] }
        guard tag.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else { return "0x" + String(type, radix: 16) }
        return version < 32 ? "\(tag)\\\(version)" : tag + String(UnicodeScalar(UInt8(version)))
    }

    public static func size(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "–" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return "\(Int(kb)) KB" }
        if kb < 1024 * 1024 { return "\(Int((kb / 1024).rounded())) MB" }
        return String(format: "%.1f GB", kb / 1024 / 1024)
    }
}
