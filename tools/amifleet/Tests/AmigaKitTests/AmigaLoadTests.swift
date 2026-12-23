import XCTest
@testable import AmigaKit

final class AmigaLoadTests: XCTestCase {
    func testFromTheAgent() async throws {
        let port = UInt16.random(in: 20000...48000)
        let client = AmigaClient(host: "127.0.0.1", port: port)
        let agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        defer { agent.stop(); client.forgetCertificate() }
        let load = try await client.load()
        XCTAssertEqual(load, AmigaLoad(uptime: 93784, percent: 37))
    }

    func testParse() {
        XCTAssertEqual(AmigaLoad.parse("uptime=5\n"), AmigaLoad(uptime: 5, percent: nil))      // the first answer
        XCTAssertEqual(AmigaLoad.parse("uptime=x\nload=140\nnew=1\n"), AmigaLoad())
        XCTAssertTrue(AgentVersion(banner: "amiagent 0.17.2")! < .load)
        XCTAssertTrue(AgentVersion(banner: "amiagent 0.18.0")! >= .load)
    }

    func testDuration() {
        XCTAssertEqual([59, 3599, 3600, 86399].map(AmigaLoad.duration), ["0 min", "59 min", "1 h 0 min", "23 h 59 min"])
        XCTAssertTrue(AmigaLoad.duration(93784).hasSuffix("2 h"))
    }

    func testHistory() {
        var h = LoadHistory()
        let t = Date()
        h.add(AmigaLoad(uptime: 100), at: t)
        h.add(AmigaLoad(uptime: 105, percent: 10), at: t + 5)
        h.add(AmigaLoad(uptime: 105, percent: 10), at: t + 5.5)         // the same measurement
        h.add(AmigaLoad(uptime: 110, percent: 20), at: t + 10)
        XCTAssertEqual(h.points.map(\.percent), [10, 20])
        h.add(AmigaLoad(uptime: 407, percent: 30), at: t + 307)
        XCTAssertEqual(h.points.map(\.percent), [20, 30])
        h.add(AmigaLoad(uptime: 3, percent: 90), at: t + 312)           // restarted
        XCTAssertEqual(h.points.map(\.percent), [90])
    }
}
