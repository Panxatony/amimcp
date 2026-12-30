// RemoteInput.swift — mouse and keyboard as sequences the Amiga plays itself
// (INPUT SCRIPT), so that the timing inside a gesture is the Amiga's own.

import Foundation

public enum InputEvent: Equatable, Sendable {
    case move(Int, Int)                 // screen pixels; Intuition follows this
    case rmove(Int, Int)                // a delta; SDL programs follow only this
    case home                           // into the top-left corner, by deltas
    case button(UInt8, Bool)            // 0 left, 1 right, 2 middle
    case key(UInt8, Bool)
    case chord(UInt8, Bool, UInt16)     // a key with qualifiers, such as Right Amiga
    case wait(Int)                      // 1/50 s

    var bytes: [UInt8] {
        func u16(_ v: Int) -> [UInt8] { let u = UInt16(truncatingIfNeeded: v); return [UInt8(u >> 8), UInt8(u & 0xFF)] }
        switch self {
        case .move(let x, let y): return [1] + u16(x) + u16(y)
        case .button(let b, let down): return [2, b, down ? 1 : 0]
        case .key(let code, let down): return [3, code, down ? 1 : 0, 0, 0]
        case .chord(let code, let down, let qual): return [3, code, down ? 1 : 0, UInt8(qual >> 8), UInt8(qual & 0xFF)]
        case .rmove(let dx, let dy): return [6] + u16(dx) + u16(dy)
        case .home: return [7]
        case .wait(let ticks): return [9] + u16(ticks)
        }
    }

    /// How long the agent spends on it, in ticks.
    var ticks: Int {
        switch self {
        case .home: return 24
        case .rmove(let dx, let dy): return max(abs(dx), abs(dy)) / 32 + 1
        case .wait(let t): return t
        default: return 0
        }
    }
}

/// Turns presses, drags and clicks into events. In `relative` mode it finds a
/// point by homing the pointer and moving by a delta: SDL programs keep their
/// own cursor and never notice an ordinary move.
public struct MouseDriver: Sendable {
    public var relative = false
    private var hold: (button: UInt8, x: Int, y: Int, relative: Bool)?

    public init() {}
    public var holding: Bool { hold != nil }

    private func position(_ x: Int, _ y: Int) -> [InputEvent] {
        relative ? [.home, .rmove(x, y), .wait(4)] : [.move(x, y), .wait(2)]
    }

    public func click(_ x: Int, _ y: Int, button: UInt8, count: Int) -> [InputEvent] {
        // The first click of a double-click has put the cursor there already,
        // and homing again would take longer than a double-click may.
        var out = relative && count > 1 ? [] : position(x, y)
        for n in 0..<max(1, count) {
            if n > 0 { out.append(.wait(2)) }
            out += [.button(button, true), .wait(2), .button(button, false)]
        }
        return out
    }

    public mutating func press(_ x: Int, _ y: Int, button: UInt8) -> [InputEvent] {
        guard hold == nil else { return [] }
        hold = (button, x, y, relative)
        return position(x, y) + [.button(button, true), .wait(2)]
    }

    public mutating func drag(_ x: Int, _ y: Int) -> [InputEvent] {
        guard let h = hold, (h.x, h.y) != (x, y) else { return [] }
        hold = (h.button, x, y, h.relative)
        return [h.relative ? .rmove(x - h.x, y - h.y) : .move(x, y)]
    }

    /// Let go, at the last position if none is given.
    public mutating func release(_ x: Int? = nil, _ y: Int? = nil) -> [InputEvent] {
        guard let h = hold else { return [] }
        let last = drag(x ?? h.x, y ?? h.y)
        hold = nil
        return last + [.wait(2), .button(h.button, false)]
    }
}

/// Why a key or a click did not go through, as far as the window can say.
public enum InputTrouble: Equatable, Sendable {
    /// The Amiga's own input stands still, and the agent (0.22 or later)
    /// says so instead of hanging with it.
    case blocked
    case other(String)

    public init(_ error: Error) { self.init(text: error.localizedDescription) }

    public init(text: String) {
        self = text.contains("input.device does not answer") ? .blocked : .other(text)
    }
}

/// Sends input strictly in order, one request at a time. What piles up while
/// one is under way goes out together, with intermediate moves dropped.
@MainActor
public final class InputQueue {
    enum Item: Equatable, Sendable { case events([InputEvent]), text(String) }

    private var pending: [Item] = []
    private var worker: Task<Void, Never>?
    private let client: AmigaClient
    /// After every request; nil on success.
    public var onSent: ((Error?) -> Void)?

    public init(client: AmigaClient) { self.client = client }

    public func send(_ events: [InputEvent]) {
        guard !events.isEmpty else { return }
        if case .events(let queued)? = pending.last {
            let joined = Self.join(queued, events)
            // A script holds at most 255 events.
            if joined.count <= 255 { pending[pending.count - 1] = .events(joined) }
            else { pending.append(.events(events)) }
        } else { pending.append(.events(events)) }
        start()
    }

