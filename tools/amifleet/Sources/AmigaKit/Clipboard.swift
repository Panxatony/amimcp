// Clipboard.swift — text between the Mac's clipboard and the Amiga's.
//
// Only when asked: nothing copied on the Mac reaches an Amiga by itself, so a
// password in the clipboard stays where it is.

import Foundation

public enum ClipText {
    /// What one CLIPPUT carries; the agent takes a command of up to 8 KiB.
    public static let limit = 8000

    /// Mac text as the Amiga wants it: one LF at the end of a line, Latin-1.
    /// Throws for a character the Amiga has no byte for, and for too much.
    public static func forAmiga(_ text: String) throws -> Data {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n")
        // What a Mac writes for the user and Latin-1 has another sign for.
        let plain = lines.unicodeScalars.map { u -> String in
            switch u {
            case "\u{2018}", "\u{2019}", "\u{201A}": return "'"
            case "\u{201C}", "\u{201D}", "\u{201E}": return "\""
            case "\u{2013}", "\u{2014}": return "-"
            case "\u{2026}": return "..."
            case "\u{00A0}", "\u{202F}": return " "
            case "\0": return ""
            default: return String(u)
            }
        }.joined()
        guard !plain.isEmpty else {
            throw AmigaWireError.refused(Language.t("there is no text to send", "es gibt keinen Text zum Senden"))
        }
        let data = try AmigaText.encode(plain)
        guard data.count <= limit else {
            throw AmigaWireError.refused(Language.t(
                "the text has \(data.count) characters; \(limit) fit in one go",
                "der Text hat \(data.count) Zeichen; \(limit) passen auf einmal"))
        }
        return data
    }

    /// Amiga text for the Mac: Latin-1, without control characters other than
    /// line ends and tabs.
    public static func fromAmiga(_ data: Data) -> String {
        AmigaText.decode(data.filter { $0 == 10 || $0 == 9 || ($0 >= 32 && !(0x7F...0x9F).contains($0)) })
    }
}

extension InputEvent {
    /// Right Amiga and a letter, the Amiga's Command key: V pastes, C copies.
    /// The letters sit on the same keys in every keymap that matters here.
    public static func rightAmiga(_ letter: Character) -> [InputEvent] {
        let codes: [Character: UInt8] = ["x": 0x32, "c": 0x33, "v": 0x34]
        guard let code = codes[letter] else { return [] }
        return [.chord(code, true, 0x0080), .chord(code, false, 0x0080)]
    }
}

extension AgentVersion {
    public static let clipboard = AgentVersion(0, 20)
}

extension AmigaClient {
    static let cmdClipGet: UInt8 = 0x20
    static let cmdClipPut: UInt8 = 0x21

    /// The text on the Amiga's clipboard; empty if there is none (agent 0.20).
    public func clipboardText() async throws -> String {
        ClipText.fromAmiga(try await clip(Self.cmdClipGet, Data()))
    }

    /// Put text on the Amiga's clipboard in place of what is there (agent 0.20).
    public func setClipboard(_ text: String) async throws {
        _ = try await clip(Self.cmdClipPut, try ClipText.forAmiga(text))
    }

    private func clip(_ code: UInt8, _ payload: Data) async throws -> Data {
        try await Task.detached(priority: .userInitiated) { try request(code, payload, timeout: 15) }.value
    }
}
