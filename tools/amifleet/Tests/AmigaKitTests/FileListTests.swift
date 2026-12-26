import XCTest
@testable import AmigaKit

final class FileListTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }
    override func tearDown() { if agent != nil { agent.stop(); client.forgetCertificate(); agent = nil } }

    private func entry(_ name: String, _ size: Int = 0, dir: Bool = false, _ date: String = "") -> AmigaDirEntry {
        AmigaDirEntry(isDir: dir, isLink: false, size: size, protection: "----rwed", date: date, name: name)
    }

    func testSorting() {
        let list = [entry("b10", 5, "02-Jan-99 10:00:00"), entry("Zebra", dir: true), entry("b9", 900, "25-Dec-26 21:04:11"),
                    entry("alpha", dir: true), entry("A", 5, "01-Mär-25 00:00:00")]
        var sort = FileSort()
        XCTAssertEqual(sort.sorted(list).map(\.name), ["alpha", "Zebra", "A", "b9", "b10"])     // drawers first, 9 before 10
        sort.pick(.name)
        XCTAssertEqual(sort.sorted(list).map(\.name), ["Zebra", "alpha", "b10", "b9", "A"])
        sort.pick(.size)                                                                        // largest first
        XCTAssertEqual(sort, FileSort(key: .size, ascending: false))
        XCTAssertEqual(sort.sorted(list).map(\.name), ["alpha", "Zebra", "b9", "A", "b10"])
        sort.pick(.date)                                                                        // newest first
        XCTAssertEqual(sort.sorted(list).suffix(3).map(\.name), ["b9", "A", "b10"])
        sort.pick(.date)
        XCTAssertEqual(sort.sorted(list).suffix(3).map(\.name), ["b10", "A", "b9"])
    }

    func testTheAmigasDateIsRead() {
        func ymd(_ s: String) -> [Int]? {
            guard let d = entry("x", 0, s).when else { return nil }
            var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(secondsFromGMT: 0)!
            let c = cal.dateComponents([.year, .month, .day, .hour, .second], from: d)
            return [c.year!, c.month!, c.day!, c.hour!, c.second!]
        }
        XCTAssertEqual(ymd("25-Dec-26 21:04:11"), [2026, 12, 25, 21, 11])
        XCTAssertEqual(ymd("01-Jan-99 00:00:00"), [1999, 1, 1, 0, 0])
        XCTAssertEqual(ymd("03-Okt-78 09:00:05"), [1978, 10, 3, 9, 5])
        XCTAssertNil(ymd("Today 10:00:00"))
        XCTAssertNil(ymd(""))
    }

    func testSelectingLikeAMacList() {
        let order = ["a", "b", "c", "d", "e"]
        var s = FileSelection()
        s.click("b", in: order)
        XCTAssertEqual(s.names, ["b"])
        s.click("d", shift: true, in: order)
        XCTAssertEqual(s.names, ["b", "c", "d"])
        s.click("a", shift: true, in: order)                        // the range turns round the anchor
        XCTAssertEqual(s.names, ["a", "b"])
        s.click("e", command: true, in: order)
        XCTAssertEqual(s.names, ["a", "b", "e"])
        s.click("a", command: true, in: order)
        XCTAssertEqual(s.names, ["b", "e"])
        s.click("c", in: order)
        s.move(1, in: order)
        XCTAssertEqual(s.names, ["d"])
        s.move(1, shift: true, in: order); s.move(1, shift: true, in: order)     // stops at the end
        XCTAssertEqual(s.names, ["d", "e"])
        s.move(-1, in: order)
        XCTAssertEqual(s.names, ["d"])
        s.all(in: order)
        XCTAssertEqual(s.names.count, 5)
        s.keep(only: ["a", "c"])                                    // the drawer was read again
        XCTAssertEqual(s.names, ["a", "c"])
        s.clear()
        s.move(-1, in: order)                                       // nothing selected: the last row
        XCTAssertEqual(s.names, ["e"])
        XCTAssertEqual(s.entries(of: order.map { entry($0) }).map(\.name), ["e"])
    }

    func testRenameAndMakeDirNameOneThingOnly() throws {
        XCTAssertEqual(try AmigaClient.renameCommand("Work:Tools/alt", to: " neu.txt "), "Rename \"Work:Tools/alt\" \"Work:Tools/neu.txt\"")
        XCTAssertEqual(try AmigaClient.renameCommand("RAM:alt", to: "Größe"), "Rename \"RAM:alt\" \"RAM:Größe\"")
        XCTAssertEqual(try AmigaClient.makeDirCommand(in: "Work:Tools", "Neu"), "MakeDir \"Work:Tools/Neu\"")
        XCTAssertEqual(try AmigaClient.makeDirCommand(in: "RAM:", "Neu"), "MakeDir \"RAM:Neu\"")
        for bad in ["", "  ", "a/b", "a:b", "was?", "x#1", "say \"hi\"", "a*", "tab\there", "日本"] {
            XCTAssertThrowsError(try AmigaClient.renameCommand("RAM:alt", to: bad), bad)
            XCTAssertThrowsError(try AmigaClient.makeDirCommand(in: "RAM:", bad), bad)
        }
        XCTAssertThrowsError(try AmigaClient.renameCommand("RAM:alt", to: "alt"))        // no change
        XCTAssertThrowsError(try AmigaClient.renameCommand("RAM:was#1", to: "neu"))      // a source Delete would misread
        XCTAssertThrowsError(try AmigaClient.renameCommand("RAM:", to: "neu"))           // a volume
        XCTAssertThrowsError(try AmigaClient.makeDirCommand(in: "", "x"))
    }

    func testRenameAndMakeDirOnTheAgent() async throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        try await client.putFile("RAM:alt", Data("x".utf8))
        try await client.putFile("RAM:besetzt", Data("y".utf8))
        try await client.rename("RAM:alt", to: "neu")
        try await client.makeDir(in: "RAM:", "Ordner")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: agent.dir.path))
        XCTAssertTrue(names.isSuperset(of: ["neu", "besetzt", "Ordner"]))
        XCTAssertFalse(names.contains("alt"))
        do { try await client.rename("RAM:neu", to: "besetzt"); XCTFail("renamed onto another file") }
        catch AmigaWireError.refused(let why) { XCTAssertTrue(why.contains("exists"), why) }
        do { try await client.makeDir(in: "RAM:", "Ordner"); XCTFail("made it twice") }
        catch AmigaWireError.refused {}
    }
}