    public func type(_ text: String) {
        if case .text(let queued)? = pending.last { pending[pending.count - 1] = .text(queued + text) }
        else { pending.append(.text(text)) }
        start()
    }

    /// Wait until everything has gone out.
    public func finish() async { await worker?.value }

    static func join(_ a: [InputEvent], _ b: [InputEvent]) -> [InputEvent] {
        switch (a.last, b.first) {
        case (.move?, .move?): return a.dropLast() + b
        case (.rmove(let x, let y)?, .rmove(let dx, let dy)?):
            return a.dropLast() + [.rmove(x + dx, y + dy)] + b.dropFirst()
        default: return a + b
        }
    }

    private func start() {
        guard worker == nil else { return }
        worker = Task {
            while !pending.isEmpty {
                let item = pending.removeFirst()
                do {
                    try await deliver(item)
                    onSent?(nil)
                } catch {
                    onSent?(error)
                    await letGo(after: item)
                }
            }
            worker = nil
        }
    }

    private func deliver(_ item: Item) async throws {
        // While an upload runs, wait here for a gap in it: a request sent now
        // would wait at the Amiga until it times out, and the key would be lost.
        let client = client
        try await Lane.of(client).turn {
            switch item {
            case .events(let events): try await client.inputScript(events)
            case .text(let text): try await client.type(text)
            }
        }
    }

    /// A lost release would leave the Amiga with a button held down.
    private func letGo(after item: Item) async {
        guard case .events(let events) = item else { return }
        let ups = events.filter { if case .button(_, false) = $0 { return true } else { return false } }
        guard !ups.isEmpty else { return }
        for _ in 0..<3 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if (try? await client.inputScript(ups)) != nil { return }
        }
    }
}

extension AmigaClient {
    public func inputScript(_ events: [InputEvent]) async throws {
        precondition(events.count <= 255)
        let payload = Data([8, UInt8(events.count)] + events.flatMap(\.bytes))
        let seconds = Double(events.reduce(0) { $0 + $1.ticks }) / 50
        _ = try await Task.detached(priority: .userInitiated) {
            try request(Self.cmdInput, payload, timeout: 10 + seconds * 2)
        }.value
    }

    /// Replace the text of a string gadget and confirm it with Return.
    /// `window` and `gadget` as `FleetUITree.address(of:)` gives them.
    public func uiSetText(gadget: String, window: String, _ text: String) async throws {
        let payload = try AmigaText.encode("settext\t\(window)\t\(gadget)\t\(text)")
        // The agent reads 255 bytes and would silently drop the rest.
        guard payload.count <= 255, !text.contains(where: \.isNewline) else {
            throw AmigaWireError.refused(Language.t("The text is too long, or has more than one line.",
                                                    "Der Text ist zu lang oder hat mehrere Zeilen."))
        }
        _ = try await Task.detached(priority: .userInitiated) {
            try request(Self.cmdUIAct, payload, timeout: 20)
        }.value
    }
}

// ---- menus ----------------------------------------------------------------

/// The active window's menus, from MENUS.
public struct AmigaMenus: Equatable, Sendable {
    public struct Item: Identifiable, Equatable, Sendable {
        public let id: String           // "menu.item" or "menu.item.sub"
        public let text: String
        /// Right-Amiga + this picks the item; the agent has no other way.
        public let key: Character?
        public let enabled, checked, isSubmenu, isSub: Bool
    }
    public struct Menu: Identifiable, Equatable, Sendable {
        public let id: Int
        public let name: String
        public let enabled: Bool
        public var items: [Item]
    }
    public var window = ""
    public var menus: [Menu] = []

    public init() {}

    ///   W "title"  /  M m on|off "name"  /  I m i s code flags "key" "text"
    public static func parse(_ text: String) -> AmigaMenus {
        var out = AmigaMenus()
        for line in text.split(separator: "\n") {
            guard let quote = line.firstIndex(of: "\"") else { continue }
            let head = line[..<quote].split(separator: " ").map(String.init)
            var rest = line[line.index(after: quote)...]
            if rest.last == "\"" { rest = rest.dropLast() }
            switch head.first {
            case "W": out.window = String(rest)
            case "M" where head.count >= 3:
                out.menus.append(Menu(id: Int(head[1]) ?? out.menus.count, name: String(rest),
                                      enabled: head[2] == "on", items: []))
            case "I" where head.count >= 6 && !out.menus.isEmpty:
                // The key is one character or none, and may itself be a quote.
                let none = rest.hasPrefix("\" \"")
                let key = none ? nil : rest.first
                let label = rest.dropFirst(none ? 3 : 4)
                let flags = head[5].split(separator: ",")
                let sub = head[3] != "-"
                out.menus[out.menus.count - 1].items.append(Item(
                    id: head[1] + "." + head[2] + (sub ? "." + head[3] : ""),
                    text: label.trimmingCharacters(in: .whitespaces), key: key,
                    enabled: !flags.contains("disabled"), checked: flags.contains("checked"),
                    isSubmenu: flags.contains("submenu"), isSub: sub))
            default: break
            }
        }
        return out
    }
}
