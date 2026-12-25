import XCTest
@testable import AmigaKit

final class LaneTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }

    private func start() throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
    }
    override func tearDown() { if agent != nil { agent.stop(); client.forgetCertificate(); agent = nil } }

    private actor Log {
        var lines: [String] = []
        func add(_ s: String) { lines.append(s) }
    }

    @MainActor func testOneLanePerAmiga() {
        let a = AmigaClient(host: "Amiga.local", port: 7846)
        XCTAssertTrue(Lane.of(a) === Lane.of(AmigaClient(host: "amiga.local", port: 7846)))
        XCTAssertFalse(Lane.of(a) === Lane.of(AmigaClient(host: "amiga.local", port: 7848)))
    }

    @MainActor func testWithoutAnUploadNothingWaits() async {
        let lane = Lane()
        let n = await lane.turn { 7 }
        XCTAssertEqual(n, 7)
        await lane.breathe()                                        // nobody waits: returns at once
    }

    @MainActor func testAShortRequestWaitsForAGapInTheUpload() async throws {
        let lane = Lane(), log = Log()
        lane.began()
        XCTAssertTrue(lane.uploading)
        let key = Task { await lane.turn { await log.add("key") } }
        try await Task.sleep(nanoseconds: 150_000_000)
        let before = await log.lines
        XCTAssertEqual(before, [])                                  // held back, not sent
        await log.add("piece 1")
        await lane.breathe()                                        // returns when the key is through
        await log.add("piece 2")
        await key.value
        let after = await log.lines
        XCTAssertEqual(after, ["piece 1", "key", "piece 2"])
        lane.ended()
        XCTAssertFalse(lane.uploading)
    }

    @MainActor func testWhatWaitsAtTheEndGoesWhenTheUploadIsOver() async throws {
        let lane = Lane(), log = Log()
        lane.began()
        let key = Task { await lane.turn { await log.add("key") } }
        try await Task.sleep(nanoseconds: 60_000_000)
        lane.ended()
        await key.value
        let lines = await log.lines
        XCTAssertEqual(lines, ["key"])
    }

    @MainActor func testAnUploadDoesNotWaitForeverForASlowRequest() async throws {
        let lane = Lane()
        lane.patience = 0.2
        lane.began()
        let slow = Task { await lane.turn { try? await Task.sleep(nanoseconds: 1_000_000_000) } }
        try await Task.sleep(nanoseconds: 60_000_000)
        let t = Date()
        await lane.breathe()
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.8)
        lane.ended()
        await slow.value
    }

    private let big = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })

    /// What was typed while a file went up arrives whole and in order, in between the pieces.
    @MainActor func testTypingDuringAnUploadArrives() async throws {
        try start()
        let client = client, big = big
        let lane = Lane.of(client)
        lane.watch()
        defer { lane.unwatch() }
        let q = InputQueue(client: client)
        var failed = 0
        q.onSent = { if $0 != nil { failed += 1 } }
        let upload = Task { try await client.sendFile("RAM:nebenher", big) }
        for word in ["dir ", "ram: ", "all"] {
            try await Task.sleep(nanoseconds: 30_000_000)
            q.type(word)
        }
        try await upload.value
        await q.finish()
        XCTAssertEqual(failed, 0)
        let typed = agent.frames("8").map { String($0.dropFirst(2)) }.joined()
        XCTAssertEqual(typed.replacingOccurrences(of: "04", with: ""),
                       "dir ram: all".unicodeScalars.map { String(format: "%02x", $0.value) }.joined())
        XCTAssertEqual(try Data(contentsOf: agent.dir.appendingPathComponent("nebenher")), big)
        XCTAssertEqual(agent.frames("25").count, 11)                // probe + 10 pieces of 256 KiB
        XCTAssertFalse(lane.uploading)
    }
}
