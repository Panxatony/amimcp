// FillLevels.swift — how full memory and drives are, read from what the
// AmigaDOS commands Avail and Info print. Their headings are translated and
// their layout differs between versions, so only the figures count, and a line
// that doesn't add up is left out rather than guessed at.

import Foundation

/// Installed memory in bytes. What is free comes with every INFO.
public struct AmigaMemory: Equatable, Sendable {
    public var chip = 0
    public var fast = 0

    /// "chip  1273000  824152  2097152  1200000": free, in use, all, largest piece.
    static func parse(_ avail: String) -> AmigaMemory? {
        var out = AmigaMemory()
        for line in avail.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 4, let free = count(words[1]), let used = count(words[2]), let all = count(words[3]),
                  all > 0, abs(free + used - all) <= all / 50 else { continue }
            let kind = words[0].lowercased()
            if kind.hasPrefix("chip") { out.chip = all } else if kind.hasPrefix("fast") { out.fast = all }
        }
        return out.chip > 0 ? out : nil
    }

    /// A whole number, perhaps with separators as in 2.097.152.
    static func count(_ s: String) -> Int? {
        let digits = s.filter { !".,'".contains($0) }
        return digits.isEmpty || !digits.allSatisfy { ("0"..."9").contains($0) } ? nil : Int(digits)
    }
}

/// One mounted drive with a disk in it.
public struct AmigaFill: Identifiable, Equatable, Sendable {
    public var id: String { drive }
    public let drive: String           // "DH0", without the colon
    public let volume: String          // "" if it can't be told apart
    public let bytes: Int64            // rounded: Info itself rounds
    public let used: Double            // 0…1

    public var free: Int64 { Int64(Double(bytes) * (1 - used)) }

    /// "DH0:  500M  401234  622766  39%  0  Read/Write  Work"; OS 3.2 has no colon.
    static func parse(_ info: String, volumes: [String]) -> [AmigaFill] {
        info.split(whereSeparator: \.isNewline).compactMap { line in
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 6, words[0] != ":", let bytes = size(words[1]),
                  let used = AmigaMemory.count(words[2]), let free = AmigaMemory.count(words[3]), used + free > 0,
                  words[4].hasSuffix("%"), let percent = Int(words[4].dropLast()) else { return nil }
            let part = Double(used) / Double(used + free)
            guard abs(part * 100 - Double(percent)) <= 2 else { return nil }
            // After the status, itself one or two words, comes the name.
            let rest = " " + words[6...].joined(separator: " ") + " "
            let name = volumes.filter { !$0.isEmpty && rest.contains(" \($0) ") }.max { $0.count < $1.count }
            return AmigaFill(drive: words[0].hasSuffix(":") ? String(words[0].dropLast()) : words[0], volume: name ?? "", bytes: bytes, used: part)
        }
    }

    /// "837K", "1.2G" or "1,2G".
    static func size(_ s: String) -> Int64? {
        guard let unit = s.last, let power = ["K": 1, "M": 2, "G": 3, "T": 4][unit.uppercased()],
              let n = Double(s.dropLast().replacingOccurrences(of: ",", with: ".")), n >= 0 else { return nil }
        return Int64(n * pow(1024, Double(power)))
    }
}

extension AmigaClient {
    /// nil if Avail prints something unfamiliar. Throws while another command runs.
    public func memory() async throws -> AmigaMemory? { AmigaMemory.parse(try await exec("Avail", deadline: 5).1) }

    /// `volumes`: the names from INFO, to recognise them in the output.
    public func fillLevels(volumes: [String]) async throws -> [AmigaFill] {
        let (rc, out) = try await exec("Info", deadline: 15)
        let found = AmigaFill.parse(out, volumes: volumes)
        // Percentages but no drive: a layout we don't know. Say so.
        if found.isEmpty, rc != 0 || out.contains("%") {
            throw AmigaWireError.refused(Language.t("the output of Info could not be read", "die Ausgabe von Info war nicht lesbar"))
        }
        return found
    }
}
