// BootPlan.swift — what the Amiga's startup files tell it to run, in order.
// Read-only, and only the plan: AmigaOS keeps no record of what really ran.

import Foundation

public struct BootStep: Identifiable, Equatable, Sendable {
    public enum Kind: Sendable {
        case command
        case script         // its lines are the children
        case condition      // If or Else; the children run only sometimes
        case flow           // Skip, Lab, Quit, EndCLI …
        case drawer         // its programs are the children
        case program        // started from a drawer such as WBStartup
    }
    public enum Trouble: Sendable, Equatable {
        /// Not there, but the script checks for that with If EXISTS.
        case skipped
        case empty          // a drawer
        case iconOnly       // an icon with neither a program nor the name of one
        case missing, loop, tooDeep, unreadable(String)
    }
    public let id = UUID()
    public var kind = Kind.command
    public var text: String
    /// Where this stands, to open it in the editor. No line for a drawer's content.
    public var file = ""
    public var line = 0
    /// The script or program meant, if that is certain.
    public var target: String?
    public var background = false
    public var running = false
    public var trouble: Trouble?
    public var children: [BootStep] = []

    init(_ text: String) { self.text = text }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }

    /// This step and all below it.
    public var all: [BootStep] { [self] + children.flatMap(\.all) }
}

/// What the plan is read from; tests supply their own.
protocol BootSource: Sendable {
    func text(_ path: String) async throws -> String?                   // nil: no such file
    func list(_ dir: String) async -> [AmigaDirEntry]?                  // nil: can't tell
    func isMissing(_ path: String) async -> Bool                        // true only if certain
    func drawer(_ dir: String) async throws -> [AmigaDirEntry]          // with the reason if it fails
    func icon(_ path: String) async -> Data?
    func running() async -> Set<String>                                 // lower case names
}

