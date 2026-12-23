// FileTail.swift — follow a growing text file on the Amiga, a log for instance,
// fetching only what is new.

import Foundation

public actor FileTail {
    /// How much is kept for display: the end of the file.
    static let maxShown = 256 * 1024
    /// Real reads reach back this far: to see that the file is still the same
    /// one, and because reads under 32 KB are unreliable on some SD drivers.
    static let overlap = 32 * 1024
    static let probe = 64

    public nonisolated let path: String
    private let client: AmigaClient
    private var started = false
    private var position = 0            // how far the file has been read
    private var last = Data()           // the bytes just before `position`
    private var shown = Data()

    public init(client: AmigaClient, path: String) { self.client = client; self.path = path }

    /// The text to show if it changed since the last call, else nil. Throws
    /// while the file can't be read; just call again later.
    public func poll() async throws -> String? {
        guard started else {
            try await start(at: try await size())
            started = true
            return text
        }
        // An idle log costs a few bytes: is there anything after what we know?
        let known = last.suffix(Self.probe)
        let peek = try await read(position - known.count, known.count + 1)
        if let peek, peek == known { return nil }

        let from = position - last.count
        guard let data = try await read(from, last.count + Self.maxShown),
              data.count >= last.count, data.prefix(last.count) == last else {
            // Shorter or different: written anew. What was there stays visible.
            let size = try await size()
            let before = shown
            try await start(at: size)
            let line = "--- \(Language.t("file started over", "Datei neu begonnen")) ---\n"
            let gap = before.isEmpty || before.last == 10 ? "" : "\n"
            shown = before + AmigaText.encodeDropping(gap + line) + shown
            trim()
            return text
        }
        let new = data.dropFirst(last.count)
        guard !new.isEmpty else { return nil }                  // the probe misread
        take(Data(new))
        return text
    }

    /// Empty the display, not the file.
    public func clear() { shown = Data() }

    private func start(at size: Int) async throws {
        let from = max(0, size - Self.maxShown)
        // Twice as much: it may have grown since it was listed.
        let data = try await read(from, 2 * Self.maxShown) ?? Data()
        let odd = data.reduce(0) { $0 + ($1 < 32 && !(7...13).contains($1) && $1 != 27 ? 1 : 0) }
        guard odd * 10 <= data.count else { throw AmigaTextFileError.notText }
        position = from; last = Data(); shown = Data()
        take(data)
        if from > 0, let end = shown.firstIndex(of: 10) { shown = Data(shown[(end + 1)...]) }
    }

    private func take(_ new: Data) {
        position += new.count
        last = Data((last + new).suffix(Self.overlap))
        shown += new
        trim()
    }

    /// Drop whole lines from the top.
    private func trim() {
        guard shown.count > Self.maxShown else { return }
        let rest = shown.suffix(Self.maxShown)
        let cut = rest.firstIndex(of: 10).map { $0 + 1 } ?? rest.startIndex
        shown = Data(rest[cut...])
    }

    /// nil if the file ends before `offset`.
    private func read(_ offset: Int, _ length: Int) async throws -> Data? {
        do { return try await client.getRange(path, offset: offset, length: length, timeout: 60) }
        catch AmigaWireError.refused(let why) where why.contains("seek past end") { return nil }
    }

    /// As listed; 0 if it isn't, then opening the file will say why.
    private func size() async throws -> Int {
        let (dir, name) = AmigaClient.split(path)
        let folder = dir.hasSuffix("/") ? String(dir.dropLast()) : dir
        return try await client.listDir(folder).first { $0.name.lowercased() == name.lowercased() }?.size ?? 0
    }

    private var text: String { Self.readable(shown) }

    /// Without colour codes and other control characters.
    static func readable(_ data: Data) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(data.count)
        let bytes = [UInt8](data)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]; i += 1
            if b == 0x9B || (b == 27 && i < bytes.count && bytes[i] == UInt8(ascii: "[")) {
                if b == 27 { i += 1 }
                while i < bytes.count, (0x20...0x3F).contains(bytes[i]) { i += 1 }
                if i < bytes.count, (0x40...0x7E).contains(bytes[i]) { i += 1 }
            } else if b == 9 || b == 10 || (b >= 32 && !(0x7F...0x9F).contains(b)) { out.append(b) }
        }
        return AmigaText.decode(out)
    }
}
