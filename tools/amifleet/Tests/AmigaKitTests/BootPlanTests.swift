import XCTest
@testable import AmigaKit

private struct FakeDisk: BootSource {
    var files: [String: String] = [:]           // full path → text
    var scripts: Set<String> = []               // with the s bit
    var active: Set<String> = []
    var noDrawers = false

    func text(_ path: String) async throws -> String? {
        if path.hasSuffix("Kaputt") { throw AmigaTextFileError.notText }
        return files.first { $0.key.lowercased() == path.lowercased() }?.value
    }
    func list(_ dir: String) async -> [AmigaDirEntry]? {
        let prefix = dir.hasSuffix(":") ? dir : dir + "/"
        let names = files.keys.filter { $0.lowercased().hasPrefix(prefix.lowercased()) }
            .map { key in (key, String(key.dropFirst(prefix.count))) }.filter { !$0.1.contains("/") }
        return names.isEmpty ? nil : names.sorted { $0.1 < $1.1 }.map {
            AmigaDirEntry(isDir: false, isLink: false, size: 1, protection: scripts.contains($0.0) ? "-s--rwed" : "----rwed", date: "", name: $0.1)
        }
    }
    func isMissing(_ path: String) async -> Bool { !files.keys.contains { $0.lowercased() == path.lowercased() } }
    func drawer(_ dir: String) async throws -> [AmigaDirEntry] {
        if noDrawers { throw AmigaWireError.refused("cannot lock") }
        return await list(dir) ?? []
    }
    func icon(_ path: String) async -> Data? { files[path].map { Data($0.unicodeScalars.map { UInt8($0.value) }) } }
    func running() async -> Set<String> { active }
}

final class BootPlanTests: XCTestCase {
    private func outline(_ s: BootStep, _ depth: Int = 0) -> [String] {
        [String(repeating: "  ", count: depth) + s.text] + s.children.flatMap { outline($0, depth + 1) }
    }
    private func plan(_ disk: FakeDisk) async throws -> BootStep { try await BootPlan(source: disk).load() }

    func testAWorkbench31Startup() async throws {
        var disk = FakeDisk()
        disk.files = [
            "S:Startup-Sequence": """
            ; $VER: Startup-Sequence 40.1
            C:SetPatch QUIET
            C:Version >NIL:
            FailAt 21
            C:MakeDir RAM:T RAM:Clipboards ; "temp"
            IF EXISTS DEVS:Monitors
              C:List >NIL: DEVS:Monitors/~(#?.info|VGAOnly) TO T:M LFORMAT "DEVS:Monitors/%s"
              Execute T:M
              C:Delete >NIL: T:M
            ELSE
              Echo "keine; Monitore"
            EndIF
            C:Mount >NIL: DEVS:DOSDrivers/~(#?.info)
            C:Weg
            Run >NIL: C:ConClip
            IF EXISTS S:User-Startup
              Execute S:User-Startup
            EndIF
            C:LoadWB
            EndCLI >NIL:
            """,
            "S:User-Startup": "Run <>NIL: \"SYS:Meine Tools/Uhr\" +\nLEFT=1\nS:Netz\nexecute user-startup\n",
            "S:Netz": ".key dummy\nAssign INET: SYS:Netz\nExecute S:Kaputt",
            "C:SetPatch": "", "C:Version": "", "C:MakeDir": "", "C:List": "", "C:Delete": "", "C:Mount": "",
            "C:ConClip": "", "C:LoadWB": "", "C:Assign": "", "SYS:Meine Tools/Uhr": "",
            "DEVS:Monitors/PAL": "", "DEVS:Monitors/PAL.info": "", "DEVS:DOSDrivers/CD0": "",
            "SYS:WBStartup/Alpha": "", "SYS:WBStartup/Alpha.info": "x(STARTPRI=99)",
            "SYS:WBStartup/Beta": "", "SYS:WBStartup/Beta.info": "\0\u{0C}STARTPRI=10\0",
            "SYS:WBStartup/Ohne": "",
        ]
        disk.scripts = ["S:Netz"]
        disk.active = ["conclip", "beta"]
        let root = try await plan(disk)
        XCTAssertEqual(outline(root), [
            "S:Startup-Sequence", "  C:SetPatch QUIET", "  C:Version >NIL:", "  FailAt 21",
            "  C:MakeDir RAM:T RAM:Clipboards",
            "  IF EXISTS DEVS:Monitors",
            "    C:List >NIL: DEVS:Monitors/~(#?.info|VGAOnly) TO T:M LFORMAT \"DEVS:Monitors/%s\"", "      DEVS:Monitors", "        PAL",
            "    Execute T:M", "    C:Delete >NIL: T:M",
            "  ELSE", "    Echo \"keine; Monitore\"",
            "  C:Mount >NIL: DEVS:DOSDrivers/~(#?.info)", "    DEVS:DOSDrivers", "      CD0",
            "  C:Weg", "  Run >NIL: C:ConClip",
            "  IF EXISTS S:User-Startup", "    Execute S:User-Startup",
            "      Run <>NIL: \"SYS:Meine Tools/Uhr\" LEFT=1",
            "      S:Netz", "        Assign INET: SYS:Netz", "        Execute S:Kaputt",
            "      execute user-startup",
            "  C:LoadWB", "    SYS:WBStartup", "      Beta", "      Alpha",
            "  EndCLI >NIL:"])

        func step(_ text: String) -> BootStep { root.all.first { $0.text == text }! }
        XCTAssertEqual(root.all.filter { $0.trouble == .missing }.map(\.text), ["C:Weg"])      // not T:M
        XCTAssertEqual(step("execute user-startup").trouble, .loop)
        XCTAssertEqual(step("Execute S:Kaputt").trouble, .unreadable(AmigaTextFileError.notText.localizedDescription))
        XCTAssertEqual(root.all.filter(\.running).map(\.text), ["Run >NIL: C:ConClip", "Beta"])
        XCTAssertEqual(root.all.filter(\.background).count, 2)
        XCTAssertEqual(step("S:Netz").kind, .script)
        XCTAssertEqual(step("S:Netz").line, 3)
        XCTAssertEqual(step("Assign INET: SYS:Netz").file, "S:Netz")
        XCTAssertEqual(step("Assign INET: SYS:Netz").target, "C:Assign")
        XCTAssertEqual(step("Run <>NIL: \"SYS:Meine Tools/Uhr\" LEFT=1").target, "SYS:Meine Tools/Uhr")
    }

