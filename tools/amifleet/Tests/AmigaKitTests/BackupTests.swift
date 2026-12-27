import XCTest
@testable import AmigaKit

final class BackupTests: XCTestCase {
    private var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// A pretend Amiga: path → contents; a drawer is whatever has files below it.
    private final class Disk: @unchecked Sendable {
        var files: [String: String] = [:]
        var dates: [String: String] = [:]
        var unreadable: Set<String> = []
        var fetched: [String] = []

        func list(_ dir: String) throws -> [AmigaDirEntry] {
            if unreadable.contains(dir) { throw AmigaWireError.refused("object is in use") }
            var out: [String: AmigaDirEntry] = [:]
            for (path, text) in files where path.hasPrefix(dir) {
                var rest = path.dropFirst(dir.count)
                if rest.hasPrefix("/") { rest = rest.dropFirst() } else if !dir.hasSuffix(":") { continue }
                let parts = rest.split(separator: "/")
                guard let first = parts.first else { continue }
                let name = String(first)
                out[name] = AmigaDirEntry(isDir: parts.count > 1, isLink: name.hasSuffix(".link"),
                                          size: parts.count > 1 ? 0 : text.utf8.count, protection: "----rwed",
                                          date: dates[path] ?? "01-Jan-99 00:00:00", name: name)
            }
            return Array(out.values)
        }
        func fetch(_ path: String, _ size: Int) throws -> Data {
            if unreadable.contains(path) { throw AmigaWireError.refused("read error") }
            fetched.append(path)
            return Data(files[path]!.utf8)
        }
    }

    private func run(_ disk: Disk, roots: [String] = ["S:", "Work:Tools"], after previous: BackupState? = nil,
                     at now: Date) async throws -> BackupState {
        disk.fetched = []
        return try await BackupStore.run(machine: "A1200", roots: roots, into: dir, previous: previous, now: now,
                                         list: { try disk.list($0) }, fetch: { try disk.fetch($0, $1) }, progress: { _ in })
    }

    func testNamesOnTheMac() {
        XCTAssertEqual(BackupStore.relative("S:Startup-Sequence"), "S/Startup-Sequence")
        XCTAssertEqual(BackupStore.relative("Work:Tools/Größe/x"), "Work/Tools/Größe/x")
        XCTAssertNil(BackupStore.relative("S:../../etc/passwd"))
        XCTAssertNil(BackupStore.relative("S:a//b"))
        XCTAssertNil(BackupStore.relative(":x"))
        XCTAssertNil(BackupStore.relative("no volume"))
        XCTAssertEqual(BackupStore.roots(from: " s:, Work:Tools/ ,S:, nonsense, DEVS:\nENVARC:"), ["s:", "Work:Tools", "DEVS:", "ENVARC:"])
        XCTAssertEqual(BackupStore.join("S:", "x"), "S:x")
        XCTAssertEqual(BackupStore.join("Work:Tools", "x"), "Work:Tools/x")
    }

    func testAStateHoldsTheFilesAsTheyWere() async throws {
        let disk = Disk()
        disk.files = ["S:Startup-Sequence": "one", "S:Sub/deep/x": "deep", "Work:Tools/t": "tool",
                      "Work:Other/not": "outside", "S:way.link": "link"]
        let state = try await run(disk, at: Date(timeIntervalSince1970: 1_000_000))
        XCTAssertEqual(Set(state.manifest.files.keys), ["S:Startup-Sequence", "S:Sub/deep/x", "Work:Tools/t"])
        XCTAssertEqual(try String(contentsOf: state.file("S:Sub/deep/x")!), "deep")
        XCTAssertNil(state.file("Work:Other/not"))
        XCTAssertEqual(state.manifest.files["S:Startup-Sequence"]?.protection, "----rwed")
        XCTAssertEqual(state.manifest.bytes, 11)
        XCTAssertEqual(BackupStore.states(in: dir).map(\.manifest), [state.manifest])
    }

