import XCTest
@testable import AmigaKit

final class SystemToolsTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }

    private func start() throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
    }
    override func tearDown() { if agent != nil { agent.stop(); client.forgetCertificate(); agent = nil } }

    private func pairs(_ l: AmigaTaskList) -> [String] { l.tasks.map { "\($0.name):\($0.priority)" } }

    func testTasks() async throws {
        try start()
        let l = try await client.tasks()
        XCTAssertEqual(pairs(l), ["input.device:20", "RAM:10", "amiagent:0", "imp3, Player:0"])
        XCTAssertTrue(l.complete)
        XCTAssertEqual(AmigaTaskList.parse("").tasks, [])
    }

    func testTaskNamesWithBrackets() {
        XCTAssertEqual(pairs(.parse("DH0 (boot) (-5), (unnamed) (0), a (1) (2)")), ["a (1):2", "(unnamed):0", "DH0 (boot):-5"])
    }

    func testLongTaskListIsPutTogether() {
        // As the agent does it: skip what no longer fits, say nothing.
        let all = (0..<70).map { "\(["alpha", "beta", "gimp", "dudu"][$0 % 4])\($0) task (\($0 % 3))" } + ["CON (5)", "CON (5)", "CON (3)"]
        func reply(_ key: String) -> String {
            var out = ""
            for e in all where key.isEmpty || e.lowercased().split(separator: "(")[0].contains(key) {
                if out.count + e.count + 3 < 1024 { out += (out.isEmpty ? "" : ", ") + e }
            }
            return out
        }
        XCTAssertGreaterThan(reply("").count, AmigaTaskList.safeLength)
        let keys = "abcdefghijklmnopqrstuvwxyz0123456789".map(String.init)
        let l = AmigaTaskList.parse(([""] + keys).map(reply).joined(separator: "\n"))
        XCTAssertEqual(l.tasks.count, all.count)
        XCTAssertEqual(l.tasks.filter { $0.name == "CON" }.map(\.priority), [5, 5, 3])
        XCTAssertFalse(l.complete)                  // "a" alone overflows, so it can't be sure
    }

    func testSetPriority() async throws {
        try start()
        let said = try await client.setPriority(of: "Tom's", to: -1)
        XCTAssertEqual(said, "Tom''s pri 0 -> -1")              // the double doesn't undouble it
        XCTAssertTrue(agent.lines.contains("'TASKPRI \"Tom''s\" -1'"))
        do { _ = try await client.setPriority(of: "weg", to: 0); XCTFail() } catch AmigaWireError.refused {}
    }

    func testDisks() async throws {
        try start()
        let d = try await client.disks()
        XCTAssertEqual(d.map(\.id), ["trackdisk.device 0", "scsi.device 0"])
        XCTAssertEqual(d[0].bytes, 0)
        XCTAssertEqual(d[0].partitions, [.init(name: "DF0", bytes: 901_120, fileSystem: "OFS", bootPriority: 5)])
        XCTAssertEqual(d[1].bytes, 536_870_912_000)
        XCTAssertEqual(d[1].partitions.map(\.fileSystem), ["PFS\\3", "FFS Long Names"])
        XCTAssertEqual(d[1].partitions.map { AmigaDisk.size($0.bytes) }, ["1024 MB", "482.0 GB"])
        XCTAssertEqual(AmigaDisk.size(901_120), "880 KB")
        XCTAssertEqual(AmigaDisk.fileSystem(0), "")
        XCTAssertEqual(AmigaDisk.fileSystem(0x5346_5300), "SFS\\0")
        XCTAssertEqual(AmigaDisk.fileSystem(0x0102_0304), "0x1020304")
    }
}
