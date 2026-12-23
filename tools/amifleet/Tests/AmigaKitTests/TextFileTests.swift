import XCTest
@testable import AmigaKit

final class TextFileTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }

    override func setUpWithError() throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
    }
    override func tearDown() { agent?.stop(); client.forgetCertificate() }

    private func url(_ name: String) -> URL { agent.dir.appendingPathComponent(name) }
    private func write(_ name: String, _ bytes: Data) throws { try bytes.write(to: url(name)) }
    private func read(_ name: String) -> Data? { try? Data(contentsOf: url(name)) }
    private func latin(_ s: String) -> Data { s.data(using: .isoLatin1)! }
    private func expect(_ wanted: AmigaTextFileError, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("no error") }
        catch let e as AmigaTextFileError { XCTAssertEqual(e, wanted) }
        catch { XCTFail("\(error)") }
    }

    func testEditKeepsCharsetAndABackup() async throws {
        try write("Startup-Sequence", latin("; Größe\nSetPatch\n"))
        let f = try await client.loadText("S:Startup-Sequence")
        XCTAssertEqual(f.text, "; Größe\nSetPatch\n")
        let g = try await client.saveText(f, f.text + "Echo \"für dich\"\r\n", backup: true)
        XCTAssertEqual(read("Startup-Sequence"), latin("; Größe\nSetPatch\nEcho \"für dich\"\n"))
        XCTAssertEqual(read("Startup-Sequence.amifleet"), latin("; Größe\nSetPatch\n"))
        // The result is the base of the next save.
        _ = try await client.saveText(g, "x\n", backup: false)
        XCTAssertEqual(read("Startup-Sequence"), latin("x\n"))
        XCTAssertEqual(read("Startup-Sequence.amifleet"), latin("; Größe\nSetPatch\n"))
    }

    func testLineEndsSurvive() async throws {
        try write("dos", Data("a\r\nb\r\n".utf8)); try write("mixed", Data("a\r\nb\n".utf8))
        let dos = try await client.loadText("S:dos"), mixed = try await client.loadText("S:mixed")
        XCTAssertEqual(dos.text, "a\nb\n")
        _ = try await client.saveText(dos, "a\nb\nc\n", backup: false)
        _ = try await client.saveText(mixed, mixed.text + "c\n", backup: false)
        XCTAssertEqual(read("dos"), Data("a\r\nb\r\nc\r\n".utf8))
        XCTAssertEqual(read("mixed"), Data("a\r\nb\nc\n".utf8))
    }

    func testNewFile() async throws {
        let f = try await client.loadText("S:User-Startup")
        XCTAssertTrue(f.isNew)
        _ = try await client.saveText(f, "Assign\n", backup: true)
        XCTAssertEqual(read("User-Startup"), Data("Assign\n".utf8))
        XCTAssertNil(read("User-Startup.amifleet"))
    }

    func testChangedMeanwhile() async throws {
        try write("s", Data("one".utf8))
        let f = try await client.loadText("S:s")
        try write("s", Data("two".utf8))
        await expect(.changed) { _ = try await client.saveText(f, "mine", backup: true) }
        XCTAssertEqual(read("s"), Data("two".utf8))
        _ = try await client.saveText(f, "mine", backup: true, force: true)
        XCTAssertEqual(read("s"), Data("mine".utf8))
        XCTAssertEqual(read("s.amifleet"), Data("two".utf8))
    }

    func testUnencodableTextTouchesNothing() async throws {
        try write("s", Data("one".utf8))
        let f = try await client.loadText("S:s")
        do { _ = try await client.saveText(f, "Echo “hi”", backup: true); XCTFail() } catch AmigaWireError.unencodable {}
        XCTAssertEqual(read("s"), Data("one".utf8))
        XCTAssertNil(read("s.amifleet"))
    }

    func testFailedWriteRestoresTheOldFile() async throws {
        try write("full", Data("the good one".utf8))
        let f = try await client.loadText("S:full")
        await expect(.writeFailed("write failed (disk full or connection lost)", restored: true)) {
            _ = try await client.saveText(f, "longer than before", backup: true)
        }
        XCTAssertEqual(read("full"), Data("the good one".utf8))
    }

    func testScriptBitIsPutBack() async throws {
        try write("script", Data("Echo\n".utf8))
        let f = try await client.loadText("S:script")
        _ = try await client.saveText(f, "Echo 2\n", backup: false)
        XCTAssertEqual(agent.frames("2"), ["2 Protect \"S:script\" srwed"])
    }

    func testBinaryAndHugeFilesAreRefused() async throws {
        try write("prog", Data([0, 0, 3, 0xF3])); try write("huge", Data(repeating: 65, count: (1 << 20) + 1))
        await expect(.notText) { _ = try await client.loadText("C:prog") }
        await expect(.tooLarge) { _ = try await client.loadText("C:huge") }
    }

    func testVolumes() async throws {
        let v = try await client.volumes()
        XCTAssertEqual(v.map(\.name), ["RAM Disk", "Work"])
        XCTAssertTrue(v.allSatisfy(\.isDir))
    }

    func testNames() {
        XCTAssertEqual(AmigaClient.backupPath(for: "SYS:Prefs/Env"), "SYS:Prefs/Env.amifleet")
        let long = AmigaClient.backupPath(for: "S:" + String(repeating: "x", count: 30))
        XCTAssertEqual(long.count, 2 + 30)
        XCTAssertEqual(AmigaClient.quoted("RAM:a*\"b"), "\"RAM:a***\"b\"")
    }
}
