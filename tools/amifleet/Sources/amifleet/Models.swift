// Models.swift — the fleet: which Amigas exist, and what each one said last.

import Foundation
import SwiftUI
import Darwin
import AmigaKit

struct MachineStatus {
    var online = false
    var latencyMs: Int?
    var info: [String: String] = [:]
    var lastError: String?
    var lastSeen: Date?
    /// Reserved by another client, or paused; nil if the agent can't say.
    var lease: LeaseStatus?
    /// Whether the last good answer came over TLS; nil before the first one.
    var encrypted: Bool?
    /// What is installed; nil until known.
    var memory: AmigaMemory?
    /// Nil if the agent can't say.
    var load: AmigaLoad?
    var loads = LoadHistory()
    /// The last alert and the states before a crash; nil if the agent can't say.
    var last: AmigaLast?
    /// There is a crash or an alert nobody has looked at yet.
    var crashUnseen = false
    /// Seconds since the Amiga started; INFO has it too, without measuring.
    var uptime: Int? { load?.uptime ?? info["uptime"].flatMap(Int.init) }

    var agent: String { info["agent"] ?? "—" }
    func supports(_ needed: AgentVersion) -> Bool {
        AgentVersion(banner: agent).map { $0 >= needed } ?? false
    }
    var cpu: String { info["cpu"] ?? "—" }
    var kickstart: String { info["kickstart"] ?? "—" }

    func ramLine() -> String {
        func mb(_ key: String) -> String {
            guard let s = info[key], let v = Int(s) else { return "—" }
            return Self.ramSize(v)
        }
        return "chip \(mb("chipram_free"))  fast \(mb("fastram_free"))"
    }

    /// In KB below 10 MB: with Chip RAM every bit counts.
    static func ramSize(_ v: Int) -> String {
        v >= 10 * 1024 * 1024 ? "\(v / (1024 * 1024)) MB" : "\(v / 1024) KB"
    }

    /// Free bytes and the part in use, if both figures are known and fit.
    func ram(_ all: Int?, _ key: String) -> (free: Int, used: Double)? {
        guard let all, all > 0, let free = info[key].flatMap(Int.init), free <= all else { return nil }
        return (free, 1 - Double(free) / Double(all))
    }
    var volumes: [String] { (info["volumes"] ?? "").components(separatedBy: ",") }
}

/// A question the board puts before it acts on a machine.
struct MachineAsk: Equatable {
    enum Kind { case edit, restart, forget, remove }
    let kind: Kind
    let machine: UUID
}

@MainActor
final class Fleet: ObservableObject {
    @Published var machines: [Machine] = []
    @Published var status: [UUID: MachineStatus] = [:]
    @Published var scanning = false
    /// The tile the Amiga menu and the keyboard act on.
    @Published var selected: UUID?
    /// What the menu bar asks the board to do with a machine.
    @Published var asked: MachineAsk?
    /// The view that takes the board's keys.
    weak var keys: NSView?

    /// The selected machine; with only one there is no need to select it.
    var chosen: Machine? {
        machines.first { $0.id == selected } ?? (machines.count == 1 ? machines.first : nil)
    }

    /// Select the tile before or after the selected one.
    func step(_ by: Int) {
        guard !machines.isEmpty else { return }
        let at = machines.firstIndex { $0.id == selected }
        let next = at.map { min(max($0 + by, 0), machines.count - 1) } ?? (by > 0 ? 0 : machines.count - 1)
        selected = machines[next].id
    }
    /// Why tokens could not be read from or saved to the keychain, if so.
    @Published var storageProblem: String?

    /// Whether to ask for the CPU load. The agent measures only while
    /// somebody asks, so switched off, nothing of it runs on the Amiga.
    nonisolated static let loadKey = "amifleet.load"
    nonisolated static var asksLoad: Bool {
        UserDefaults.standard.object(forKey: loadKey) == nil || UserDefaults.standard.bool(forKey: loadKey)
    }

    // ---- reserving an Amiga ----------------------------------------------

    /// The name this Mac gives the Amigas it reserves. The Amiga decides by
    /// it which priority is allowed (ENV:amiagent.prio).
    nonisolated static let leaseNameKey = "amifleet.leaseName"
    nonisolated static var leaseName: String {
        let kept = Leases.clean(UserDefaults.standard.string(forKey: leaseNameKey) ?? "")
        if !kept.isEmpty { return kept }
        let made = "amifleet-" + String(UUID().uuidString.prefix(4)).lowercased()
        UserDefaults.standard.set(made, forKey: leaseNameKey)
        return made
    }

