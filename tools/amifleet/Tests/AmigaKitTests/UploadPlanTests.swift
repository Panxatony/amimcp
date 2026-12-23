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

    func testWhatCannotBeSent() throws {
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let plan = UploadPlan([sub, dir.appendingPathComponent("gone"), try file("日本"), try file("a:b"), try file("Tools"), try file("ok")],
                              into: [entry("tools", dir: true)])
        XCTAssertEqual(plan.items.map(\.name), ["ok"])
        XCTAssertEqual(plan.problems.count, 5)
    }
}
