import XCTest
@testable import AmigaKit

final class AmigaLastTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }
    override func tearDown() { if agent != nil { agent.stop(); client.forgetCertificate(); agent = nil } }

    func testTheAgentsAnswerIsRead() async throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        let last = try await client.last()
        XCTAssertEqual(last.alert, 0x8100_000F)
        XCTAssertEqual(last.alertTask, 0x0021_A3C8)
        XCTAssertEqual(last.boot, 1_545_999_000)
        XCTAssertEqual(last.stateFile, "Work:amiagent.state")
        XCTAssertEqual(last.every, 60)
        XCTAssertEqual(last.previous.map(\.command), ["INFO", "PUTRANGE"])
        XCTAssertEqual(last.previous[1].fast, 900_000)
        XCTAssertEqual(last.previous[1].tasks, 33)
        XCTAssertTrue(last.crashed)
    }

    func testACrashIsARunThatEndedWithoutAWordOnAnotherBoot() {
        let line = "prev=t=1000 boot=500 chip=1 fast=2 largest=3 tasks=4 cmd=-\n"
        XCTAssertTrue(AmigaLast.parse("boot=900\n" + line).crashed)
        // The agent alone was started again: same boot, give or take the clocks.
        XCTAssertFalse(AmigaLast.parse("boot=503\n" + line).crashed)
        // It said goodbye, then the Amiga was restarted.
        let stopped = AmigaLast.parse("boot=900\n" + line + "prev=t=1010 boot=500 stop=1\n")
        XCTAssertFalse(stopped.crashed)
        XCTAssertEqual(stopped.states.count, 1)
        XCTAssertNil(stopped.states[0].command)
        // No states kept, no alert: nothing to tell.
        let nothing = AmigaLast.parse("now=5\nboot=0\nstate=off\n")
        XCTAssertFalse(nothing.crashed)
        XCTAssertNil(nothing.boot)
        XCTAssertNil(nothing.stateFile)
        XCTAssertNil(nothing.mark)
    }

    func testWhatWasSeenIsToldApartFromWhatIsNew() {
        let a = AmigaLast.parse("alert=8100000F\nboot=900\nprev=t=1000 boot=500\n")
        let b = AmigaLast.parse("alert=8100000F\nboot=2900\nprev=t=2000 boot=900\n")     // the same alert, a later crash
        XCTAssertEqual(a.mark, "8100000F/1000")
        XCTAssertNotEqual(a.mark, b.mark)
        XCTAssertEqual(AmigaLast.parse("alert=00000003\nstate=off\n").mark, "00000003/0")
        XCTAssertTrue(AmigaLast.parse("state_error=cannot write\n").stateFailed)
        XCTAssertNil(AmigaLast.parse("alert=zz\nprev=boot=3\n").alert)
    }

    func testAlertsInWords() {
        XCTAssertTrue(AmigaAlert.describe(0x8100_000F, in: .en).hasPrefix("exec.library: memory was freed at a bad address"))
        XCTAssertTrue(AmigaAlert.describe(0x8100_000F, in: .en).contains("could not go on"))
        XCTAssertTrue(AmigaAlert.describe(0x8000_0003, in: .en).contains("address error"))
        XCTAssertTrue(AmigaAlert.describe(0x0000_000B, in: .en).contains("line-F"))
        XCTAssertEqual(AmigaAlert.describe(0x0701_0000, in: .en), "dos.library: not enough memory (recoverable)")
        XCTAssertEqual(AmigaAlert.describe(0x8403_0000, in: .en), "intuition.library: could not open a library (the system could not go on)")
        XCTAssertTrue(AmigaAlert.describe(0x7F99_1234, in: .en).contains("not a number the system defines"))
    }

    func testTheAmigasClockIsShownAsItStands() {
        // 1 January 1978 plus one day and 3723 seconds.
        XCTAssertEqual(AmigaLast.clock(86400 + 3723, in: .en), "02/01/1978, 01:02:03")
        let report = AmigaLast.parse("alert=80000004\nboot=900\nprev=t=1000 boot=500 chip=1 fast=2 largest=3 tasks=4 cmd=EXEC\n")
            .report(machine: "A1200")
        XCTAssertTrue(report.contains("Alert 80000004: processor: illegal instruction"))
        XCTAssertTrue(report.contains("Before the crash:"))
        XCTAssertTrue(report.contains("chip 1, fast 2, largest 3, tasks 4, last EXEC"))
        XCTAssertTrue(AmigaAlert.describe(0x8000_0003, in: .de).contains("Adressfehler"))
    }
}
