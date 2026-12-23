import XCTest

/// Runs one of the Python agent doubles in this folder for the length of a test.
final class TestAgent {
    let process = Process()
    let dir: URL
    private let input = Pipe(), log: URL

    init(_ script: String, port: UInt16, mode: String) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        log = dir.appendingPathComponent("log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent(script).path
        process.arguments = ["python3", path, String(port), mode, dir.path]
        process.standardInput = input
        process.standardOutput = try FileHandle(forWritingTo: log)
        try process.run()
        let deadline = Date().addingTimeInterval(15)
        while !lines.contains("ready") {
            guard process.isRunning, Date() < deadline else { throw XCTSkip("\(script) did not start") }
            usleep(50_000)
        }
    }
    var lines: [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    func frames(_ kind: String) -> [String] { lines.filter { $0.hasPrefix(kind + " ") } }
    func stop() {
        process.terminate()
        // Not waitUntilExit: after a @MainActor test it never hears of the exit.
        for _ in 0..<100 where process.isRunning { usleep(20_000) }
        try? FileManager.default.removeItem(at: dir)
    }
}