final class ConsoleTextTests: XCTestCase {
    func testCodesGoAndCursorMovesAreCarriedOut() {
        let csi = "\u{9B}", esc = "\u{1B}["
        XCTAssertEqual(AmigaText.console("plain\ntext\tx"), "plain\ntext\tx")
        XCTAssertEqual(AmigaText.console("\(esc)1mbold\(esc)0m and \(csi)33mcolour\(csi)31;40m"), "bold and colour")
        XCTAssertEqual(AmigaText.console("\(csi)0 pcursor off"), "cursor off")
        // A progress line as an archiver writes it: the count is written over.
        let progress = " Testing: (       0/    5943)  README.txt\(csi)K\r\(csi)11C    2048\r\(csi)11C    5943\r\(csi)27m\n7 files tested, all files OK.\(csi)K\n"
        XCTAssertEqual(AmigaText.console(progress), " Testing: (    5943/    5943)  README.txt\n7 files tested, all files OK.\n")
        XCTAssertEqual(AmigaText.console("abcdef\r\(csi)2CX"), "abXdef")
        XCTAssertEqual(AmigaText.console("abcdef\r\(csi)3C\(csi)K"), "abc")
        XCTAssertEqual(AmigaText.console("abc\u{8}\u{8}X"), "aXc")
        XCTAssertEqual(AmigaText.console("ab\(csi)3Dc"), "cb")                 // not left of the margin
        XCTAssertEqual(AmigaText.console("Größe \u{7}\u{0}ok\(esc)"), "Größe ok")  // bell, NUL, a cut-off code
        XCTAssertEqual(AmigaText.console("a\(esc)cb"), "ab")
        XCTAssertEqual(AmigaText.console("trailing   \nx"), "trailing\nx")
        XCTAssertEqual(AmigaText.console(""), "")
    }
}

final class ClipboardTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent!
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port) }
    override func tearDown() { if agent != nil { agent.stop(); client.forgetCertificate(); agent = nil } }

    func testMacTextBecomesWhatTheAmigaCanShow() throws {
        XCTAssertEqual(try ClipText.forAmiga("Größe\r\nzwei\rdrei"), Data([0x47, 0x72, 0xF6, 0xDF, 0x65, 10]) + Data("zwei\ndrei".utf8))
        XCTAssertEqual(try ClipText.forAmiga("„so“ – ‚so‘ … a\u{00A0}b\0"), Data("\"so\" - 'so' ... a b".utf8))
        XCTAssertEqual(try ClipText.forAmiga("u\u{308}"), Data([0xFC]))                  // a decomposed ü
        XCTAssertThrowsError(try ClipText.forAmiga(""))
        XCTAssertThrowsError(try ClipText.forAmiga("\0"))
        XCTAssertThrowsError(try ClipText.forAmiga("日本"))
        XCTAssertNoThrow(try ClipText.forAmiga(String(repeating: "x", count: ClipText.limit)))
        XCTAssertThrowsError(try ClipText.forAmiga(String(repeating: "x", count: ClipText.limit + 1)))
    }

    func testRightAmigaIsAKeyWithItsQualifier() {
        let paste = InputEvent.rightAmiga("v")
        XCTAssertEqual(paste, [.chord(0x34, true, 0x0080), .chord(0x34, false, 0x0080)])
        XCTAssertEqual(paste.map(\.bytes), [[3, 0x34, 1, 0, 0x80], [3, 0x34, 0, 0, 0x80]])
        XCTAssertEqual(InputEvent.rightAmiga("c").first, .chord(0x33, true, 0x0080))
        XCTAssertEqual(InputEvent.rightAmiga("q"), [])
    }

    func testAmigaTextLosesItsControlCodes() {
        XCTAssertEqual(ClipText.fromAmiga(Data([0x47, 0x72, 0xF6, 0xDF, 0x65, 10, 9, 0x9B, 0x31, 0x6D, 7, 13, 0x78])), "Größe\n\t1mx")
        XCTAssertEqual(ClipText.fromAmiga(Data()), "")
    }

    func testThereAndBackOnTheAgent() async throws {
        port = UInt16.random(in: 20000...48000)
        agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        let empty = try await client.clipboardText()
        XCTAssertEqual(empty, "")
        try await client.setClipboard("Größe 12\r\nzweite Zeile")
        let back = try await client.clipboardText()
        XCTAssertEqual(back, "Größe 12\nzweite Zeile")
        do { try await client.setClipboard("日本"); XCTFail("sent what the Amiga cannot show") }
        catch AmigaWireError.unencodable {}
        let still = try await client.clipboardText()
        XCTAssertEqual(still, "Größe 12\nzweite Zeile")
        XCTAssertTrue(AgentVersion(banner: "amiagent 0.20.0")! >= .clipboard)
        XCTAssertFalse(AgentVersion(banner: "amiagent 0.19.0")! >= .clipboard)
    }
}
