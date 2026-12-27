import XCTest
@testable import AmigaKit

final class OutageTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 2_000_000)
    private func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

    func testAShortGapIsNotAnOutage() {
        var w = OutageWatch()
        XCTAssertNil(w.note(online: true, at: at(0)))
        XCTAssertNil(w.note(online: false, at: at(5)))
        XCTAssertNil(w.note(online: false, at: at(10)))
        XCTAssertNil(w.note(online: false, at: at(25)))
        XCTAssertNil(w.note(online: true, at: at(30)))             // back before it was called down: nothing
        XCTAssertNil(w.note(online: false, at: at(35)))            // the count starts again
        XCTAssertNil(w.note(online: false, at: at(60)))
    }

    func testDownIsSaidOnceAndThenBack() {
        var w = OutageWatch()
        XCTAssertNil(w.note(online: true, at: at(0)))
        XCTAssertNil(w.note(online: false, at: at(5)))
        XCTAssertNil(w.note(online: false, at: at(30)))            // 25 s of silence
        XCTAssertEqual(w.note(online: false, at: at(36)), .down(since: at(5)))
        XCTAssertNil(w.note(online: false, at: at(41)))
        XCTAssertNil(w.note(online: false, at: at(4000)))
        XCTAssertEqual(w.note(online: true, at: at(4005)), .back(after: 4000))
        XCTAssertNil(w.note(online: true, at: at(4010)))
        XCTAssertNil(w.note(online: false, at: at(4015)))
        XCTAssertEqual(w.note(online: false, at: at(4050)), .down(since: at(4015)))   // and again
    }

    func testAMachineNeverSeenOnIsNotCalledDown() {
        var w = OutageWatch()
        XCTAssertNil(w.note(online: false, at: at(0)))
        XCTAssertNil(w.note(online: false, at: at(500)))
        XCTAssertNil(w.note(online: true, at: at(505)))            // and coming on first is not "back"
        XCTAssertNil(w.note(online: false, at: at(510)))
        XCTAssertEqual(w.note(online: false, at: at(545)), .down(since: at(510)))
    }

    func testAClockSetBackStartsTheCountAgain() {
        var w = OutageWatch()
        _ = w.note(online: true, at: at(100))
        XCTAssertNil(w.note(online: false, at: at(105)))
        XCTAssertNil(w.note(online: false, at: at(50)))
        XCTAssertNil(w.note(online: false, at: at(70)))
        XCTAssertEqual(w.note(online: false, at: at(81)), .down(since: at(50)))
    }

    func testWords() {
        XCTAssertEqual(OutageWatch.words(1, .en), "1 second")
        XCTAssertEqual(OutageWatch.words(42, .en), "42 seconds")
        XCTAssertEqual(OutageWatch.words(200, .en), "3 minutes")
        XCTAssertEqual(OutageWatch.words(7200, .en), "2 hours")
        XCTAssertEqual(OutageWatch.words(1, .de), "1 Sekunde")
        XCTAssertEqual(OutageWatch.words(200, .de), "3 Minuten")
    }
}
