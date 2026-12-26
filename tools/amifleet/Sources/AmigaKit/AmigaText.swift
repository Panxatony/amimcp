// AmigaText.swift — text on the wire is ISO-8859-1, the Amiga's own charset.
//
// Decoding it as UTF-8 turns every umlaut into U+FFFD, and a path that made
// that round trip no longer names the file it came from.

import Foundation

public enum AmigaText {
    /// Every byte is a valid Latin-1 character, so this never fails or loses.
    public static func decode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var s = String.UnicodeScalarView()
        for b in bytes { s.append(Unicode.Scalar(b)) }
        return String(s)
    }

    /// Text → Latin-1 bytes. Throws on a character the Amiga has no byte for,
    /// rather than quietly sending a different path or command.
    public static func encode(_ text: String) throws -> Data {
        var out = Data()
        // Compose first: macOS file names arrive as "u" + combining diaeresis.
        for u in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            guard u.value <= 0xFF else { throw AmigaWireError.unencodable(Character(u)) }
            out.append(UInt8(u.value))
        }
        return out
    }

    /// For typed text, where dropping an unmappable character is acceptable.
    public static func encodeDropping(_ text: String) -> [UInt8] {
        text.precomposedStringWithCanonicalMapping.unicodeScalars
            .compactMap { $0.value <= 0xFF ? UInt8($0.value) : nil }
    }

    /// What a console would show of a program's output, as plain text: colour
    /// and style codes are dropped, and the few cursor moves programs use for
    /// a progress display (carriage return, cursor right and left, erase to
    /// the end of the line, backspace) are carried out, so that a line a
    /// program wrote over several times reads as it stood at the end.
    public static func console(_ text: String) -> String {
        var lines: [[Unicode.Scalar]] = [[]], col = 0
        func put(_ u: Unicode.Scalar) {
            var line = lines[lines.count - 1]
            while line.count < col { line.append(" ") }
            if col < line.count { line[col] = u } else { line.append(u) }
            lines[lines.count - 1] = line
            col += 1
        }
        let all = Array(text.unicodeScalars)
        var i = 0
        while i < all.count {
            let u = all[i]; i += 1
            let csi = u.value == 0x9B || (u.value == 27 && i < all.count && all[i] == "[")
            if csi {
                if u.value == 27 { i += 1 }
                var params = ""
                while i < all.count, (0x20...0x3F).contains(all[i].value) { params.unicodeScalars.append(all[i]); i += 1 }
                guard i < all.count, (0x40...0x7E).contains(all[i].value) else { continue }
                let final = all[i]; i += 1
                let n = max(1, Int(params.prefix { $0.isNumber }) ?? 1)
                switch final {
                case "C": col = min(col + n, 500)
                case "D": col = max(0, col - n)
                case "K": if col < lines[lines.count - 1].count { lines[lines.count - 1].removeSubrange(col...) }
                default: break
                }
            } else if u.value == 27 {
                if i < all.count, (0x40...0x7E).contains(all[i].value) { i += 1 }     // ESC c and the like
            } else if u == "\n" { lines.append([]); col = 0 }
            else if u == "\r" { col = 0 }
            else if u.value == 8 { col = max(0, col - 1) }
            else if u == "\t" || (u.value >= 32 && !(0x7F...0x9F).contains(u.value)) { put(u) }
        }
        return lines.map { line -> String in
            var line = line
            while line.last == " " { line.removeLast() }
            var s = String.UnicodeScalarView(); s.append(contentsOf: line)
            return String(s)
        }.joined(separator: "\n")
    }
}
