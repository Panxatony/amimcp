import XCTest
@testable import AmigaKit

/// The commands beyond the basics, against an agent that — like the real one —
/// serves nobody else while it waits for an EXEC.
final class AgentCommandTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }

    override func setUp() { port = UInt16.random(in: 20000...48000) }
    override func tearDown() { agent?.stop(); client.forgetCertificate() }
    private func start(_ mode: String = "new") throws {
        agent = try TestAgent("serial_agent.py", port: port, mode: mode)
    }

    private func running(_ command: String) async throws -> RunningCommand {
        guard case .running(let job) = try await client.execFollowing(command, wait: 1) else {
            throw XCTSkip("expected \(command) to outlive the wait")
        }
        return job
    }
    private func wait(for job: RunningCommand) async throws -> String? {
        for _ in 0..<50 {
            if let out = try await client.output(of: job) { return out }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    func testQuickCommandFinishesNormally() async throws {
        try start()
        guard case .finished(0, "Echo Größe") = try await client.execFollowing("Echo Größe") else { return XCTFail() }
    }

    func testLongCommandIsFollowedToItsOutput() async throws {
        try start()
        let job = try await running("sleep 2")
        let early = try await client.output(of: job)
        XCTAssertNil(early)
        let out = try await wait(for: job)
        XCTAssertEqual(out, "fertig: Größe\n")
        guard case .finished = try await client.execFollowing("Echo") else { return XCTFail("shell still blocked") }
    }

    func testKeptRequestIsAskedAgainUntilItIsAnswered() async throws {
        try start("beside")
        let c = client
        async let long = c.exec("sleep 3", deadline: 10)
        try await Task.sleep(nanoseconds: 300_000_000)
        let asked = Date()
        async let listed = Task.detached { try c.request(AmigaClient.cmdList, AmigaText.encode("SYS:"), timeout: 1) }.value
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertTrue(Busy.isWaiting("127.0.0.1"))
        _ = try await listed
        XCTAssertGreaterThan(Date().timeIntervalSince(asked), 2)
        XCTAssertFalse(Busy.isWaiting("127.0.0.1"))
        _ = try await long
    }

    func testBreakReachesACommandThatIsWaitedFor() async throws {
        try start("beside")
        let c = client
        async let long = c.execFollowing("sleep 60", wait: 600)
        try await Task.sleep(nanoseconds: 500_000_000)
        try await c.breakCommand()
        guard case .finished(_, let out) = try await long else { return XCTFail("not waited for") }
        XCTAssertEqual(out, "*** Break\n")
    }

    func testReservingTheAmiga() async throws {
        try start("lease")
        let c = client
        defer { Leases.set(nil, "127.0.0.1", port) }
        let v1 = try await c.leases().blocksUs
        XCTAssertFalse(v1)
        // Free: it is ours, and what we ask from now on carries the name.
        let got = try await c.claim(as: "amifleet-test")
        XCTAssertTrue(got.mine)
        XCTAssertEqual(Leases.name("127.0.0.1", port), "amifleet-test")
        let again = try await c.leases()
        XCTAssertTrue(again.mine)
        XCTAssertFalse(again.blocksUs)
        let v2 = try await c.exec("Echo hallo").1
        XCTAssertEqual(v2, "Echo hallo")
        // Given back: no name any more, and nobody holds it.
        try await c.release()
        XCTAssertNil(Leases.name("127.0.0.1", port))
        let v3 = try await c.leases().holder
        XCTAssertEqual(v3, "")
    }

    func testQueueingBehindSomebodyElse() async throws {
        try start("lease")
        let c = client
        defer { Leases.set(nil, "127.0.0.1", port) }
        _ = try await c.exec("take raytracer-1")
        do { _ = try await c.exec("Echo"); XCTFail("not refused") }
        catch AmigaWireError.refused(let why) { XCTAssertTrue(why.hasPrefix("BUSY: "), why) }
        let queued = try await c.claim(as: "amifleet-test")
        XCTAssertFalse(queued.mine)
        XCTAssertTrue(queued.blocksUs)
        XCTAssertEqual(queued.place, 1)
        XCTAssertEqual(queued.holder, "raytracer-1")
        // Leaving the queue.
        try await c.release()
        let v4 = try await c.leases().waiting
        XCTAssertEqual(v4, [])
    }

    func testLeaseNamesAreCleaned() {
        XCTAssertEqual(Leases.clean("amifleet Büro\n"), "amifleetBüro")
        XCTAssertEqual(Leases.clean(String(repeating: "x", count: 40)).count, 31)
        XCTAssertEqual(Leases.clean("€uro"), "uro")
    }

    func testSilentAgentIsNotWaitedFor() async throws {
        try start()
        let c = client
        async let long = c.exec("sleep 5", deadline: 10)
        try await Task.sleep(nanoseconds: 300_000_000)
        do {
            _ = try await Task.detached { try c.request(AmigaClient.cmdList, AmigaText.encode("SYS:"), timeout: 1) }.value
            XCTFail("answered")
        } catch AmigaWireError.unreachable {}
        XCTAssertFalse(Busy.isWaiting("127.0.0.1"))
        _ = try? await long
    }

    func testChangingRequestIsNotAskedTwice() async throws {
        try start("beside")
        let c = client
        async let long = c.exec("sleep 3", deadline: 10)
        try await Task.sleep(nanoseconds: 300_000_000)
        do {
            _ = try await Task.detached { try c.request(AmigaClient.cmdClipPut, Data("x".utf8), timeout: 1) }.value
            XCTFail("answered")
        } catch AmigaWireError.unreachable {}
        _ = try await long
    }

    func testBreakEndsACommand() async throws {
        try start()
        let job = try await running("sleep 60")
        try await client.breakCommand()
        let out = try await wait(for: job)
        XCTAssertEqual(out, "*** Break\n")
    }

    func testAbandonFreesTheShell() async throws {
        try start()
        _ = try await running("stubborn 60")
        try await client.breakCommand()
        guard case .blocked(let job) = try await client.execFollowing("Echo") else { return XCTFail() }
        XCTAssertEqual(job.command, "stubborn 60")
        try await client.abandonCommand()
        guard case .finished = try await client.execFollowing("Echo") else { return XCTFail("shell still blocked") }
    }

    func testReboot() async throws {
        try start()
        try await client.reboot()
        XCTAssertEqual(agent.lines.last?.first, "2")                // 24 = 0x18
        XCTAssertEqual(agent.lines.last?.trimmingCharacters(in: .whitespaces), "24")
    }

    func testLeases() async throws {
        try start()
        let l = try await client.leases()
        XCTAssertEqual(l, LeaseStatus(paused: false, holder: "raytracer-1", secondsLeft: 240, note: "Test", queued: 2, waiting: ["a"]))
        XCTAssertTrue(l.blocksUs)
        XCTAssertFalse(LeaseStatus.parse("paused=0\nholder=\nqueue=0\n").blocksUs)
        XCTAssertTrue(LeaseStatus.parse("paused=1\nholder=\n").blocksUs)
    }

    private let big = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
    private func uploaded(_ name: String) throws -> Data { try Data(contentsOf: agent.dir.appendingPathComponent(name)) }

    func testLargeUploadGoesInCheckedPieces() async throws {
        try start()
        try await client.sendFile("RAM:groß", big)
        XCTAssertEqual(try uploaded("groß"), big)
        XCTAssertEqual(agent.frames("25").count, 4)                 // probe + 3 pieces
        XCTAssertEqual(agent.frames("4").count, 0)
    }

    func testDroppedPieceIsSentAgain() async throws {
        try start()
        _ = try await client.exec("next flaky")
        try await client.sendFile("RAM:flaky", big)
        XCTAssertEqual(try uploaded("flaky"), big)
    }

    func testDamagedPieceIsReported() async throws {
        try start()
        _ = try await client.exec("next damaged")
        do { try await client.sendFile("RAM:damaged", big); XCTFail("accepted a wrong checksum") }
        catch AmigaWireError.refused {}
    }

    private func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: agent.dir.path).filter { $0.hasSuffix(".part") }
    }

    func testThePiecesAreCollectedUnderAShortNameNextToTheTarget() {
        XCTAssertEqual(AmigaClient.partName(for: "Work:Spiele/Ein sehr langer Name.lha", tag: 0x1a2b),
                       "Work:Spiele/amifleet-1a2b.part")
        XCTAssertEqual(AmigaClient.partName(for: "RAM:x", tag: 7), "RAM:amifleet-0007.part")
        XCTAssertLessThanOrEqual("amifleet-0007.part".count, UploadPlan.classicLimit)
        // A name Delete would read as a pattern is written in place.
        XCTAssertNil(AmigaClient.partName(for: "Work:was?.lha"))
        XCTAssertNil(AmigaClient.partName(for: "Work:"))
    }

    func testABrokenUploadLeavesTheOldFileAlone() async throws {
        try start()
        let old = Data("the old one".utf8)
        try await client.putFile("RAM:wichtig", old)
        _ = try await client.exec("next damaged")
        do { try await client.sendFile("RAM:wichtig", big); XCTFail("accepted a wrong checksum") }
        catch AmigaWireError.refused {}
        XCTAssertEqual(try uploaded("wichtig"), old)
        for _ in 0..<100 where try !leftovers().isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(try leftovers(), [])                         // the helper file was removed
    }

    func testAnUploadReplacesWhatWasThere() async throws {
        try start()
        try await client.putFile("RAM:ersetzt", Data("the old one".utf8))
        try await client.sendFile("RAM:ersetzt", big)
        XCTAssertEqual(try uploaded("ersetzt"), big)
        XCTAssertEqual(try leftovers(), [])
    }

    func testAFileThatMayNotBeDeletedIsKeptAndSaidSo() async throws {
        try start()
        let old = Data("the old one".utf8)
        try await client.putFile("RAM:fest", old)
        _ = try await client.exec("Protect \"RAM:fest\" rwe")
        do { try await client.sendFile("RAM:fest", big); XCTFail("replaced a protected file") }
        catch AmigaWireError.refused(let why) { XCTAssertTrue(why.contains("protected"), why) }
        XCTAssertEqual(try uploaded("fest"), old)
    }

    func testANameWithAPatternIsStillUploadedInPlace() async throws {
        try start()
        try await client.sendFile("RAM:was#1", big)
        XCTAssertEqual(try uploaded("was#1"), big)
        XCTAssertEqual(agent.frames("2").count, 0)                  // no Delete, no Rename
    }

    func testOldAgentStillGetsTheOldUpload() async throws {
        try start("old")
        try await client.sendFile("RAM:alt", big)
        XCTAssertEqual(try uploaded("alt"), big)
        XCTAssertEqual(agent.frames("4").count, 1)
    }

    func testAdler32() {
        XCTAssertEqual(AmigaClient.adler32(Data("Wikipedia".utf8)), 0x11E6_0398)
        XCTAssertEqual(AmigaClient.adler32(Data()), 1)
    }

    func testHAMScreenshot() async throws {
        try start()
        let shot = try await client.screenshot()
        // colour 1; red := F; green := A; blue := 5 … control 01 blue, 10 red, 11 green
        XCTAssertEqual(shot.rgba, [0x10, 0x20, 0x30, 255,  0xFF, 0x20, 0x30, 255,
                                   0xFF, 0xAA, 0x30, 255,  0xFF, 0xAA, 0x55, 255])
    }

    func testPixelModes() {
        func rgb(_ px: [UInt8], _ pal: [[UInt8]], _ flags: UInt8) -> [[UInt8]] {
            let out = px.withUnsafeBufferPointer { AmigaPixels.rgba($0, palette: pal, width: 2, flags: flags) }
            return stride(from: 0, to: out.count, by: 4).map { Array(out[$0..<($0 + 3)]) }
        }
        let pal: [[UInt8]] = [[0, 0, 0], [16, 32, 48]] + Array(repeating: [0, 0, 0], count: 30)
        XCTAssertEqual(rgb([1, 33], pal, AmigaPixels.ehb), [[16, 32, 48], [8, 16, 24]])
        XCTAssertEqual(rgb([1, 0xE1], pal, 0), [[16, 32, 48], [16, 32, 48]])         // noisy high bits
        // HAM8: a new line starts from colour 0 again.
        let deep = pal + Array(repeating: [0, 0, 0], count: 224)
        XCTAssertEqual(rgb([1, 0x80 | 63, 0x40 | 1, 0], deep, AmigaPixels.ham),
                       [[16, 32, 48], [252, 32, 48], [0, 0, 4], [0, 0, 0]])
    }

    func testVersions() {
        XCTAssertEqual(AgentVersion(banner: "amiagent 0.17.1"), AgentVersion(0, 17))
        XCTAssertTrue(AgentVersion(0, 9) < .reboot)
        XCTAssertTrue(AgentVersion(1, 0) > .leases)
        XCTAssertNil(AgentVersion(banner: "—"))
    }
}