    /// The machines this Mac holds or waits for.
    @Published private(set) var reserving: Set<UUID> = []
    /// Why reserving one did not work, to show on its tile.
    @Published var leaseTrouble: [UUID: String] = [:]
    private var claimed: [UUID: Date] = [:]

    func reserve(_ m: Machine) {
        reserving.insert(m.id)
        leaseTrouble[m.id] = nil
        Reserved.shared.add(m.id, m.client)
        claim(m)
    }

    func unreserve(_ m: Machine) {
        reserving.remove(m.id)
        claimed[m.id] = nil
        Reserved.shared.remove(m.id)
        Task {
            try? await m.client.release()
            if let now = try? await m.client.leases() { status[m.id]?.lease = now }
        }
    }

    private func claim(_ m: Machine) {
        claimed[m.id] = Date()
        Task {
            do {
                let now = try await m.client.claim(as: Self.leaseName, note: "amifleet")
                guard reserving.contains(m.id) else { return }
                status[m.id]?.lease = now
                leaseTrouble[m.id] = nil
            } catch AmigaWireError.refused(let why) {
                // The agent said no: there is nothing to keep asking for.
                reserving.remove(m.id); Reserved.shared.remove(m.id)
                leaseTrouble[m.id] = why
            } catch {}                                      // offline for a moment: the next round asks again
        }
    }

    /// Keep what is reserved: a lease runs out, and a place in the queue is
    /// lost after three minutes of silence.
    private func keepLease(_ id: UUID, _ st: MachineStatus) {
        guard reserving.contains(id), st.online, let m = machine(id) else { return }
        let since = Date().timeIntervalSince(claimed[id] ?? .distantPast)
        let mine = st.lease?.mine == true
        if mine ? (st.lease?.secondsLeft ?? 0) < 240 && since > 30 : since > 60 { claim(m) }
    }

    private var pollTask: Task<Void, Never>?
    private var scheduleTask: Task<Void, Never>?
    private var memory: [UUID: AmigaMemory] = [:]
    private var loads: [UUID: LoadHistory] = [:]
    private var outages: [UUID: OutageWatch] = [:]
    private var memoryTries: [UUID: Int] = [:]
    private var memoryAsking: Set<UUID> = []
    private let store = MachineStore()

    init() {
        load()
        startPolling()
    }

    // ---- persistence -----------------------------------------------------

    private func load() {
        // A fresh install starts EMPTY — the user connects via Scan LAN or Add…
        // (no personal fleet baked into the shipped app).
        machines = store.load()
        storageProblem = store.problem
    }

    func save() {
        store.save(machines)
        storageProblem = store.problem
    }

    func add(_ m: Machine) { machines.append(m); save(); refreshNow() }
    func remove(_ m: Machine) {
        machines.removeAll { $0.id == m.id }
        status[m.id] = nil
        loads[m.id] = nil
        outages[m.id] = nil
        lasts[m.id] = nil; lastTries[m.id] = nil
        UserDefaults.standard.removeObject(forKey: Self.seenKey(m.id))
        save()
        store.forgetToken(of: m.id)
        VNCLauncher.forget(m.id)
        LogBookmarks.shared.forget(m.id)
        PackagesView.forget(m.id)
        storageProblem = storageProblem ?? store.problem
    }
    func machine(_ id: UUID?) -> Machine? { machines.first { $0.id == id } }

    func update(_ m: Machine) {
        guard let i = machines.firstIndex(where: { $0.id == m.id }) else { return }
        machines[i] = m; save(); refreshNow()
    }