    func testOnlyWhatChangedIsFetchedAgain() async throws {
        let disk = Disk()
        disk.files = ["S:a": "one", "S:b": "two", "S:c": "three"]
        let first = try await run(disk, roots: ["S:"], at: Date(timeIntervalSince1970: 1_000_000))
        XCTAssertEqual(disk.fetched.sorted(), ["S:a", "S:b", "S:c"])

        disk.files["S:b"] = "TWO!"; disk.dates["S:b"] = "02-Jan-99 00:00:00"
        disk.files["S:c"] = nil
        disk.files["S:d"] = "new"
        let second = try await run(disk, roots: ["S:"], after: first, at: Date(timeIntervalSince1970: 1_000_100))
        XCTAssertEqual(disk.fetched.sorted(), ["S:b", "S:d"])
        XCTAssertEqual(try String(contentsOf: second.file("S:a")!), "one")           // linked, still whole
        XCTAssertEqual(try String(contentsOf: first.file("S:b")!), "two")            // the old state is untouched
        XCTAssertEqual(try String(contentsOf: second.file("S:b")!), "TWO!")

        let diff = BackupDiff(from: first.manifest, to: second.manifest)
        XCTAssertEqual(diff.new, ["S:d"])
        XCTAssertEqual(diff.changed, ["S:b"])
        XCTAssertEqual(diff.gone, ["S:c"])
        XCTAssertEqual(BackupDiff(from: nil, to: first.manifest).new, ["S:a", "S:b", "S:c"])
        XCTAssertEqual(BackupStore.states(in: dir).map(\.url.lastPathComponent),
                       [second.url.lastPathComponent, first.url.lastPathComponent])   // newest first
    }

    func testWhatCannotBeReadIsNotedAndNotCalledGone() async throws {
        let disk = Disk()
        disk.files = ["S:a": "one", "S:Locked/x": "x", "S:busy": "busy"]
        let first = try await run(disk, roots: ["S:"], at: Date(timeIntervalSince1970: 1_000_000))
        disk.unreadable = ["S:Locked", "S:busy"]
        disk.dates["S:busy"] = "03-Jan-99 00:00:00"
        let second = try await run(disk, roots: ["S:"], after: first, at: Date(timeIntervalSince1970: 1_000_100))
        XCTAssertEqual(Set(second.manifest.failed.keys), ["S:Locked", "S:busy"])
        XCTAssertEqual(Set(second.manifest.files.keys), ["S:a"])
        XCTAssertTrue(BackupDiff(from: first.manifest, to: second.manifest).isEmpty)
        // A drawer no longer backed up has not gone either.
        let third = try await run(disk, roots: ["Work:Tools"], after: second, at: Date(timeIntervalSince1970: 1_000_200))
        XCTAssertTrue(BackupDiff(from: second.manifest, to: third.manifest).isEmpty)
    }

    func testACancelledRunLeavesNothingBehind() async throws {
        let disk = Disk()
        disk.files = ["S:a": "one", "S:b": "two"]
        let dir = dir!
        let task = Task {
            try await BackupStore.run(machine: "A1200", roots: ["S:"], into: dir, previous: nil,
                                      list: { try disk.list($0) },
                                      fetch: { path, size in
                                          withUnsafeCurrentTask { $0?.cancel() }
                                          return try disk.fetch(path, size)
                                      }, progress: { _ in })
        }
        do { _ = try await task.value; XCTFail("ran to the end") } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }

    // ---- a whole state back ---------------------------------------------

    private func file(_ size: Int, _ date: String = "01-Jan-99 00:00:00", _ bits: String = "----rwed") -> BackupManifest.File {
        .init(size: size, date: date, protection: bits)
    }

