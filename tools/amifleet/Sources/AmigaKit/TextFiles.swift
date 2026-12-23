// TextFiles.swift — loading and saving text files on the Amiga, carefully
// enough for S:Startup-Sequence: a bad write there can keep it from booting.

import Foundation

public struct AmigaTextFile: Sendable {
    public let path: String
    /// Line ends are always "\n" here if the file uses one kind throughout.
    public let text: String
    /// The bytes on the Amiga; nil if the file does not exist yet.
    let original: Data?
    let crlf: Bool

    public var isNew: Bool { original == nil }

    init(path: String, original: Data?) {
        self.path = path
        self.original = original
        let bytes = [UInt8](original ?? Data())
        crlf = bytes.contains(10) && bytes.indices.allSatisfy { bytes[$0] != 10 || ($0 > 0 && bytes[$0 - 1] == 13) }
        let raw = AmigaText.decode(bytes)
        text = crlf ? raw.replacingOccurrences(of: "\r\n", with: "\n") : raw
    }

    /// The edited text as this file's bytes.
    func encode(_ edited: String) throws -> Data {
        var s = edited
        // Text pasted from elsewhere may bring its own line ends.
        if crlf || original?.contains(13) != true { s = s.replacingOccurrences(of: "\r\n", with: "\n") }
        if crlf { s = s.replacingOccurrences(of: "\n", with: "\r\n") }
        return try AmigaText.encode(s)
    }
}

public enum AmigaTextFileError: LocalizedError, Equatable {
    case notText, tooLarge
    case changed                        // on the Amiga, since it was loaded
    case backupFailed(String)           // nothing has been overwritten
    case writeFailed(String, restored: Bool)

    public var errorDescription: String? {
        switch self {
        case .notText: return Language.t("This is not a text file.", "Das ist keine Textdatei.")
        case .tooLarge: return Language.t("Too large to edit here (more than 1 MB).", "Zu groß zum Bearbeiten (über 1 MB).")
        case .changed: return Language.t("The file has changed on the Amiga.", "Die Datei wurde auf dem Amiga geändert.")
        case .backupFailed(let why):
            return Language.t("Not saved, the backup copy failed: \(why)", "Nicht gesichert, die Sicherungskopie schlug fehl: \(why)")
        case .writeFailed(let why, true):
            return Language.t("Not saved, the old version is back in place: \(why)", "Nicht gesichert, die alte Fassung ist wiederhergestellt: \(why)")
        case .writeFailed(let why, false):
            return Language.t("The file on the Amiga may be damaged. Save again before restarting it: \(why)",
                              "Die Datei auf dem Amiga ist womöglich beschädigt. Sichere erneut, bevor du ihn neu startest: \(why)")
        }
    }
}

extension AmigaClient {
    public static let maxTextSize = 1 << 20

    /// Load a text file. One that does not exist comes back empty, to be created.
    public func loadText(_ path: String) async throws -> AmigaTextFile {
        let data = try await contents(path)
        if let data {
            guard data.count <= Self.maxTextSize else { throw AmigaTextFileError.tooLarge }
            guard !data.contains(0) else { throw AmigaTextFileError.notText }
        }
        return AmigaTextFile(path: path, original: data)
    }

    /// Save `text`, checking what arrived.
    ///
    /// Throws `.changed` if the file is no longer the one that was loaded,
    /// unless `force`. With `backup`, the version being replaced is first
    /// copied to `backupPath(for:)`.
    public func saveText(_ file: AmigaTextFile, _ text: String,
                         backup: Bool, force: Bool = false) async throws -> AmigaTextFile {
        let data = try file.encode(text)                        // before touching anything
        let current = try await contents(file.path)
        if current != file.original && !force { throw AmigaTextFileError.changed }

        if backup, let current {
            let copy = Self.backupPath(for: file.path)
            do {
                try await putFile(copy, current)
                guard try await contents(copy) == current else { throw AmigaWireError.refused(copy) }
            } catch { throw AmigaTextFileError.backupFailed(error.localizedDescription) }
        }

        let bits = await protection(of: file.path)
        do {
            try await putFile(file.path, data)
            guard try await contents(file.path) == data else {
                throw AmigaWireError.refused(Language.t("it reads back differently", "sie liest sich anders zurück"))
            }
        } catch {
            // PUT empties the file before it writes, so put the old one back.
            var restored = false
            if let current {
                try? await putFile(file.path, current)
                restored = (try? await contents(file.path)) == current
            }
            throw AmigaTextFileError.writeFailed(error.localizedDescription, restored: restored)
        }
        // Rewriting may drop the script bit; "archived" is meant to clear.
        if let bits, let now = await protection(of: file.path), now != bits {
            _ = try? await exec("Protect \(Self.quoted(file.path)) \(bits)", deadline: 5)
        }
        return AmigaTextFile(path: file.path, original: data)
    }

    /// "S:Startup-Sequence" → "S:Startup-Sequence.amifleet". Kept within the 30
    /// characters FFS allows; it would cut a longer name, perhaps to the original's.
    public static func backupPath(for path: String) -> String {
        let (dir, name) = split(path)
        return dir + name.prefix(21) + ".amifleet"
    }

    /// The file's bytes, or nil if there is no such file.
    private func contents(_ path: String) async throws -> Data? {
        do { return try await getFile(path) }
        catch AmigaWireError.refused(let msg) where msg.contains("DOS error 205") { return nil }
    }

    /// Protection flags as Protect takes them, e.g. "srwed", without "a".
    private func protection(of path: String) async -> String? {
        let (dir, name) = Self.split(path)
        let folder = dir.hasSuffix("/") ? String(dir.dropLast()) : dir
        guard let entry = try? await listDir(folder).first(where: { $0.name.lowercased() == name.lowercased() })
        else { return nil }
        let bits = entry.protection.filter { $0 != "-" && $0 != "a" }
        return bits.isEmpty ? nil : bits
    }

    private static func split(_ path: String) -> (dir: String, name: String) {
        guard let cut = path.lastIndex(where: { $0 == "/" || $0 == ":" }) else { return ("", path) }
        return (String(path[...cut]), String(path[path.index(after: cut)...]))
    }

    /// AmigaDOS escapes with "*" inside quotes.
    static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "*", with: "**").replacingOccurrences(of: "\"", with: "*\"") + "\""
    }
}