    // ---- polling ---------------------------------------------------------

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.pollAll()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        scheduleTask?.cancel()
        scheduleTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)      // let the board find out who is on
            while !Task.isCancelled {
                await self?.runSchedules()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    func refreshNow() { Task { await pollAll() } }

    /// Once a minute: back up what is due, one Amiga after the other.
    private func runSchedules() async {
        for m in machines where status[m.id]?.online == true {
            let schedule = BackupModel.schedule(of: m)
            guard schedule != .off, schedule.isDue(last: BackupModel.lastRun(of: m)) else { continue }
            await BackupModel.runScheduled(m)
        }
    }

    private func pollAll() async {
        await withTaskGroup(of: (UUID, MachineStatus).self) { group in
            for m in machines {
                group.addTask {
                    var st = MachineStatus()
                    let t0 = Date()
                    do {
                        st.info = try await m.client.info()
                        st.online = true
                        st.latencyMs = Int(Date().timeIntervalSince(t0) * 1000)
                        st.lastSeen = Date()
                        if st.supports(.leases) { st.lease = try? await m.client.leases() }
                        if st.supports(.load), Self.asksLoad { st.load = try? await m.client.load() }
                        st.encrypted = AmigaClient.tlsStatus(host: m.host, port: m.port)
                    } catch {
                        st.online = false
                        st.lastError = error.localizedDescription
                    }
                    return (m.id, st)
                }
            }
            for await (id, st) in group {
                var merged = st
                if !st.online, let old = status[id] {
                    merged.info = old.info          // keep the last good report
                    merged.lastSeen = old.lastSeen
                }
                merged.memory = memory[id]
                // Up for a shorter time than before: it has started again.
                if st.online, let was = status[id]?.uptime, let up = merged.uptime, up + 30 < was {
                    lasts[id] = nil; lastTries[id] = nil
                }
                merged.last = lasts[id]
                merged.crashUnseen = unseen(id, lasts[id])
                if !Self.asksLoad { merged.load = nil; loads[id] = nil }
                if let load = merged.load { loads[id, default: LoadHistory()].add(load) } else if !st.online { loads[id] = nil }
                merged.loads = loads[id] ?? LoadHistory()
                status[id] = merged
                if let event = outages[id, default: OutageWatch()].note(online: st.online), let m = machine(id) {
                    Notifier.shared.tell(event, about: m)
                }
                learnMemory(id, merged)
                learnLast(id, merged)
                keepLease(id, merged)
            }
        }
        findMoved()
    }

    // ---- after a crash ---------------------------------------------------

    private var lasts: [UUID: AmigaLast] = [:]
    private var lastTries: [UUID: Int] = [:]

    nonisolated static func seenKey(_ id: UUID) -> String { "amifleet.crashSeen.\(id.uuidString)" }

    private func unseen(_ id: UUID, _ last: AmigaLast?) -> Bool {
        guard let mark = last?.mark else { return false }
        return UserDefaults.standard.string(forKey: Self.seenKey(id)) != mark
    }

    /// The user has looked at it: no more hint until something new happens.
    func markCrashSeen(_ id: UUID) {
        guard let mark = lasts[id]?.mark else { return }
        UserDefaults.standard.set(mark, forKey: Self.seenKey(id))
        status[id]?.crashUnseen = false
    }

    /// Ask again, say after the window was opened.
    func refreshLast(_ id: UUID) {
        lasts[id] = nil; lastTries[id] = nil
        if let st = status[id] { learnLast(id, st) }
    }

    /// What LAST says changes only when the Amiga or the agent starts again:
    /// ask once per start.
    private func learnLast(_ id: UUID, _ st: MachineStatus) {
        guard st.online, st.supports(.last), lasts[id] == nil, lastTries[id, default: 0] < 3,
              let m = machine(id) else { return }
        lastTries[id, default: 0] += 1
        Task {
            guard let found = try? await m.client.last() else { return }
            lasts[id] = found
            status[id]?.last = found
            status[id]?.crashUnseen = unseen(id, found)
        }
    }

    /// Installed memory doesn't change while the Amiga runs: ask once per
    /// connection, and give up if the answer makes no sense.
    private func learnMemory(_ id: UUID, _ st: MachineStatus) {
        guard st.online else { memory[id] = nil; memoryTries[id] = nil; return }
        guard memory[id] == nil, memoryTries[id, default: 0] < 3, st.lease?.blocksUs != true,
              let m = machine(id) else { return }
        guard !memoryAsking.contains(id) else { return }       // one question at a time
        memoryAsking.insert(id)
        memoryTries[id, default: 0] += 1
        Task {
            defer { memoryAsking.remove(id) }
            do {
                guard let found = try await m.client.memory() else { return }
                memory[id] = found
                status[id]?.memory = found
            } catch AmigaWireError.refused(let why) where why.hasPrefix("a command is still running") {
                memoryTries[id, default: 1] -= 1            // the shell is busy: later
            } catch AmigaWireError.unreachable {
                memoryTries[id, default: 1] -= 1            // kept behind a long command (0.21): later
            } catch {}
        }
    }

    // ---- discovery -------------------------------------------------------

    /// An Amiga that has stopped answering may have a new address (DHCP). Ask
    /// the network who is there; if exactly one agent proves the token of an
    /// entry, on its port, the entry follows it. Agents before 0.22 do not
    /// answer, and an entry without a token has nothing to be known by.
    private var askedAround = Date.distantPast
    private var askingAround = false
    static let askAroundEvery: TimeInterval = 30

    private func findMoved() {
        let lost = machines.filter { status[$0.id]?.online == false && !$0.token.isEmpty }
        guard !lost.isEmpty, !askingAround, Date().timeIntervalSince(askedAround) >= Self.askAroundEvery else { return }
        askedAround = Date()
        askingAround = true
        Task {
            let answers = await Task.detached { Discovery.ask() }.value
            askingAround = false
            var changed = false
            for m in lost {
                guard let i = machines.firstIndex(where: { $0.id == m.id }), status[m.id]?.online == false,
                      machines[i].host == m.host, machines[i].port == m.port,
                      let now = Discovery.successor(token: m.token, port: m.port, in: answers),
                      now.host != m.host,
                      !machines.contains(where: { $0.host == now.host && $0.port == now.port }) else { continue }
                machines[i].host = now.host
                changed = true
            }
            if changed { save(); refreshNow() }
        }
    }

    /// Look for agents on this Mac's networks, tagging each with `token`.
    /// First by asking (agent 0.22): one packet, any port, and the agent says
    /// its name. Then, for older agents, by trying port 7846 on every address
    /// of the /24(s). That finds both open agents and token-protected ones (a
    /// protected agent answers a token-less PING with AUTH_REQUIRED, which is
    /// still a positive ID — we just apply the user's token to the entry).
    func scan(token: String) {
        guard !scanning else { return }
        let hosts = Self.localSubnets().flatMap { base in (1...254).map { "\(base).\($0)" } }
        guard !hosts.isEmpty else { return }
        scanning = true
        Task {
            var found: [Machine] = []
            let answers = await Task.detached { Discovery.ask() }.value
            for a in answers {
                found.append(Machine(name: a.name.isEmpty ? "amiga @ \(a.host)" : a.name,
                                     host: a.host, port: a.port, token: token))
            }
            let answered = Set(answers.filter { $0.port == 7846 }.map(\.host))
            let maxInFlight = 48        // bound concurrent sockets on blocking I/O
            await withTaskGroup(of: (String, Bool).self) { group in
                var it = hosts.filter { !answered.contains($0) }.makeIterator()
                func launch() -> Bool {
                    guard let host = it.next() else { return false }
                    group.addTask {
                        // Probe token-less: a banner or an AUTH_REQUIRED both
                        // mean "an agent lives here".
                        let probe = AmigaClient(host: host, port: 7846, token: "")
                        do { _ = try await probe.ping(timeout: 1.2); return (host, true) }
                        catch AmigaWireError.authRequired { return (host, true) }
                        catch { return (host, false) }
                    }
                    return true
                }
                for _ in 0..<maxInFlight where launch() {}
                for await (host, ok) in group {
                    if ok { found.append(Machine(name: "amiga @ \(host)", host: host, token: token)) }
                    _ = launch()
                }
            }
            for m in found.sorted(by: { $0.host.compare($1.host, options: .numeric) == .orderedAscending })
            where !machines.contains(where: { $0.host == m.host && $0.port == m.port }) {
                machines.append(m)
            }
            save()
            scanning = false
            refreshNow()
        }
    }

    /// The /24 prefixes of every up, non-loopback IPv4 interface on this Mac.
    static func localSubnets() -> [String] {
        var out: Set<String> = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return [] }
        defer { freeifaddrs(ifap) }
        var p = ifap
        while let cur = p {
            let flags = Int32(cur.pointee.ifa_flags)
            if (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
               let a = cur.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let parts = String(cString: host).split(separator: ".")
                    if parts.count == 4 { out.insert(parts.prefix(3).joined(separator: ".")) }
                }
            }
            p = cur.pointee.ifa_next
        }
        return Array(out)
    }
}

/// The clients of the Amigas this Mac has reserved, for giving them back when
/// the app quits. Kept outside the main actor, where quitting cannot wait.
final class Reserved: @unchecked Sendable {
    static let shared = Reserved()
    private let lock = NSLock()
    private var clients: [UUID: AmigaClient] = [:]

    func add(_ id: UUID, _ client: AmigaClient) { lock.lock(); clients[id] = client; lock.unlock() }
    func remove(_ id: UUID) { lock.lock(); clients[id] = nil; lock.unlock() }

    /// Give every one back. Two seconds each at most.
    func releaseAll() {
        lock.lock(); let all = Array(clients.values); clients = [:]; lock.unlock()
        for c in all { c.releaseNow() }
    }
}
