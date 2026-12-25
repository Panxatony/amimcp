import XCTest
@testable import AmigaKit

final class UploadPlanTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func file(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }
    private func entry(_ name: String, dir: Bool = false) -> AmigaDirEntry {
        AmigaDirEntry(isDir: dir, isLink: false, size: 1, protection: "", date: "", name: name)
    }

    func testNewAndReplacedFiles() throws {
        let plan = UploadPlan([try file("neu"), try file("Gro\u{0308}ße.TXT")], into: [entry("größe.txt"), entry("other")])
        XCTAssertEqual(plan.items.map(\.name), ["neu", "Größe.TXT"])
        XCTAssertEqual(plan.replacing.map(\.replaces), ["größe.txt"])
        XCTAssertEqual(plan.problems, [])
    }

    func testANameCutOffAt30CharactersReplacesToo() throws {
        let long = String(repeating: "a", count: 35)
        let plan = UploadPlan([try file(long), try file(long + "b")], into: [entry(String(long.prefix(30)))])
        XCTAssertEqual(plan.replacing.count, 1)
        XCTAssertEqual(plan.problems.count, 1)                          // both would become one file
    }

    func testShorteningKeepsTheEnding() {
        XCTAssertEqual(UploadPlan.shortened("kurz.txt"), "kurz.txt")
        let long = "ubiquiti-g5-turret-ultra-camera-key-tool-model_files.zip"
        XCTAssertEqual(UploadPlan.shortened(long), "ubiquiti-g5-turret-ultra-c.zip")
        XCTAssertEqual(UploadPlan.shortened(long).count, 30)
        XCTAssertEqual(UploadPlan.shortened(String(repeating: "a", count: 40)), String(repeating: "a", count: 30))
        // A long tail after a dot is name, not ending; a leading dot is no ending either.
        XCTAssertEqual(UploadPlan.shortened("v1.this-is-all-one-long-name-without-ending").count, 30)
        XCTAssertEqual(UploadPlan.shortened("." + String(repeating: "b", count: 40)).count, 30)
        // Counted in characters as the Amiga stores them, not in UTF-8 bytes.
        XCTAssertEqual(UploadPlan.shortened(String(repeating: "u\u{0308}", count: 31) + ".md"),
                       String(repeating: "ü", count: 27) + ".md")
    }

    func testAShortenedNameIsTheOneCompared() throws {
        let long = "ubiquiti-g5-turret-ultra-camera-key-tool-model_files.zip"
        let plain = UploadPlan([try file(long)], into: [entry("ubiquiti-g5-turret-ultra-c.zip")])
        XCTAssertEqual(plain.long.count, 1)
        XCTAssertNil(plain.items[0].replaces)
        let cut = UploadPlan([try file(long)], into: [entry("ubiquiti-g5-turret-ultra-c.zip")], limit: 30)
        XCTAssertEqual(cut.items.map(\.name), ["ubiquiti-g5-turret-ultra-c.zip"])
        XCTAssertEqual(cut.replacing.count, 1)
        XCTAssertEqual(cut.long.count, 0)
    }

    func testWhereLongNamesAreKnownToStay() {
        XCTAssertTrue(UploadPlan.keepsLongNames("RAM:", []))
        XCTAssertTrue(UploadPlan.keepsLongNames("Ram Disk:T/x", []))
        XCTAssertFalse(UploadPlan.keepsLongNames("Apps:", [entry("kurz")]))
        XCTAssertFalse(UploadPlan.keepsLongNames("Work:RAM", []))
        XCTAssertTrue(UploadPlan.keepsLongNames("Work:", [entry(String(repeating: "x", count: 31))]))
    }

    func testDeleteNamesOneThingOnly() throws {
        XCTAssertEqual(try AmigaClient.deleteCommand(for: "RAM:dummy.pdf"), "Delete \"RAM:dummy.pdf\"")
        XCTAssertEqual(try AmigaClient.deleteCommand(for: "Work:Meine Texte/Brief an Jörg.txt"),
                       "Delete \"Work:Meine Texte/Brief an Jörg.txt\"")
        for bad in ["RAM:#?", "RAM:a?b", "RAM:alles*", "RAM:(a|b)", "RAM:~x", "RAM:[ab]", "RAM:a%b",
                    "RAM:don't", "RAM:a\"b", "RAM:a\nb", "RAM:#?/datei", "RAM:", "Work:Ordner/", "日本:x"] {
            XCTAssertThrowsError(try AmigaClient.deleteCommand(for: bad), bad)
        }
    }

    func testWhatCannotBeSent() throws {
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let plan = UploadPlan([sub, dir.appendingPathComponent("gone"), try file("日本"), try file("a:b"), try file("Tools"), try file("ok")],
                              into: [entry("tools", dir: true)])
        XCTAssertEqual(plan.items.map(\.name), ["ok"])
        XCTAssertEqual(plan.problems.count, 5)
    }
}
