import XCTest
@testable import AmigaKit

final class PackagesTests: XCTestCase {
    func testReceipts() {
        let list = AmigaPackage.parse("#amipkg-db 1\nmui38|3.8|0|0\n\namipkg|0.7.12|1|0|neu|mehr\nold|-|0|0\nkaputt\n../../S/x|1|0|0\nmui38|3.9|0|0\nuser-a.b_c|2.6b|1|0\r\n")
        XCTAssertEqual(list, [AmigaPackage(id: "amipkg", version: "0.7.12"), AmigaPackage(id: "mui38", version: "3.8"),
                              AmigaPackage(id: "old", version: ""), AmigaPackage(id: "user-a.b_c", version: "2.6b")])
        XCTAssertEqual(AmigaPackage.parse(""), [])
    }

    func testThroughTheAgent() async throws {
        let port = UInt16.random(in: 20000...48000)
        let agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        let client = AmigaClient(host: "127.0.0.1", port: port)
        defer { agent.stop(); client.forgetCertificate() }
        let none = try await client.packages()
        XCTAssertNil(none)
        let db = agent.dir.appendingPathComponent("db/files")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
        try Data("amiagent|0.17.0|1|0\nmui38|3.8|0|0\n".utf8).write(to: db.deletingLastPathComponent().appendingPathComponent("installed.txt"))
        try Data("SYS:Programs/amiagent/amiagent|ab12\nSYS:Programs/amiagent/README.txt\n".utf8).write(to: db.appendingPathComponent("amiagent.files"))
        let found = try await client.packages()
        let list = try XCTUnwrap(found)
        XCTAssertEqual(list.home, "AMIPKG:")
        XCTAssertEqual(list.packages.map(\.id), ["amiagent", "mui38"])
        let files = try await client.files(of: list.packages[0], in: list)
        XCTAssertEqual(files, ["SYS:Programs/amiagent/amiagent", "SYS:Programs/amiagent/README.txt"])
        let bare = try await client.files(of: list.packages[1], in: list)
        XCTAssertEqual(bare, [])
        let updates = try await client.packageUpdates(in: list)
        XCTAssertEqual(updates, ["amiagent": "0.17.1"])
        let own = try await client.packages(drawer: "Work:amipkg/x")
        XCTAssertNil(own)
        // The program instead of its drawer: Work:amipkg is a file here (212).
        try Data().write(to: agent.dir.appendingPathComponent("amipkg"))
        let program = try await client.packages(drawer: "Work:amipkg")
        XCTAssertEqual(program?.home, "Work:")
        XCTAssertEqual(program?.packages.count, 2)
    }

    func testUpdatesAsAmipkgPrintsThem() {
        XCTAssertEqual(AmigaClient.updates("amiagent                 0.17.0 -> 0.17.1\nold                      version unknown (reinstall to adopt versioning)\nahi                      6.0 -> 6.0 beta 2\n"),
                       ["amiagent": "0.17.1", "ahi": "6.0 beta 2"])
        XCTAssertEqual(AmigaClient.updates("Everything is up to date.\n"), [:])
    }
}
