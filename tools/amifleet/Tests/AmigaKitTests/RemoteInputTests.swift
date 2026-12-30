import XCTest
@testable import AmigaKit

final class RemoteInputTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }

    private func start() throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
    }
    override func tearDown() { if agent != nil { agent.stop(); client.forgetCertificate(); agent = nil } }

    // ---- gestures --------------------------------------------------------

    func testABlockedInputIsToldFromOtherTrouble() {
        // The agent's own words, as PROTOCOL.md has them.
        XCTAssertEqual(InputTrouble(text: "input.device does not answer: the Amiga's input is blocked"), .blocked)
        XCTAssertEqual(InputTrouble(AmigaWireError.refused("input.device does not answer: the Amiga's input is blocked")), .blocked)
        XCTAssertEqual(InputTrouble(text: "cannot open input.device"), .other("cannot open input.device"))
    }

    func testBytesMatchTheProtocol() {
        XCTAssertEqual(InputEvent.move(640, 5).bytes, [1, 2, 128, 0, 5])
        XCTAssertEqual(InputEvent.rmove(-320, 1).bytes, [6, 0xFE, 0xC0, 0, 1])
        XCTAssertEqual(InputEvent.button(1, false).bytes, [2, 1, 0])
        XCTAssertEqual(InputEvent.key(0x44, true).bytes, [3, 0x44, 1, 0, 0])
        XCTAssertEqual(InputEvent.wait(300).bytes, [9, 1, 44])
        XCTAssertEqual(InputEvent.home.bytes, [7])
    }

    func testOrdinaryMouse() {
        var m = MouseDriver()
        XCTAssertEqual(m.click(5, 6, button: 0, count: 1),
                       [.move(5, 6), .wait(2), .button(0, true), .wait(2), .button(0, false)])
        XCTAssertEqual(m.press(1, 2, button: 1), [.move(1, 2), .wait(2), .button(1, true), .wait(2)])
        XCTAssertEqual(m.press(1, 2, button: 0), [])
        XCTAssertEqual(m.drag(1, 2), [])
        XCTAssertEqual(m.drag(9, 9), [.move(9, 9)])
        XCTAssertEqual(m.release(10, 9), [.move(10, 9), .wait(2), .button(1, false)])
        XCTAssertFalse(m.holding)
        XCTAssertEqual(m.release(), [])
    }

    func testGameMouseMovesByDeltas() {
        var m = MouseDriver(); m.relative = true
        XCTAssertEqual(m.click(5, 6, button: 0, count: 1).prefix(3), [.home, .rmove(5, 6), .wait(4)])
        XCTAssertEqual(m.click(5, 6, button: 0, count: 2).first, .button(0, true))
        _ = m.press(100, 100, button: 0)
        m.relative = false                                          // switched in mid-drag
        XCTAssertEqual(m.drag(90, 105), [.rmove(-10, 5)])
        XCTAssertEqual(m.release(), [.wait(2), .button(0, false)])
    }

    @MainActor func testQueuedMovesCollapse() {
        XCTAssertEqual(InputQueue.join([.button(0, true), .move(1, 1)], [.move(2, 2)]), [.button(0, true), .move(2, 2)])
        XCTAssertEqual(InputQueue.join([.rmove(1, 1)], [.rmove(2, -3), .wait(2)]), [.rmove(3, -2), .wait(2)])
        XCTAssertEqual(InputQueue.join([.move(1, 1), .button(0, true)], [.move(2, 2)]).count, 3)
    }

    @MainActor func testQueueKeepsOrderAndEndsReleased() async throws {
        try start()
        let q = InputQueue(client: client)
        var m = MouseDriver()
        q.send(m.press(0, 0, button: 0))
        for i in 1...400 {
            q.send(m.drag(i, i))
            if i % 100 == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        }
        q.send(m.release(500, 200))
        q.type("Grö"); q.type("ße")
        q.send([.key(0x44, true), .key(0x44, false)])
        await q.finish()
        let sent = agent.frames("8").map { $0.dropFirst(2) }
        XCTAssertTrue(sent.first!.contains("020001090002"))         // press first
        XCTAssertLessThan(sent.count, 8)                            // 400 moves did not pile up
        XCTAssertTrue(sent[sent.count - 3].hasSuffix("0101f400c8090002020000"))   // 500,200, wait, up
        XCTAssertEqual(sent[sent.count - 2], "044772f6df65")        // "Größe", Latin-1
        XCTAssertTrue(sent.last!.hasSuffix("0344010000" + "0344000000"))
    }

    // ---- screens ---------------------------------------------------------

    func testScreensByIndex() async throws {
        try start()
        let list = try await client.screens()
        XCTAssertEqual(list.map(\.title), ["Spiel", "Workbench"])
        let front = try await client.regionHash(), back = try await client.regionHash(screen: 1)
        XCTAssertEqual([front, back], [0, 1])
        let shot = try await client.screenshot(screen: 1)
        XCTAssertEqual(Array(shot.rgba[4..<7]), [8, 16, 24])        // the double's EHB screen
    }

    func testScreenIsFoundAgain() {
        func s(_ i: Int, _ t: String) -> AmigaScreenInfo { .init(index: i, width: 640, height: 256, depth: 4, title: t) }
        XCTAssertEqual(s(1, "WB").find(in: [s(0, "WB"), s(1, "Spiel")])?.index, 0)
        XCTAssertEqual(s(2, "WB").find(in: [s(0, "WB"), s(1, "x"), s(3, "WB")])?.index, 3)
        XCTAssertNil(s(1, "WB").find(in: [s(0, "Spiel")]))
    }

    // ---- inspector -------------------------------------------------------

    func testGadgetAddressesAreUnambiguous() async throws {
        try start()
        let tree = FleetUITree.parse(try await client.uiTree())
        let a = tree.windows.map { $0.gadgets.map { tree.address(of: $0).map { "\($0.window)/\($0.gadget)" } } }
        // The last of the first window shares its id and label with the one before.
        XCTAssertEqual(a, [["0/OK", "0/2", "0/Name", "0/OK 2", "0/OK 3", nil], ["1/OK"]])
        XCTAssertEqual(tree.windows[0].gadgets.filter(\.isText).map(\.gadgetID), [2, 3])
    }

    func testSetText() async throws {
        try start()
        try await client.uiSetText(gadget: "2", window: "0", "für Größe")
        XCTAssertEqual(agent.frames("14"), ["14 settext\t0\t2\tfür Größe"])
        do { try await client.uiSetText(gadget: "2", window: "0", String(repeating: "x", count: 250)); XCTFail() }
        catch AmigaWireError.refused {}
        XCTAssertEqual(agent.frames("14").count, 1)
    }

    func testMenus() async throws {
        try start()
        let m = AmigaMenus.parse(try await client.menus())
        XCTAssertEqual(m.window, "Editor")
        XCTAssertEqual(m.menus.map(\.name), ["Projekt", "Extras"])
        let p = m.menus[0].items, e = m.menus[1].items
        XCTAssertEqual(p.map(\.text), ["Laden...", "", "Sichern"])
        XCTAssertEqual(p.map(\.key), ["O", nil, "S"])
        XCTAssertEqual(p.map(\.enabled), [true, true, false])
        XCTAssertEqual(e.map(\.id), ["1.0", "1.0.0", "1.0.1"])
        XCTAssertEqual(e.map(\.key), [nil, "\"", nil])
        XCTAssertEqual(e.map(\.text), ["Stil", "Zitat", "Ohne"])
        XCTAssertTrue(e[0].isSubmenu && e[1].checked && e[1].isSub && !e[2].checked)
        XCTAssertEqual(AmigaMenus.parse(""), AmigaMenus())
    }
}
