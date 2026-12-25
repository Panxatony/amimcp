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
}
