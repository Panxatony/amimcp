// Packages.swift — what the package manager amipkg has installed, read from its
// receipts. Their format is documented for other tools in amipkg's RECEIPTS.md;
// its rules: only read, skip what doesn't parse, expect more fields and lines.

import Foundation

public struct AmigaPackage: Identifiable, Equatable, Sendable {
    public let id: String
    public let version: String         // "" if unknown

    /// "id|version|indexVersion|installEpoch", "#" starts a header line.
    static func parse(_ text: String) -> [AmigaPackage] {
        var seen: Set<String> = []
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let f = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard !line.hasPrefix("#"), f.count >= 2, isID(f[0]), seen.insert(f[0]).inserted else { return nil }
            return AmigaPackage(id: f[0], version: f[1] == "-" ? "" : f[1])
        }
        .sorted { $0.id < $1.id }
    }

    /// The id becomes part of a file name, so nothing but the documented letters.
    static func isID(_ s: String) -> Bool {
        !s.isEmpty && s.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || "._-".contains($0) }
    }
}

public struct AmigaPackageList: Equatable, Sendable {
    /// Where amipkg lives, ending in ":" or "/".
    public let home: String
    public let packages: [AmigaPackage]
}

extension AmigaClient {
    /// What amipkg has installed, or nil if it isn't found. Its plain setup leaves
    /// no trace outside its own drawer; `drawer` is for that.
    public func packages(drawer: String = "") async throws -> AmigaPackageList? {
        let own = drawer.trimmingCharacters(in: .whitespaces)
        var homes = ["AMIPKG:", "AMIGAIMAGER:"]
        if !own.isEmpty {
            homes = [own.hasSuffix(":") || own.hasSuffix("/") ? own : own + "/"]
            // Perhaps the program was named rather than its drawer.
            let above = Self.split(own).dir
            if !above.isEmpty, above != own { homes.append(above) }
        }
        for home in homes {
            if let text = try await receipt(home + "db/installed.txt") {
                return AmigaPackageList(home: home, packages: AmigaPackage.parse(text))
            }
        }
        return nil
    }

    /// The files a package put on the disk.
    public func files(of package: AmigaPackage, in list: AmigaPackageList) async throws -> [String] {
        guard AmigaPackage.isID(package.id), let text = try await receipt("\(list.home)db/files/\(package.id).files") else { return [] }
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let path = line.prefix { $0 != "|" }.trimmingCharacters(in: .whitespaces)
            return path.isEmpty || path.hasPrefix("#") ? nil : path
        }
    }

    /// Package id → newer version, by asking amipkg, whose rules for comparing
    /// versions are its own. It uses the catalog of the last "amipkg update".
    public func packageUpdates(in list: AmigaPackageList) async throws -> [String: String] {
        let (rc, out) = try await exec(Self.quoted(list.home + "amipkg") + " check", deadline: 90)
        guard rc == 0 else { throw AmigaWireError.refused(out.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return Self.updates(out)
    }

    /// "amiagent                 0.17.0 -> 0.17.1"
    static func updates(_ out: String) -> [String: String] {
        var found: [String: String] = [:]
        for line in out.split(whereSeparator: \.isNewline) {
            let sides = String(line).components(separatedBy: " -> ")
            guard sides.count == 2, let id = sides[0].split(separator: " ").first.map(String.init), AmigaPackage.isID(id) else { continue }
            found[id] = sides[1].trimmingCharacters(in: .whitespaces)
        }
        return found
    }

    /// nil: no such file, drawer (205, 204) or assign (218), or a file where
    /// the path wants a drawer (212).
    private func receipt(_ path: String) async throws -> String? {
        do { return AmigaText.decode(try await getFile(path)) }
        catch AmigaWireError.refused(let why) where ["204", "205", "212", "218"].contains(where: { why.contains("DOS error \($0)") }) { return nil }
    }
}
