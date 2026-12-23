import XCTest
@testable import AmigaKit

/// A screen in memory with a clock that only runs while it answers.
private final class FakeScreen: @unchecked Sendable {
    var shot: RawShot
    var clock = 0.0, fetched = 0, hashes = 0
    var request = 0.03, hashRate = 2e6, fetchRate = 0.5e6      // seconds, bytes/s
    var afterHash: (() -> Void)?
    var longest = 0.0                                           // request
    /// Rows of a clock that ticks once a second.
    var ticking: Range<Int>?
    private var ticks = 0
    private func passed(_ seconds: Double) {
        clock += seconds
        longest = max(longest, seconds)
        if let ticking, Int(clock) > ticks { ticks = Int(clock); change(ticking) }
    }

    init(width: Int, height: Int, format: UInt8 = 1) {
        let n = width * height * (format == 1 ? 1 : 3)
        shot = RawShot(format: format, flags: 0, width: width, height: height,
                       palette: format == 1 ? (0..<48).map { UInt8($0 * 5) } : [],
                       pixels: (0..<n).map { UInt8(truncatingIfNeeded: ($0 / 7) & 15) })
    }
    func change(_ rows: Range<Int>) {
        for i in (rows.lowerBound * shot.rowBytes)..<(rows.upperBound * shot.rowBytes) { shot.pixels[i] ^= 5 }
    }
    func rows(_ r: Range<Int>?) throws -> Range<Int> {
        let r = r ?? 0..<shot.height
        guard r.lowerBound < shot.height else { throw AmigaWireError.refused("region starts outside the screen") }
        return r.clamped(to: 0..<shot.height)
    }
    func live() -> LiveScreen {
        LiveScreen(hash: { [self] _, r in
            let r = try rows(r), sum = shot.hash(r)
            passed(request + Double(r.count * shot.rowBytes) / hashRate)
            hashes += 1
            afterHash?()
            return sum
        }, shot: { [self] _, r in
            let r = try rows(r), n = shot.rowBytes
            fetched += r.count
            let part = RawShot(format: shot.format, flags: 0, width: shot.width, height: r.count, palette: shot.palette,
                               pixels: Array(shot.pixels[(r.lowerBound * n)..<(r.upperBound * n)]))
            passed(request + Double(r.count * n) / fetchRate)
            return part
        }, now: { [self] in clock })
    }
    /// Rows moved and seconds taken until the copy is right.
    func settle(_ live: LiveScreen, looks: Int = 6) async throws -> (rows: Int, seconds: Double) {
        let (f, c) = (fetched, clock)
        var last: AmigaScreenshot?
        for _ in 0..<looks {
            guard let u = try await live.look() else { break }
            last = u.image
        }
        let next = try await live.look()
        XCTAssertNil(next)
        if let last { XCTAssertEqual(last.rgba, shot.decoded().rgba) }
        return (fetched - f, clock - c)
    }
}

final class LiveScreenTests: XCTestCase {
    func testHashIsTheAgents() {
        let s = RawShot(format: 1, flags: 0, width: 3, height: 2, palette: [], pixels: Array("foobar".utf8))
        XCTAssertEqual(s.hash(0..<2), 0xBF9C_F968)                  // published FNV-1a test vector
        XCTAssertEqual(s.hash(1..<2, from: s.hash(0..<1)), 0xBF9C_F968)
    }

    func testAnUnchangedScreenCostsOneHash() async throws {
        let s = FakeScreen(width: 640, height: 256), live = s.live()
        _ = try await live.look()
        for _ in 0..<5 { let u = try await live.look(); XCTAssertNil(u) }
        XCTAssertEqual([s.fetched, s.hashes], [256, 5])
    }

    func testSmallChangesMoveFewRows() async throws {
        for format: UInt8 in [1, 2] {
            let s = FakeScreen(width: 160, height: 512, format: format), live = s.live()
            s.request = 0.001
            _ = try await s.settle(live)
            for rows in [100..<108, 0..<8, 504..<512, 252..<260] {      // ends, and across the middle
                s.change(rows)
                let moved = try await s.settle(live).rows
                XCTAssertLessThan(moved, 100, "\(rows), format \(format)")
            }
            s.change(252..<260)                                         // the same place again
            let again = try await s.settle(live).rows
            XCTAssertEqual(again, 8)
            s.change(10..<18); s.change(252..<260)                      // clock and typing at once
            let both = try await s.settle(live).rows
            XCTAssertLessThan(both, 60)
        }
    }

    func testFetchesEverythingWhenAskingDoesNotPay() async throws {
        let s = FakeScreen(width: 640, height: 256)
        (s.hashRate, s.fetchRate) = (0.9e6, 5e6)                        // slow CPU, quick network
        let live = s.live()
        _ = try await s.settle(live)
        s.change(100..<108)
        let hashes = s.hashes
        _ = try await live.look()
        XCTAssertEqual([s.fetched, s.hashes - hashes], [512, 2])        // one of them the probe
        s.change(100..<108)                                             // but the place is known now
        _ = try await live.look()
        XCTAssertEqual(s.fetched, 520)
    }

