// UploadPlan.swift — what sending files from the Mac into an Amiga drawer would
// do: which go, which would replace something, and which cannot be sent.

import Foundation

public struct UploadPlan: Sendable {
    public struct Item: Sendable, Equatable {
        public let source: URL
        public let name: String
        /// The file on the Amiga this one would replace.
        public let replaces: String?
    }
    public private(set) var items: [Item] = []
    /// Why some of them cannot be sent, one line each.
    public private(set) var problems: [String] = []

    public var replacing: [Item] { items.filter { $0.replaces != nil } }

    public init(_ urls: [URL], into entries: [AmigaDirEntry]) {
        // AmigaDOS ignores case, and the older file systems cut a name off
        // after 30 characters, so a longer one can hit a file by its beginning.
        func key(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }
        var there: [String: AmigaDirEntry] = [:]
        for e in entries { there[key(e.name)] = e }
        var taken = Set<String>()

        for url in urls {
            let name = url.lastPathComponent.precomposedStringWithCanonicalMapping
            let short = String(key(name).prefix(30))
            let old = there[key(name)] ?? there[short]
            var isDir: ObjCBool = false
            if !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) {
                problems.append(Language.t("\(name): not found on the Mac", "\(name): auf dem Mac nicht gefunden"))
            } else if isDir.boolValue {
                problems.append(Language.t("\(name): folders can’t be uploaded", "\(name): Ordner lassen sich nicht hochladen"))
            } else if name.contains(":") {
                problems.append(Language.t("\(name): the Amiga allows no “:” in names", "\(name): „:“ ist auf dem Amiga im Namen nicht erlaubt"))
            } else if (try? AmigaText.encode(name)) == nil {
                problems.append(Language.t("\(name): the name has characters the Amiga lacks",
                                           "\(name): Der Name enthält Zeichen, die der Amiga nicht kennt"))
            } else if let old, old.isDir {
                problems.append(Language.t("\(name): there is a drawer of that name", "\(name): Es gibt schon einen Ordner mit diesem Namen"))
            } else if !taken.insert(short).inserted {
                problems.append(Language.t("\(name): another of the files would get the same name",
                                           "\(name): Eine andere der Dateien bekäme denselben Namen"))
            } else {
                items.append(Item(source: url, name: name, replaces: old?.name))
            }
        }
    }
}
