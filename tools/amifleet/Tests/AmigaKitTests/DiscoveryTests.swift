import XCTest
@testable import AmigaKit

/// The answers below were made by the agent's own code (agent/disco.h), built
/// for this Mac and for a 68020, for the question with the bytes 3, 20, 37 ...
/// and an agent whose own address is 10.0.0.5.
final class DiscoveryTests: XCTestCase {
    private let nonce = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 * 17 + 3) })
    private let withToken = "414d494102011ea800000609031425364758697a8b9cadbecfe0f1020a00000541d46cf9eb84752c1ed7c3d888a6157bf251411fe57d231f7ee76c4652ff48f0302e32322e30616d69676131323030"
    private let withoutToken = "414d494102001ea800000609031425364758697a8b9cadbecfe0f1020a0000053f415b0b0a222294294d792fed2c5cf3c589981deb811e5ceea825e0cbcbc9c8302e32322e30616d69676131323030"

    private func data(_ hex: String) -> Data {
        var out = Data(), it = hex.makeIterator()
        while let a = it.next(), let b = it.next() { out.append(UInt8(String([a, b]), radix: 16)!) }
        return out
    }

    func testAQuestionIsAsLongAsTheLongestAnswer() {
        let q = Discovery.question(nonce: nonce)
        XCTAssertEqual(q.count, 128)
        XCTAssertEqual(Array(q.prefix(8)), Array("AMIQ".utf8) + [2, 0, 0, 0])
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
        XCTAssertFalse(try XCTUnwrap(Discovery.answer(named, nonce: nonce, host: "10.0.0.5")).proves(token: "geheim"))
    }

    func testAnAnswerHandedOnFromAnotherAddressIsDropped() {
        // The real agent's answer, word for word, but arriving from somebody
        // who passed the question on and wants to be taken for the agent.
        XCTAssertNil(Discovery.answer(data(withToken), nonce: nonce, host: "10.0.0.66"))
        XCTAssertNil(Discovery.answer(data(withToken), nonce: nonce, host: "not an address"))
        // Writing his own address into it does not help: the signature covers it.
        var forged = data(withToken)
        forged[31] = 66
        XCTAssertEqual(Discovery.answer(forged, nonce: nonce, host: "10.0.0.66")?.proves(token: "geheim"), false)
        // An agent that could not tell its address is taken by nobody.
        var blank = data(withToken)
        blank.replaceSubrange(28..<32, with: [0, 0, 0, 0])
        XCTAssertNil(Discovery.answer(blank, nonce: nonce, host: "10.0.0.5"))
    }

    func testWhatIsNotAnAnswerToThisQuestionIsDropped() {
        let d = data(withToken)
        var other = nonce; other[0] ^= 1
        XCTAssertNil(Discovery.answer(d, nonce: other, host: "10.0.0.5"))          // an old answer played again
        XCTAssertNil(Discovery.answer(d.dropLast(), nonce: nonce, host: "10.0.0.5"))
        XCTAssertNil(Discovery.answer(d + Data([0]), nonce: nonce, host: "10.0.0.5"))
        XCTAssertNil(Discovery.answer(Discovery.question(nonce: nonce), nonce: nonce, host: "10.0.0.5"))
        XCTAssertNil(Discovery.answer(Data(), nonce: nonce, host: "10.0.0.5"))
    }

    func testAnEntryFollowsOnlyTheOneAgentThatProvesItsToken() throws {
        let mine = try XCTUnwrap(Discovery.answer(data(withToken), nonce: nonce, host: "10.0.0.5"))
        var twin = mine; twin.host = "10.0.0.9"
        var open = try XCTUnwrap(Discovery.answer(data(withoutToken), nonce: nonce, host: "10.0.0.5")); open.host = "10.0.0.7"

        XCTAssertEqual(Discovery.successor(token: "geheim", port: 7848, in: [open, mine])?.host, "10.0.0.5")
        XCTAssertEqual(Discovery.successor(token: "geheim", port: 7848, in: [mine, mine])?.host, "10.0.0.5")
        XCTAssertNil(Discovery.successor(token: "geheim", port: 7848, in: [mine, twin]), "two with one token")
        XCTAssertNil(Discovery.successor(token: "geheim", port: 7846, in: [mine]), "another port")
        XCTAssertNil(Discovery.successor(token: "other", port: 7848, in: [mine, open]))
        XCTAssertNil(Discovery.successor(token: "", port: 7848, in: [open]), "no token, no proof")
        XCTAssertNil(Discovery.successor(token: "geheim", port: 7848, in: []))
    }
}