    func testAGlanceAfterTypingAsksOnce() async throws {
        let s = FakeScreen(width: 640, height: 256), live = s.live()
        var u = try await live.glance()
        XCTAssertNil(u)                                                 // nothing known yet
        _ = try await s.settle(live)
        s.change(100..<108); _ = try await s.settle(live)
        let (hashes, clock) = (s.hashes, s.clock)
        s.change(108..<116)                                             // the line below
        u = try await live.glance()
        XCTAssertEqual(u?.rows, 28)
        XCTAssertEqual(u?.image.rgba, s.shot.decoded().rgba)
        XCTAssertEqual(s.hashes, hashes)
        XCTAssertLessThan(s.clock - clock, 0.1)
        u = try await live.glance()
        XCTAssertNil(u)
        s.change(10..<20); s.change(110..<112)                          // the rest is found later
        _ = try await live.glance()
        _ = try await s.settle(live)
    }

    /// 640x512 on a 68020, where HASH takes over a second, with a clock running.
    func testASlowScreenIsReadInStrips() async throws {
        let s = FakeScreen(width: 640, height: 512), live = s.live()
        (s.request, s.hashRate, s.fetchRate) = (0.02, 285_000, 200_000)
        s.ticking = 20..<26
        for _ in 0..<60 { _ = try await live.look() }                   // it never matches as a whole
        s.longest = 0
        s.change(420..<428)                                             // the first letter: found on a round
        var start = s.clock
        func right(_ u: LiveScreen.Update?, _ row: Int) -> Bool {
            let n = 640 * 4
            return u.map { $0.image.rgba[(row * n)..<((row + 1) * n)] == s.shot.decoded().rgba[(row * n)..<((row + 1) * n)] } ?? false
        }
        var found = false
        for _ in 0..<40 where !found { found = right(try await live.look(typing: true), 424) }
        XCTAssertTrue(found)
        XCTAssertLessThan(s.clock - start, 2.2)
        for _ in 0..<5 {
            for _ in 0..<4 { _ = try await live.look(typing: true) }    // the clock goes on meanwhile
            s.change(420..<428)
            start = s.clock
            let u = try await live.glance()
            XCTAssertTrue(right(u, 424))
            XCTAssertLessThan(s.clock - start, 0.3)
        }
        XCTAssertLessThan(s.longest, 0.3)                               // what a key may have to wait
        s.ticking = nil
        for _ in 0..<40 { _ = try await live.look() }
        s.change(500..<512)
        var last: LiveScreen.Update?
        for _ in 0..<40 { if let u = try await live.look() { last = u } }
        XCTAssertEqual(last?.image.rgba, s.shot.decoded().rgba)
    }

    func testAnotherScreenInFront() async throws {
        let s = FakeScreen(width: 640, height: 256), live = s.live()
        _ = try await s.settle(live)
        s.change(200..<210); _ = try await s.settle(live)
        s.shot = FakeScreen(width: 320, height: 150, format: 2).shot    // smaller: old rows are outside
        _ = try await s.settle(live)
        s.shot = FakeScreen(width: 320, height: 200, format: 2).shot    // only taller
        _ = try await s.settle(live)
    }

    func testAScreenThatNeverRests() async throws {
        let s = FakeScreen(width: 640, height: 256), live = s.live()
        _ = try await s.settle(live)
        var row = 0
        s.afterHash = { row = (row + 31) % 250; s.change(row..<(row + 3)) }
        for _ in 0..<40 { _ = try await live.look() }
        s.afterHash = nil
        _ = try await s.settle(live)                                    // right again once it does
    }

    func testAnAgentWithAnotherChecksum() async throws {
        let s = FakeScreen(width: 64, height: 32)
        let live = LiveScreen(hash: { _, _ in ~s.shot.hash(0..<32) },
                              shot: { _, _ in s.fetched += 32; return s.shot }, now: { 0 })
        for _ in 0..<5 { _ = try await live.look() }
        XCTAssertLessThanOrEqual(s.fetched, 64)                         // no endless fetching
        s.change(3..<4)
        let u = try await live.look()
        XCTAssertEqual(u?.image.rgba, s.shot.decoded().rgba)
    }

    /// Over the wire: the agent double shows the file "screen", 64 pixels wide.
    func testAgainstAnAgent() async throws {
        let port = UInt16.random(in: 20000...39999)
        let agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        defer { agent.stop(); AmigaClient(host: "127.0.0.1", port: port).forgetCertificate() }
        let file = agent.dir.appendingPathComponent("screen")
        var screen = Data((0..<(64 * 100)).map { UInt8($0 / 64 % 4) })
        try screen.write(to: file)
        let live = LiveScreen(client: AmigaClient(host: "127.0.0.1", port: port, token: ""))
        let first = try await live.look()
        XCTAssertEqual(first?.rows, 100)
        let same = try await live.look()
        XCTAssertNil(same)
        for value: UInt8 in [1, 2] {
            screen[64 * 40 + 5] = value + 1; screen[64 * 44] = value + 1
            try screen.write(to: file)
            var image: AmigaScreenshot?, rows = 0
            while let u = try await live.look() { image = u.image; rows = u.rows }
            XCTAssertEqual(image?.rgba[(64 * 40 + 5) * 4], (value + 1) * 80)
            if value == 2 { XCTAssertEqual(rows, 5) }               // the second time it knows where
        }
    }
}
