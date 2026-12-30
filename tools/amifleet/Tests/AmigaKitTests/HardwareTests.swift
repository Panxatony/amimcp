import XCTest
@testable import AmigaKit

final class HardwareTests: XCTestCase {
    func testOnlyAPlainNoCountsAsNoFPU() {
        XCTAssertTrue(AmigaHardware.lacksFPU(["fpu": "no"]))
        XCTAssertTrue(AmigaHardware.lacksFPU(["fpu": " No\r"]))
        XCTAssertFalse(AmigaHardware.lacksFPU(["fpu": "yes"]))
        // An older agent does not name it: nothing is known, nothing is warned of.
        XCTAssertFalse(AmigaHardware.lacksFPU(["cpu": "68020"]))
        XCTAssertFalse(AmigaHardware.lacksFPU(["fpu": ""]))
    }
}
