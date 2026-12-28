import XCTest
@testable import AmigaKit

/// The answers below were made by the agent's own code (agent/disco.h), built
/// for this Mac and for a 68020, for the question with the bytes 3, 20, 37 ...
final class DiscoveryTests: XCTestCase {
    private let nonce = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 * 17 + 3) })
    private let withToken = "414d494101011ea800000609031425364758697a8b9cadbecfe0f1022f1ad05adcc1d7a687f6c7855b0b4d0bb2572f2de8feaa96e1c9aba2c040db84302e32322e30616d69676131323030"
    private let withoutToken = "414d494101001ea800000609031425364758697a8b9cadbecfe0f102bda1a3c80f8c3dcce52d2484c442a4d165e4ab1a3b735db3a1ba738d5c7011be302e32322e30616d69676131323030"

    private func data(_ hex: String) -> Data {
        var out = Data(), it = hex.makeIterator()
        while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
        return out
    }

    func testAQuestionIsAsLongAsTheLongestAnswer() {
        let q = Discovery.question(nonce: nonce)
        XCTAssertEqual(q.count, 128)
        XCTAssertEqual(Array(q.prefix(8)), Array("AMIQ".utf8) + [1, 0, 0, 0])
        XCTAssertEqual(q.subdata(in: 8..<24), nonce)
        XCTAssertNotEqual(Discovery.nonce(), Discovery.nonce())
    }

    func testTheAgentsAnswerIsReadAndProvesItsToken() throws {
        let a = try XCTUnwrap(Discovery.answer(data(withToken), nonce: nonce, host: "10.0.0.5"))
        XCTAssertEqual(a.host, "10.0.0.5")
        XCTAssertEqual(a.port, 7848)
        XCTAssertNil(a.tlsPort)
        XCTAssertEqual(a.version, "0.22.0")
        XCTAssertEqual(a.name, "amiga1200")
        XCTAssertTrue(a.hasToken)
        XCTAssertTrue(a.proves(token: "geheim"))
        XCTAssertFalse(a.proves(token: "geheim2"))
        XCTAssertFalse(a.proves(token: ""))
    }

    func testAnAgentWithoutATokenProvesNothing() throws {
        let a = try XCTUnwrap(Discovery.answer(data(withoutToken), nonce: nonce, host: "10.0.0.5"))
        XCTAssertFalse(a.hasToken)
        XCTAssertFalse(a.proves(token: ""))
        XCTAssertFalse(a.proves(token: "geheim"))
    }

    func testAChangedAnswerProvesNothing() throws {
        var d = data(withToken)
        d[7] ^= 1                                   // another port
        let a = try XCTUnwrap(Discovery.answer(d, nonce: nonce, host: "10.0.0.5"))
        XCTAssertFalse(a.proves(token: "geheim"))
        var named = data(withToken)
        named[named.count - 1] ^= 1                 // another name
        XCTAssertFalse(try XCTUnwrap(Discovery.answer(named, nonce: nonce, host: "h")).proves(token: "geheim"))
    }

    func testWhatIsNotAnAnswerToThisQuestionIsDropped() {
        let d = data(withToken)
        var other = nonce; other[0] ^= 1
        XCTAssertNil(Discovery.answer(d, nonce: other, host: "h"))          // an old answer played again
        XCTAssertNil(Discovery.answer(d.dropLast(), nonce: nonce, host: "h"))
        XCTAssertNil(Discovery.answer(d + Data([0]), nonce: nonce, host: "h"))
        XCTAssertNil(Discovery.answer(Discovery.question(nonce: nonce), nonce: nonce, host: "h"))
        XCTAssertNil(Discovery.answer(Data(), nonce: nonce, host: "h"))
    }

    func testAnEntryFollowsOnlyTheOneAgentThatProvesItsToken() throws {
        let mine = try XCTUnwrap(Discovery.answer(data(withToken), nonce: nonce, host: "10.0.0.5"))
        var twin = mine; twin.host = "10.0.0.9"
        let open = try XCTUnwrap(Discovery.answer(data(withoutToken), nonce: nonce, host: "10.0.0.7"))

        XCTAssertEqual(Discovery.successor(token: "geheim", port: 7848, in: [open, mine])?.host, "10.0.0.5")
        XCTAssertEqual(Discovery.successor(token: "geheim", port: 7848, in: [mine, mine])?.host, "10.0.0.5")
        XCTAssertNil(Discovery.successor(token: "geheim", port: 7848, in: [mine, twin]), "two with one token")
        XCTAssertNil(Discovery.successor(token: "geheim", port: 7846, in: [mine]), "another port")
        XCTAssertNil(Discovery.successor(token: "other", port: 7848, in: [mine, open]))
        XCTAssertNil(Discovery.successor(token: "", port: 7848, in: [open]), "no token, no proof")
        XCTAssertNil(Discovery.successor(token: "geheim", port: 7848, in: []))
    }
}