    func testAbsenceTheScriptAllowsFor() async throws {
        var disk = FakeDisk()
        disk.files = ["S:Startup-Sequence": """
            If EXISTS S:Pre-LoadModule-Startup
              Execute S:Pre-LoadModule-Startup
              Execute S:Anders
            Else
              Execute S:Pre-LoadModule-Startup
            EndIf
            Execute S:Pre-LoadModule-Startup
            If EXISTS "Work:Mein Tool"
              If WARN
                Run "work:mein tool"
              EndIf
            EndIf
            """]
        let root = try await plan(disk)
        XCTAssertEqual(root.all.compactMap(\.trouble), [.skipped, .missing, .missing, .missing, .skipped])
    }

    /// A project icon: header, one 3×2 image of 2 planes, default tool, tooltypes.
    private func icon(tool: String, _ tooltypes: String = "", drawer: Bool = false) -> String {
        func be(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).reversed().map { UInt8(v >> ($0 * 8) & 255) } }
        var b = [UInt8](repeating: 0, count: 78)
        b[0] = 0xE3; b[1] = 0x10; b[25] = 1; b[48] = 4; b[53] = 1
        if drawer { b[69] = 1; b += [UInt8](repeating: 7, count: 56) }
        b += be(0, 4) + be(3, 2) + be(2, 2) + be(2, 2) + be(1, 4) + be(0, 6) + [UInt8](repeating: 9, count: 8)
        b += be(tool.count + 1, 4) + Array(tool.utf8) + [0] + Array(tooltypes.utf8)
        return String(b.map { Character(UnicodeScalar($0)) })
    }

    /// The end of the 3.2 Startup-Sequence: LoadWB without C:, and icons on their own.
    func testWorkbenchStartup() async throws {
        var disk = FakeDisk()
        disk.files = ["S:Startup-Sequence": "If WARN\nLoadWB SKIP\nEndIf\nLoadWB\nLoadWB\nC:LoadMonDrvs\nEndCLI >NIL:\n", "C:LoadWB": "", "C:LoadMonDrvs": "",
                      "SYS:WBStartup/AsyncWB": "", "SYS:WBStartup/AsyncWB.info": "",
                      "SYS:WBStartup/Menu": "", "SYS:WBStartup/Menu.info": icon(tool: "C:IconX", drawer: true),
                      "SYS:WBStartup/DefIcons.info": icon(tool: "SYS:Tools/DefIcons", "STARTPRI=5"),
                      "SYS:WBStartup/Rest.info": "kein Icon"]
        disk.active = ["deficons"]
        let root = try await plan(disk)
        let twice = ["  LoadWB", "    SYS:WBStartup", "      DefIcons  (SYS:Tools/DefIcons)", "      AsyncWB", "      Menu  (C:IconX)", "      Rest"]
        XCTAssertEqual(outline(root), ["S:Startup-Sequence", "  If WARN", "    LoadWB SKIP"] + twice + twice + ["  C:LoadMonDrvs", "    DEVS:Monitors", "  EndCLI >NIL:"])
        XCTAssertEqual(root.all.compactMap(\.trouble), [.iconOnly, .iconOnly, .empty])
        XCTAssertEqual(root.all.first(where: \.running)?.target, "SYS:Tools/DefIcons")
        disk.noDrawers = true
        let failed = try await plan(disk)
        XCTAssertEqual(failed.children[1].children[0].trouble, .unreadable(AmigaWireError.refused("cannot lock").localizedDescription))
        for n in 0..<icon(tool: "C:IconX").count {      // cut off anywhere: no crash
            _ = BootPlan.defaultTool(Data(icon(tool: "C:IconX").unicodeScalars.prefix(n).map { UInt8($0.value) }))
        }
    }

    func testSecretsStayHidden() {
        XCTAssertEqual(BootPlan.masked("Run >NIL: Work:amiagent TOKEN=geheim QUIET"), "Run >NIL: Work:amiagent TOKEN=•••• QUIET")
        XCTAssertEqual(BootPlan.masked("amiagent 7846 token \"zwei Worte\" QUIET"), "amiagent 7846 token •••• QUIET")
        XCTAssertEqual(BootPlan.masked("Echo Tokenring"), "Echo Tokenring")
    }

    func testOddScripts() async throws {
        var disk = FakeDisk()
        XCTAssertNotNil(BootPlan.words("a \"b*\"c d\" >NIL: e <f> > x g") == ["a", "b\"c d", "e", "<f>", "g"] ? true : nil)
        disk.files = ["S:Startup-Sequence": "EndIf\nElse\nIf WARN\nIf ERROR\nEcho a\nElse\nQuit"]
        let odd = try await plan(disk)
        XCTAssertEqual(outline(odd), ["S:Startup-Sequence", "  If WARN", "    If ERROR", "      Echo a", "    Else", "      Quit"])
        for i in 1...20 { disk.files["S:t\(i)"] = "Execute S:t\(i + 1)" }
        disk.files["S:Startup-Sequence"] = "Execute S:t1"
        let deep = try await plan(disk)
        XCTAssertEqual(deep.all.last?.trouble, .tooDeep)
        disk.files = [:]
        let none = try await plan(disk)
        XCTAssertEqual(none.trouble, .missing)
        XCTAssertEqual(BootPlan.loaded("Process  1: Loaded as command: C:ConClip\nProzess  2: Kein Befehl geladen\n"), ["conclip"])
    }

    func testThroughTheAgent() async throws {
        let port = UInt16.random(in: 20000...48000)
        let agent = try TestAgent("serial_agent.py", port: port, mode: "new")
        let client = AmigaClient(host: "127.0.0.1", port: port)
        defer { agent.stop(); client.forgetCertificate() }
        try Data("SYS:gibtsnicht\nExecute S:User-Startup\n".utf8).write(to: agent.dir.appendingPathComponent("Startup-Sequence"))
        try Data("Echo Gr\u{F6}\n".unicodeScalars.map { UInt8($0.value) }).write(to: agent.dir.appendingPathComponent("User-Startup"))
        let root = try await BootPlan.load(from: client, canProbe: true)
        XCTAssertEqual(outline(root), ["S:Startup-Sequence", "  SYS:gibtsnicht", "  Execute S:User-Startup", "    Echo Grö"])
        XCTAssertEqual(root.children.first?.trouble, .missing)
        // Nothing but reading: no PUT, no input.
        XCTAssertTrue(agent.lines.allSatisfy { l in !["4", "8", "25"].contains(l.split(separator: " ").first.map(String.init) ?? "") })
    }
}