public actor BootPlan {
    static let maxDepth = 8, maxScripts = 60
    private let source: BootSource
    private var lists: [String: [AmigaDirEntry]?] = [:]
    private var scripts = 0
    private var icons: [String: Data?] = [:]
    private var active: Set<String> = []

    init(source: BootSource) { self.source = source }

    public static func load(from client: AmigaClient, canProbe: Bool) async throws -> BootStep {
        try await BootPlan(source: AgentSource(client: client, canProbe: canProbe)).load()
    }

    func load(_ path: String = "S:Startup-Sequence") async throws -> BootStep {
        active = await source.running()
        var root = BootStep(path)
        root.kind = .script; root.target = path; root.file = path
        // The first one's errors are the caller's: offline, reserved, and so on.
        guard let text = try await source.text(path) else { root.trouble = .missing; return root }
        scripts = 1
        root.children = await steps(text, file: path, stack: [path.lowercased()])
        return root
    }

    // ---- one script --------------------------------------------------------

    private func steps(_ text: String, file: String, stack: [String]) async -> [BootStep] {
        // Open Ifs, innermost last; [0] collects the script's own level.
        var levels: [[BootStep]] = [[]]
        var open: [BootStep] = []
        var guards: [String] = []       // what each open If has checked for, or ""
        func close() {
            guards.removeLast()
            var step = open.removeLast()
            step.children = levels.removeLast()
            levels[levels.count - 1].append(step)
        }
        for (number, line) in Self.lines(text) {
            var words = Self.words(line)
            guard let first = words.first else { continue }
            var step = BootStep(Self.masked(line))
            step.file = file; step.line = number
            switch Self.name(first) {
            case "if":
                step.kind = .condition
                open.append(step); levels.append([])
                guards.append(words.count > 2 && words[1].lowercased() == "exists" ? words[2].lowercased() : "")
            case "else":
                step.kind = .condition
                if !open.isEmpty { close(); open.append(step); levels.append([]); guards.append("") }
            case "endif":
                if !open.isEmpty { close() }
            case "skip", "lab", "endskip", "quit", "endcli", "endshell":
                step.kind = .flow
                levels[levels.count - 1].append(step)
            default:
                if Self.name(first) == "run" { step.background = true; words.removeFirst() }
                if words.last == "&" { step.background = true; words.removeLast() }
                if !words.isEmpty { await resolve(&step, words, stack) }
                if step.trouble == .missing, let path = step.target, guards.contains(path.lowercased()) { step.trouble = .skipped }
                levels[levels.count - 1].append(step)
            }
        }
        while !open.isEmpty { close() }
        return levels[0]
    }

    private func resolve(_ step: inout BootStep, _ words: [String], _ stack: [String]) async {
        let command = words[0], verb = Self.name(command), args = words.dropFirst()
        step.running = active.contains(verb)
        switch verb {
        case "execute":
            guard let arg = args.first else { return }
            // Execute looks in the current drawer, at boot SYS:, and then in S:.
            var path = arg
            if !arg.contains(":") { path = (arg.contains("/") ? "SYS:" : "S:") + arg }
            await follow(&step, path, stack)
            return
        case "loadwb" where !args.contains { $0.lowercased() == "skip" }:       // SKIP: without WBStartup
            step.children = await workbenchStartup()
        case "loadmondrvs":
            step.children = await drawer("DEVS:Monitors")
        case "mount" where args.contains { Self.isPattern($0, in: "devs:dosdrivers/") }:
            step.children = await drawer("DEVS:DOSDrivers")
        case "list" where args.contains { Self.isPattern($0, in: "devs:monitors/") }:
            // Builds the script that loads them, in 3.0 and 3.1.
            step.children = await drawer("DEVS:Monitors")
        default: break
        }

        if command.contains(":") || command.contains("/") {
            let path = command.contains(":") ? command : "SYS:" + command
            step.target = path
            if let entry = await entry(path) {
                if entry.protection.contains("s") { await follow(&step, path, stack) }
            } else if !Self.isTemporary(path), await source.isMissing(path) {
                step.trouble = .missing
            }
        } else if await entry("C:" + command) != nil {
            step.target = "C:" + command
        } else if let entry = await entry("S:" + command), entry.protection.contains("s") {
            await follow(&step, "S:" + command, stack)
        }
    }

    private func follow(_ step: inout BootStep, _ path: String, _ stack: [String]) async {
        step.kind = .script
        step.target = path
        let key = path.lowercased()
        if stack.contains(key) { step.trouble = .loop; return }
        guard stack.count < Self.maxDepth, scripts < Self.maxScripts else { step.trouble = .tooDeep; return }
        scripts += 1
        do {
            if let text = try await source.text(path) {
                step.children = await steps(text, file: path, stack: stack + [key])
            } else if !Self.isTemporary(path) { step.trouble = .missing }
        } catch { step.trouble = .unreadable(error.localizedDescription) }
    }

    // ---- drawers -----------------------------------------------------------

    /// The drawer as a step of its own, so that an empty one and one that
    /// can't be read don't look the same. Shown wherever it is loaded: the first
    /// place may be a branch for emergencies.
    private func opened(_ path: String) async -> (BootStep, [AmigaDirEntry]) {
        var step = BootStep(path)
        step.kind = .drawer
        do {
            let list: [AmigaDirEntry]
            if let known = lists[path.lowercased()], let known { list = known } else { list = try await source.drawer(path) }
            lists[path.lowercased()] = .some(list)
            if list.isEmpty { step.trouble = .empty }
            return (step, list)
        } catch { step.trouble = .unreadable(error.localizedDescription); return (step, []) }
    }

    /// Everything in it but the icons.
    private func drawer(_ path: String) async -> [BootStep] {
        var (step, list) = await opened(path)
        step.children = list.filter { !$0.isDir && !Self.isIcon($0.name) }.map { program($0.name, in: path) }
        return [step]
    }

    /// Workbench starts what has an icon, by STARTPRI, highest first. An icon can
    /// stand alone: a project icon names the program as its default tool.
    private func workbenchStartup() async -> [BootStep] {
        let path = "SYS:WBStartup"
        var (step, list) = await opened(path)
        let files = Set(list.filter { !Self.isIcon($0.name) }.map { $0.name.lowercased() })
        var found: [(step: BootStep, priority: Int)] = []
        for e in list where !e.isDir && Self.isIcon(e.name) {
            let name = String(e.name.dropLast(5)), icon = await icon("\(path)/\(e.name)")
            let tool = icon.flatMap(Self.defaultTool), exists = files.contains(name.lowercased())
            var s = program(name, in: path)
            if !exists, tool == nil { s.trouble = .iconOnly }
            if let tool {
                s.text += "  (\(tool))"
                if !exists { s.target = tool; s.running = s.running || active.contains(Self.name(tool)) }
            }
            found.append((s, icon.map(Self.startPriority) ?? 0))
        }
        step.children = found.enumerated().sorted { ($1.element.priority, $0.offset) < ($0.element.priority, $1.offset) }.map(\.element.step)
        return [step]
    }

    private func icon(_ path: String) async -> Data? {
        if let known = icons[path] { return known }
        let data = await source.icon(path)
        icons[path] = .some(data)
        return data
    }

    private static func isIcon(_ name: String) -> Bool { name.lowercased().hasSuffix(".info") }

    private func program(_ name: String, in drawer: String) -> BootStep {
        var s = BootStep(name)
        s.kind = .program; s.target = "\(drawer)/\(name)"; s.running = active.contains(name.lowercased())
        return s
    }

    private func list(_ dir: String) async -> [AmigaDirEntry]? {
        if let known = lists[dir.lowercased()] { return known }
        let found = await source.list(dir)
        lists[dir.lowercased()] = .some(found)
        return found
    }

    private func entry(_ path: String) async -> AmigaDirEntry? {
        let (dir, name) = AmigaClient.split(path)
        return await list(dir.hasSuffix("/") ? String(dir.dropLast()) : dir)?.first { $0.name.lowercased() == name.lowercased() }
    }

    // ---- the language ------------------------------------------------------

    /// Numbered, without comments, blank lines and dot commands such as .key.
    /// A Run line ending in "+" goes on in the next.
    static func lines(_ text: String) -> [(Int, String)] {
        var out: [(Int, String)] = []
        var joining = false
        for (i, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            var line = strip(String(raw))
            let goesOn = line.hasSuffix("+")
            if joining { line = out.removeLast().1.dropLast().trimmingCharacters(in: .whitespaces) + " " + line }
            else if line.isEmpty || line.hasPrefix(".") { continue }
            out.append((joining ? i : i + 1, line))
            joining = goesOn && words(line).first.map(name) == "run"
        }
        return out
    }

    /// Cuts a comment, but not at a ";" inside quotes.
    private static func strip(_ line: String) -> String {
        var quoted = false, escaped = false, out = ""
        for c in line {
            if escaped { escaped = false } else if quoted && c == "*" { escaped = true }
            else if c == "\"" { quoted.toggle() } else if c == ";" && !quoted { break }
            out.append(c)
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Words with their quotes removed; redirections are left out.
    static func words(_ line: String) -> [String] {
        var out: [(text: String, quoted: Bool)] = [], word = "", inside = false, quoted = false, escaped = false, any = false
        func end() { if any { out.append((word, quoted)) }; word = ""; any = false; quoted = false }
        for c in line {
            if escaped { word.append(c); escaped = false }
            else if inside && c == "*" { escaped = true }
            else if c == "\"" { inside.toggle(); any = true; if word.isEmpty { quoted = true } }
            else if c.isWhitespace && !inside { end() }
            else { word.append(c); any = true }
        }
        end()
        var result: [String] = [], skip = false
        for (text, quoted) in out {
            if skip { skip = false; continue }
            if !quoted, [">", "<", ">>", "*>", "*>>", "<>"].contains(text) { skip = true; continue }
            // <name> is a script parameter, not a redirection.
            if !quoted, text.hasPrefix(">") || text.hasPrefix("*>") || (text.hasPrefix("<") && !text.hasSuffix(">")) { continue }
            result.append(text)
        }
        return result
    }

    /// The agent's own token stands in S:User-Startup; keep it off the screen.
    static func masked(_ line: String) -> String {
        line.replacingOccurrences(of: #"\b(TOKEN|PASSWORD|PASSWD)(\s*=\s*|\s+)("[^"]*"|\S+)"#, with: "$1$2••••",
                                  options: [.regularExpression, .caseInsensitive])
    }

    /// "SYS:System/SetMap" → "setmap"
    static func name(_ word: String) -> String { AmigaClient.split(word).name.lowercased() }

    private static func isPattern(_ word: String, in drawer: String) -> Bool {
        let w = word.lowercased()
        return w.hasPrefix(drawer) && w.dropFirst(drawer.count).contains { "#?~(*".contains($0) }
    }

    /// Made during the boot and perhaps deleted since: its absence says nothing.
    private static func isTemporary(_ path: String) -> Bool {
        ["t:", "ram:", "env:", "ram disk:", "nil:"].contains { path.lowercased().hasPrefix($0) } || path.contains("<") || path.contains("$")
    }
}

/// The real thing: everything here only reads.
private struct AgentSource: BootSource {
    let client: AmigaClient
    let canProbe: Bool          // GETRANGE, agent 0.14

    func text(_ path: String) async throws -> String? {
        let file = try await client.loadText(path)
        return file.isNew ? nil : file.text
    }
    func list(_ dir: String) async -> [AmigaDirEntry]? { try? await client.listDir(dir) }

    /// Opening asks every drawer behind an assign, where a listing shows one.
    func isMissing(_ path: String) async -> Bool {
        guard canProbe else { return false }
        do { _ = try await client.getRange(path, offset: 0, length: 0, timeout: 15); return false }
        catch AmigaWireError.refused(let why) { return why.contains("DOS error 205") }
        catch { return false }
    }

    func drawer(_ dir: String) async throws -> [AmigaDirEntry] { try await client.listDir(dir) }
    func icon(_ path: String) async -> Data? { try? await client.getFile(path) }

    /// Tasks by name, and what each Shell process has loaded.
    func running() async -> Set<String> {
        var names = Set(((try? await client.tasks())?.tasks ?? []).map { $0.name.lowercased() })
        if let out = try? await client.exec("Status", deadline: 5).1 { names.formUnion(BootPlan.loaded(out)) }
        return names
    }
}

extension BootPlan {
    /// The tooltype STARTPRI=n; "(STARTPRI=n)" is switched off.
    static func startPriority(_ icon: Data) -> Int {
        let s = AmigaText.decode(icon)
        guard let r = s.range(of: #"(?<!\()STARTPRI=-?\d+"#, options: [.regularExpression, .caseInsensitive]) else { return 0 }
        return Int(s[r].split(separator: "=")[1]) ?? 0
    }

    /// An icon's default tool, whatever its type. The file is a DiskObject of 78 bytes, then
    /// its drawer data and images, each only if its pointer is set, then the tool.
    static func defaultTool(_ icon: Data) -> String? {
        let b = [UInt8](icon)
        func be(_ at: Int, _ n: Int) -> Int? { at >= 0 && at + n <= b.count ? b[at..<at + n].reduce(0) { $0 << 8 | Int($1) } : nil }
        guard be(0, 2) == 0xE310, let tool = be(50, 4), tool != 0 else { return nil }
        var at = 78 + (be(66, 4) == 0 ? 0 : 56)
        for image in [22, 26] where be(image, 4) != 0 {
            guard let w = be(at + 4, 2), let h = be(at + 6, 2), let d = be(at + 8, 2), let data = be(at + 10, 4) else { return nil }
            at += 20 + (data == 0 ? 0 : (w + 15) / 16 * 2 * h * d)
        }
        guard let n = be(at, 4), n > 1, n < 256, at + 4 + n <= b.count else { return nil }
        let s = AmigaText.decode(Data(b[at + 4..<at + 4 + n].prefix { $0 != 0 }))
        return s.isEmpty ? nil : s
    }

    /// "Process  3: Loaded as command: C:ConClip" → "conclip"
    static func loaded(_ status: String) -> Set<String> {
        Set(status.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = String(line).components(separatedBy: ": ")
            guard parts.count >= 3, let last = parts.last?.trimmingCharacters(in: .whitespaces), !last.isEmpty else { return nil }
            return name(last)
        })
    }
}
