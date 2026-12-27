// FileList.swift — what the files window does with a list of entries: sort it,
// keep a selection through clicks and arrow keys, rename, make a drawer.

import Foundation

public struct FileSort: Equatable, Sendable {
    public enum Key: String, Sendable { case name, size, date }
    public var key = Key.name
    public var ascending = true

    public init(key: Key = .name, ascending: Bool = true) { self.key = key; self.ascending = ascending }

    /// A click on a column head: that column, or the other way round if it is
    /// the one already sorted by.
    public mutating func pick(_ k: Key) {
        if key == k { ascending.toggle() } else { key = k; ascending = k == .name }
    }

    /// Drawers stay on top whatever the order, as on the Workbench by name.
    public func sorted(_ entries: [AmigaDirEntry]) -> [AmigaDirEntry] {
        func name(_ a: AmigaDirEntry, _ b: AmigaDirEntry) -> Bool {
            a.name.compare(b.name, options: [.caseInsensitive, .numeric]) == .orderedAscending
        }
        return entries.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            switch key {
            case .name:
                return ascending ? name(a, b) : name(b, a)
            case .size:
                // Drawers have no size, and equal ones go by name.
                if a.isDir || a.size == b.size { return name(a, b) }
                return (a.size < b.size) == ascending
            case .date:
                let (x, y) = (a.when ?? .distantPast, b.when ?? .distantPast)
                if x == y { return name(a, b) }
                return (x < y) == ascending
            }
        }
    }
}

extension AmigaDirEntry {
    static let months: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "mär": 3, "mrz": 3, "apr": 4, "may": 5, "mai": 5, "jun": 6, "jul": 7,
        "aug": 8, "sep": 9, "oct": 10, "okt": 10, "nov": 11, "dec": 12, "dez": 12,
    ]

    /// The date as the Amiga wrote it, "25-Dec-26 21:04:11", read for sorting.
    /// Nil for what DOS prints instead of a date ("Today", "Future") and for
    /// month names of a language not known here.
    public var when: Date? { Self.when(date) }

    /// The same for a date that is not part of an entry.
    public static func when(_ date: String) -> Date? {
        let parts = date.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == ":" })
        guard parts.count >= 3, let day = Int(parts[0]), let month = Self.months[parts[1].lowercased()],
              let yy = Int(parts[2]) else { return nil }
        var c = DateComponents()
        c.day = day; c.month = month
        c.year = yy >= 100 ? yy : yy >= 78 ? 1900 + yy : 2000 + yy
        if parts.count >= 6 { c.hour = Int(parts[3]); c.minute = Int(parts[4]); c.second = Int(parts[5]) }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: c)
    }
}

/// Which rows are selected, by name, the way a Mac list does it.
public struct FileSelection: Equatable, Sendable {
    public private(set) var names: Set<String> = []
    /// Where a shift-click or shift-arrow starts from, and the row last moved to.
    public private(set) var anchor: String?, cursor: String?

    public init() {}

    public var isEmpty: Bool { names.isEmpty }
    public func contains(_ name: String) -> Bool { names.contains(name) }

    public mutating func clear() { names = []; anchor = nil; cursor = nil }

    /// A click: alone, with Command (toggle) or with Shift (the range).
    public mutating func click(_ name: String, command: Bool = false, shift: Bool = false, in order: [String]) {
        if shift, let from = anchor, let a = order.firstIndex(of: from), let b = order.firstIndex(of: name) {
            names = Set(order[min(a, b)...max(a, b)])
            cursor = name
        } else if command {
            if names.contains(name) { names.remove(name) } else { names.insert(name) }
            anchor = name; cursor = name
        } else {
            names = [name]; anchor = name; cursor = name
        }
    }

    /// An arrow key: one row up (-1) or down (+1), with Shift extending.
    public mutating func move(_ step: Int, shift: Bool = false, in order: [String]) {
        guard !order.isEmpty else { return }
        guard let at = cursor.flatMap(order.firstIndex(of:)) else {
            click(step > 0 ? order[0] : order[order.count - 1], in: order)
            return
        }
        let to = order[max(0, min(order.count - 1, at + step))]
        if shift { click(to, shift: true, in: order) } else { click(to, in: order) }
    }

    public mutating func all(in order: [String]) {
        names = Set(order); anchor = order.first; cursor = order.last
    }

    /// After the list changed: forget what is no longer there.
    public mutating func keep(only order: [String]) {
        names.formIntersection(order)
        if let a = anchor, !order.contains(a) { anchor = names.first }
        if let c = cursor, !order.contains(c) { cursor = anchor }
    }

    /// The selected entries, in the order shown.
    public func entries(of list: [AmigaDirEntry]) -> [AmigaDirEntry] { list.filter { names.contains($0.name) } }
}

extension AmigaClient {
    /// A name for a new file or drawer: not empty, no path in it, nothing
    /// AmigaDOS reads as a pattern (it could not be deleted here later).
    static func checkedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else {
            throw AmigaWireError.refused(Language.t("the name is empty", "der Name ist leer"))
        }
        if let bad = name.first(where: { $0 == ":" || $0 == "/" || patternCharacters.contains($0) || $0.asciiValue.map { $0 < 32 } == true }) {
            throw AmigaWireError.refused(Language.t("a name cannot contain “\(bad)”", "ein Name darf kein „\(bad)“ enthalten"))
        }
        _ = try AmigaText.encode(name)
        return name
    }

    static func split(dir path: String) -> (dir: String, name: String) {
        guard let cut = path.lastIndex(where: { $0 == "/" || $0 == ":" }) else { return ("", path) }
        return (String(path[...cut]), String(path[path.index(after: cut)...]))
    }

    /// `Rename` within the same drawer. Refuses a source it could not also
    /// delete, and a new name that does not pass `checkedName`.
    static func renameCommand(_ path: String, to newName: String) throws -> String {
        _ = try deleteCommand(for: path)                    // same rules for the old name
        let (dir, old) = split(dir: path)
        let name = try checkedName(newName)
        guard name != old else {
            throw AmigaWireError.refused(Language.t("that is its name already", "so heißt es schon"))
        }
        return "Rename \"\(path)\" \"\(dir)\(name)\""
    }

    static func makeDirCommand(in dir: String, _ name: String) throws -> String {
        let name = try checkedName(name)
        guard dir.contains(":"), !dir.contains(where: { patternCharacters.contains($0) }) else {
            throw AmigaWireError.refused(Language.t("no drawer can be made here", "hier lässt sich kein Ordner anlegen"))
        }
        return "MakeDir \"\(dir.hasSuffix(":") || dir.hasSuffix("/") ? dir : dir + "/")\(name)\""
    }

    private func shell(_ command: String, _ verb: String) async throws {
        let (rc, out) = try await exec(command, deadline: 30)
        guard rc == 0 else {
            let said = out.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AmigaWireError.refused(said.isEmpty ? "\(verb): rc \(rc)" : said)
        }
    }

    /// Give a file or drawer another name in the same drawer.
    public func rename(_ path: String, to newName: String) async throws {
        try await shell(try Self.renameCommand(path, to: newName), "Rename")
    }

    /// Make a drawer `name` in `dir`.
    public func makeDir(in dir: String, _ name: String) async throws {
        try await shell(try Self.makeDirCommand(in: dir, name), "MakeDir")
    }
}