    func testRestorePlanSendsWhatIsMissingOrDifferent() {
        var m = BackupManifest(machine: "A1200", taken: Date(), roots: ["S:"])
        m.files = ["S:same": file(3), "S:bigger": file(9), "S:older": file(3, "02-Feb-98 10:00:00"),
                   "S:bits": file(3, "01-Jan-99 00:00:00", "----rw-d"), "S:Sub/gone": file(5), "S:Archived": file(3)]
        let now: [String: BackupManifest.File] = [
            "S:same": file(3), "S:bigger": file(4), "S:older": file(3), "S:bits": file(3),
            "s:archived": file(3, "01-Jan-99 00:00:00", "---arwed"),      // another case, and only the archive bit differs
            "S:new-since": file(1)]
        let plan = RestorePlan(state: m, now: now)
        XCTAssertEqual(plan.send, ["S:bigger", "S:bits", "S:older", "S:Sub/gone"])
        XCTAssertEqual(plan.missing, 1)
        XCTAssertEqual(plan.same, 2)
        XCTAssertEqual(plan.extra, ["S:new-since"])
        XCTAssertEqual(plan.bytes, 9 + 3 + 3 + 5)
        XCTAssertTrue(RestorePlan(state: m, now: m.files).send.isEmpty)
    }

    func testRestorePlanNamesWhatIsNewerOnTheAmiga() {
        var m = BackupManifest(machine: "A1200", taken: Date(), roots: ["S:"])
        m.files = ["S:User-Startup": file(1513, "26-Dec-26 20:42:39"), "S:old": file(5, "26-Dec-26 20:00:00"),
                   "S:odd": file(5, "26-Dec-26 20:00:00"), "S:gone": file(7), "S:size": file(9)]
        let now: [String: BackupManifest.File] = [
            "S:User-Startup": file(1683, "26-Dec-26 21:58:23"),           // changed after the backup
            "S:old": file(5, "25-Dez-26 09:00:00"),                       // older there, and a German month
            "S:odd": file(5, "Today 09:00:00"),                           // unreadable: better safe
            "S:size": file(4)]                                            // same date, another size
        let plan = RestorePlan(state: m, now: now)
        XCTAssertEqual(plan.send, ["S:gone", "S:odd", "S:old", "S:size", "S:User-Startup"])
        XCTAssertEqual(plan.newer, ["S:odd", "S:User-Startup"])
        let spared = plan.sparingNewer
        XCTAssertEqual(spared.send, ["S:gone", "S:old", "S:size"])
        XCTAssertEqual(spared.bytes, 7 + 5 + 9)
        XCTAssertTrue(spared.newer.isEmpty)
    }

    func testDrawersAboveAndDates() {
        XCTAssertEqual(BackupStore.drawers(above: "Work:a/b/c").map { "\($0.dir)|\($0.name)" }, ["Work:|a", "Work:a|b"])
        XCTAssertTrue(BackupStore.drawers(above: "S:Startup-Sequence").isEmpty)
        XCTAssertEqual(BackupStore.setDateArgument("25-Dec-26 21:04:11"), "25-Dec-26 21:04:11")
        XCTAssertEqual(BackupStore.setDateArgument("25-Dez-26 21:04:11"), "25-Dez-26 21:04:11")
        for bad in ["Today 21:04:11", "Heute 21:04:11", "", "25-Dec-26", "25-Dec-26 21:04:11\nDelete x", "25-Dec-26 21:04:11 ALL", "1-\"-2 1:2:3"] {
            XCTAssertNil(BackupStore.setDateArgument(bad), bad)
        }
    }

