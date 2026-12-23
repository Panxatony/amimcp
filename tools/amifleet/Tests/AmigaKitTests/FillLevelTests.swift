import XCTest
@testable import AmigaKit

final class FillLevelTests: XCTestCase {
    func testFromTheAgent() async throws {
        let port = UInt16.random(in: 20000...48000)
        let agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        let client = AmigaClient(host: "127.0.0.1", port: port)
        defer { agent.stop(); client.forgetCertificate() }

        let memory = try await client.memory()
        XCTAssertEqual(memory, AmigaMemory(chip: 2_095_104, fast: 268_435_456))

        // An empty drive has no figures, and NET's percentage contradicts its own.
        let f = try await client.fillLevels(volumes: ["Work", "RAM Disk", "Daten", "Meine Daten"])
        XCTAssertEqual(f.map(\.drive), ["RAM", "DH0", "DH1"])
        XCTAssertEqual(f.map(\.volume), ["RAM Disk", "Work", "Meine Daten"])
        XCTAssertEqual(f[1].bytes, 1 << 30)
        XCTAssertEqual(f[1].used, 0.93, accuracy: 0.005)
        XCTAssertEqual(AmigaDisk.size(f[2].free), "385.6 GB")

        // While the shell is busy it is refused, not queued.
        _ = try await client.execFollowing("sleep 20", wait: 0)
        do { _ = try await client.memory(); XCTFail() }
        catch AmigaWireError.refused(let why) { XCTAssertTrue(why.hasPrefix("a command is still running")) }
        try await client.breakCommand()
    }

    /// As printed by a real Amiga with OS 3.2.
    func testOS32() {
        let f = AmigaFill.parse("""
        Mounted disks:
        Unit      Size       Used       Free Full Errs   Status   Name
        DF0       No disk present
        DF1       No disk present
        DH0      1027M      31837    2072441   2%   0  Read/Write Work
        DH1      3068M       3542    6280280   0%   0  Read/Write Apps
        RAM      2317M    2121969     251578  89%   0  Read/Write RAM Disk
        TR0        63M      36812      93234  28%   0  Read/Write TRANSFER

        Volumes available:
        Apps [Mounted]
        RAM Disk [Mounted]
        """, volumes: ["RAM Disk", "TRANSFER", "Apps", "Work"])
        XCTAssertEqual(f.map(\.drive), ["DH0", "DH1", "RAM", "TR0"])
        XCTAssertEqual(f.map(\.volume), ["Work", "Apps", "RAM Disk", "TRANSFER"])
        XCTAssertEqual(f.map { AmigaDisk.size($0.free) }, ["1011 MB", "3.0 GB", "246 MB", "45 MB"])
    }

    func testOtherLayouts() {
        // Commodore's own example, with the DOS type of later versions.
        let old = """
        Mounted disks:
        Unit Size Used Free Full Errors Status     Name         DOS Type
        DF0: 837K 1742   16  98%      0 Read Only  Workbench2.0 DOS\\01
        DF1: 837K  211 1547  12%      0 Read/Write Text-6       DOS\\03
        """
        let f = AmigaFill.parse(old, volumes: ["Workbench2.0"])
        XCTAssertEqual(f.map(\.drive), ["DF0", "DF1"])
        XCTAssertEqual(f.map(\.volume), ["Workbench2.0", ""])
        XCTAssertEqual(AmigaMemory.parse("Chip 1.000.000 1.097.152 2.097.152 900.000"), AmigaMemory(chip: 2_097_152, fast: 0))
        XCTAssertNil(AmigaMemory.parse("Installed: 536.870.912\nFree:      437.252.096"))
        XCTAssertNil(AmigaMemory.parse("chip 1 2 900 4"))
        XCTAssertEqual(AmigaFill.parse("", volumes: []), [])
    }
}
