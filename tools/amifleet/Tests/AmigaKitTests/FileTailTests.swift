import XCTest
@testable import AmigaKit

final class FileTailTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var tail: FileTail!
    private var file: URL { agent.dir.appendingPathComponent("x.log") }

    override func setUpWithError() throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        tail = FileTail(client: AmigaClient(host: "127.0.0.1", port: port), path: "Work:x.log")
    }
    override func tearDown() {
        if agent != nil { agent.stop(); AmigaClient(host: "127.0.0.1", port: port).forgetCertificate(); agent = nil }
    }
    private func write(_ s: String) throws { try AmigaText.encode(s).write(to: file) }
    private func append(_ s: String) throws {
        let h = try FileHandle(forWritingTo: file); defer { try? h.close() }
        try h.seekToEnd(); try h.write(contentsOf: AmigaText.encode(s))
    }
    private func poll() async throws -> String? { try await tail.poll() }

    func testGrowsAndFetchesOnlyWhatIsNew() async throws {
        try write("eins\r\nGröße\r\n")
        var s = try await poll(); XCTAssertEqual(s, "eins\nGröße\n")
        s = try await poll(); XCTAssertNil(s)
        try append("zw"); s = try await poll(); XCTAssertEqual(s, "eins\nGröße\nzw")
        try append("ei\n"); s = try await poll(); XCTAssertEqual(s, "eins\nGröße\nzwei\n")
        await tail.clear()
        s = try await poll(); XCTAssertNil(s)
        try append("drei\n"); s = try await poll(); XCTAssertEqual(s, "drei\n")
    }

    func testLargeFileShowsItsEnd() async throws {
        let lines = (0..<60_000).map { "Zeile \($0)\n" }
        try write(lines.joined())
        let size = lines.joined().utf8.count
        var s = try await poll()
        XCTAssertTrue(s!.hasSuffix("Zeile 59999\n"))
        XCTAssertTrue(s!.hasPrefix("Zeile "))
        XCTAssertLessThanOrEqual(s!.count, FileTail.maxShown)
        s = try await poll(); XCTAssertNil(s)
        XCTAssertEqual(agent.frames("20").last, "20 \(size - 64) 65")     // idle: a few bytes
        // More than one read's worth at once arrives over several polls.
        let more = (0..<60_000).map { "Neu \($0)\n" }
        try append(more.joined())
        for _ in 0..<4 { if let n = try await poll() { s = n } }
        XCTAssertTrue(s!.hasSuffix("Neu 59998\nNeu 59999\n"))
        XCTAssertLessThanOrEqual(s!.count, FileTail.maxShown)
    }

    func testStartedOver() async throws {
        try write("alt 1\nalt 2")
        _ = try await poll()
        try write("neu\n")                                              // shorter
        var s = try await poll(); XCTAssertEqual(s, "alt 1\nalt 2\n--- \(mark) ---\nneu\n")
        try write("ganz andere, längere Datei\n")                       // longer
        s = try await poll(); XCTAssertTrue(s!.hasSuffix("neu\n--- \(mark) ---\nganz andere, längere Datei\n"))
        try write("")
        s = try await poll(); XCTAssertTrue(s!.hasSuffix("--- \(mark) ---\n"))
        try append("weiter\n")
        s = try await poll(); XCTAssertTrue(s!.hasSuffix("--- \(mark) ---\nweiter\n"))
    }
    private var mark: String { Language.t("file started over", "Datei neu begonnen") }

    func testMissingAndLocked() async throws {
        func fails(_ code: String) async {
            do { _ = try await poll(); XCTFail("should throw") } catch { XCTAssertTrue(error.localizedDescription.contains(code)) }
        }
        await fails("205")
        try write("da\n")
        var s = try await poll(); XCTAssertEqual(s, "da\n")
        let lock = file.appendingPathExtension("lock")
        try Data().write(to: lock)
        await fails("202")
        try append("mehr\n")
        try FileManager.default.removeItem(at: lock)
        s = try await poll(); XCTAssertEqual(s, "da\nmehr\n")
    }

    func testOnlyText() async throws {
        try Data([0, 0, 3, 0xF3, 0, 0, 0, 1]).write(to: file)
        do { _ = try await poll(); XCTFail() } catch { XCTAssertEqual(error as? AmigaTextFileError, .notText) }
        XCTAssertEqual(FileTail.readable(Data("\u{1B}[1mfett\u{1B}[0m\t".utf8) + [0x9B, 0x33, 0x6D, 0xE4, 0, 7, 10]), "fett\tä\n")
    }
}