    func testOnlyTheNewestStatesAreKeptAndStayWhole() async throws {
        let disk = Disk()
        disk.files = ["S:same": "never changes", "S:x": "v0"]
        var last: BackupState?
        for n in 0..<5 {
            disk.files["S:x"] = "v\(n)"; disk.dates["S:x"] = "0\(n + 1)-Jan-99 00:00:00"
            last = try await run(disk, roots: ["S:"], after: last, at: Date(timeIntervalSince1970: 1_000_000 + Double(n) * 100))
        }
        XCTAssertEqual(disk.fetched, ["S:x"])                       // S:same came once and was linked since

        XCTAssertEqual(BackupStore.prune(in: dir, keep: 0), 0)       // 0 keeps them all
        XCTAssertEqual(BackupStore.states(in: dir).count, 5)
        XCTAssertEqual(BackupStore.surplus(in: dir, keep: 2).map { try? String(contentsOf: $0.file("S:x")!) }, ["v0", "v1", "v2"])

        var removed: [String] = []
        let gone = BackupStore.prune(in: dir, keep: 2) { removed.append($0.lastPathComponent); try FileManager.default.removeItem(at: $0) }
        XCTAssertEqual(gone, 3)
        XCTAssertEqual(removed, removed.sorted())                   // oldest first
        let left = BackupStore.states(in: dir)
        XCTAssertEqual(left.map { try? String(contentsOf: $0.file("S:x")!) }, ["v4", "v3"])
        // The file that was fetched for the first state, now gone, is still in both.
        for state in left {
            XCTAssertEqual(try String(contentsOf: state.file("S:same")!), "never changes")
            XCTAssertEqual(state.manifest.files.count, 2)
        }
        XCTAssertEqual(BackupStore.prune(in: dir, keep: 2), 0)       // nothing more to do

        // One that will not go stops the run and is counted as kept.
        struct No: Error {}
        XCTAssertEqual(BackupStore.prune(in: dir, keep: 1) { _ in throw No() }, 0)
        XCTAssertEqual(BackupStore.states(in: dir).count, 2)
    }

    func testScheduleIsDue() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(BackupSchedule.off.isDue(last: nil, now: now))
        XCTAssertTrue(BackupSchedule.daily.isDue(last: nil, now: now))
        XCTAssertFalse(BackupSchedule.daily.isDue(last: now.addingTimeInterval(-23 * 3600), now: now))
        XCTAssertTrue(BackupSchedule.daily.isDue(last: now.addingTimeInterval(-24 * 3600), now: now))
        XCTAssertFalse(BackupSchedule.weekly.isDue(last: now.addingTimeInterval(-6 * 24 * 3600), now: now))
        XCTAssertTrue(BackupSchedule.weekly.isDue(last: now.addingTimeInterval(-8 * 24 * 3600), now: now))
        XCTAssertTrue(BackupSchedule.daily.isDue(last: now.addingTimeInterval(3600), now: now))     // the clock went back
    }

    func testAWholeStateGoesBackToTheAgent() async throws {
        let port = UInt16.random(in: 20000...48000)
        let agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        let client = AmigaClient(host: "127.0.0.1", port: port)
        defer { agent.stop(); client.forgetCertificate() }

        var m = BackupManifest(machine: "A1200", taken: Date(), roots: ["RAM:"])
        m.files = ["RAM:same": file(4), "RAM:changed": file(5), "RAM:missing": file(6)]
        let url = dir.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("files/RAM"), withIntermediateDirectories: true)
        for (name, text) in [("same", "same"), ("changed", "after"), ("missing", "back!!")] {
            try Data(text.utf8).write(to: url.appendingPathComponent("files/RAM/\(name)"))
        }
        let state = BackupState(url: url, manifest: m)
        try await client.putFile("RAM:same", Data("same".utf8))
        try await client.putFile("RAM:changed", Data("before it".utf8))
        try await client.putFile("RAM:stays", Data("x".utf8))

        let plan = try await client.restorePlan(for: state)
        XCTAssertEqual(plan.send, ["RAM:changed", "RAM:missing"])
        XCTAssertEqual(plan.extra, ["RAM:log", "RAM:stays"])                // the test agent's own log lies there too
        let failed = try await client.restore(plan, from: state) { _, _ in }
        XCTAssertTrue(failed.isEmpty, "\(failed)")
        func on(_ name: String) -> String? { try? String(contentsOf: agent.dir.appendingPathComponent(name), encoding: .utf8) }
        XCTAssertEqual(on("changed"), "after")
        XCTAssertEqual(on("missing"), "back!!")
        XCTAssertEqual(on("stays"), "x")                                  // nothing is deleted
        let again = try await client.restorePlan(for: state)
        XCTAssertTrue(again.send.isEmpty)
    }
}
