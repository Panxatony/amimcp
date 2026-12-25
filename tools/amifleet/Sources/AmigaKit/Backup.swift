// Backup.swift — drawers of an Amiga copied to the Mac, one dated state per run.
//
// A state is a folder: `manifest.json` and, under `files/`, the files as they
// were, the volume or assign as the first folder ("S:Startup-Sequence" is
// files/S/Startup-Sequence). A file that has not changed since the state before
// is not fetched again: it becomes a hard link to that one, so every state is
// whole by itself and costs only what changed. Date and protection bits, which
// the Mac's file system cannot hold, are in the manifest.

import Foundation

public struct BackupManifest: Codable, Equatable, Sendable {
    public struct File: Codable, Equatable, Sendable {
        public var size: Int
        public var date: String             // as LIST gives it
        public var protection: String
        public init(size: Int, date: String, protection: String) {
            self.size = size; self.date = date; self.protection = protection
        }
    }
    public var machine: String
    public var taken: Date
    public var roots: [String]
    /// By the Amiga's path.
    public var files: [String: File] = [:]
    /// What could not be read, and why. None of it is in `files`.
    public var failed: [String: String] = [:]

    public init(machine: String, taken: Date, roots: [String]) {
        self.machine = machine; self.taken = taken; self.roots = roots
    }

    public var bytes: Int { files.values.reduce(0) { $0 + $1.size } }
}

/// What changed from one state to the next.
public struct BackupDiff: Equatable, Sendable {
    public var new: [String] = [], changed: [String] = [], gone: [String] = []
    public var isEmpty: Bool { new.isEmpty && changed.isEmpty && gone.isEmpty }

    public init(from old: BackupManifest?, to now: BackupManifest) {
        guard let old else { new = now.files.keys.sorted(by: Self.order); return }
        func under(_ path: String, _ dirs: some Sequence<String>) -> Bool {
            dirs.contains { path.lowercased().hasPrefix($0.lowercased()) }
        }
        for (path, file) in now.files {
            if let was = old.files[path] { if was != file { changed.append(path) } } else { new.append(path) }
        }
        // A drawer no longer backed up has not gone, and neither has what
        // could not be read this time.
        for path in old.files.keys where now.files[path] == nil {
            if under(path, now.roots), !under(path, now.failed.keys) { gone.append(path) }
        }
        new.sort(by: Self.order); changed.sort(by: Self.order); gone.sort(by: Self.order)
    }

    private static func order(_ a: String, _ b: String) -> Bool { a.lowercased() < b.lowercased() }
}

public struct BackupState: Identifiable, Equatable, Sendable {
    public let url: URL
    public let manifest: BackupManifest
    public var id: URL { url }

    /// Where a file of this state lies on the Mac; nil if the state has none
    /// by that name.
    public func file(_ path: String) -> URL? {
        guard manifest.files[path] != nil, let rel = BackupStore.relative(path) else { return nil }
        return url.appendingPathComponent("files").appendingPathComponent(rel)
    }
}

public struct BackupProgress: Sendable {
    public var done = 0, total = 0          // files; total is 0 while still listing
    public var current = ""
    public var fetched = 0, kept = 0
}

public enum BackupStore {
    /// "S:Devs/x" → "S/Devs/x". Nil for a name that could leave the folder.
    public static func relative(_ path: String) -> String? {
        guard let colon = path.firstIndex(of: ":"), colon != path.startIndex else { return nil }
        let parts = [String(path[..<colon])] + path[path.index(after: colon)...].split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") && !$0.contains(":") }) else { return nil }
        return parts.joined(separator: "/")
    }

    /// "S:" and "Work:Tools" from what the user typed: "s:, Work:Tools/".
    public static func roots(from text: String) -> [String] {
        var out: [String] = []
        for piece in text.split(whereSeparator: { $0 == "," || $0.isNewline }) {
            var root = piece.trimmingCharacters(in: .whitespaces)
            while root.hasSuffix("/") { root.removeLast() }
            guard root.contains(":"), relativeRoot(root) != nil,
                  !out.contains(where: { $0.lowercased() == root.lowercased() }) else { continue }
            out.append(root)
        }
        return out
    }
    private static func relativeRoot(_ root: String) -> String? { relative(root.hasSuffix(":") ? root + "x" : root) }

    public static func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix(":") ? dir + name : dir + "/" + name
    }

    /// A folder name that sorts by time and is legal everywhere.
    public static func name(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: date)
    }

    /// The whole states in `dir`, newest first. Unfinished ones are left out.
    public static func states(in dir: URL) -> [BackupState] {
        let found = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return found.compactMap { url -> BackupState? in
            guard !url.lastPathComponent.hasPrefix("."),
                  let data = try? Data(contentsOf: url.appendingPathComponent("manifest.json")),
                  let manifest = try? decoder.decode(BackupManifest.self, from: data) else { return nil }
            return BackupState(url: url, manifest: manifest)
        }
        .sorted { $0.manifest.taken > $1.manifest.taken }
    }

    /// Every file under `roots`. Links are not followed. What cannot be listed
    /// goes to `failed` and the walk goes on.
    static func walk(_ roots: [String], list: (String) async throws -> [AmigaDirEntry],
                     found: (Int) -> Void) async throws -> (files: [String: BackupManifest.File], failed: [String: String]) {
        var files: [String: BackupManifest.File] = [:], failed: [String: String] = [:]
        var queue = roots.map { ($0, 0) }
        while !queue.isEmpty {
            try Task.checkCancellation()
            let (dir, depth) = queue.removeFirst()
            do {
                for e in try await list(dir) where !e.isLink {
                    let path = join(dir, e.name)
                    guard relative(path) != nil else { failed[path] = "name cannot be kept on the Mac"; continue }
                    if e.isDir {
                        if depth < 40 { queue.append((path, depth + 1)) } else { failed[path] = "nested too deep" }
                    } else {
                        files[path] = .init(size: e.size, date: e.date, protection: e.protection)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                failed[dir] = error.localizedDescription
            }
            found(files.count)
        }
        return (files, failed)
    }

    /// One run. `fetch` gets a path and its size. Throws only when cancelled or
    /// when the Mac's side fails; a file the Amiga will not give is noted in
    /// the manifest. A run that is cancelled leaves nothing behind.
    public static func run(machine: String, roots: [String], into dir: URL, previous: BackupState?,
                           now: Date = Date(),
                           list: (String) async throws -> [AmigaDirEntry],
                           fetch: (String, Int) async throws -> Data,
                           between: () async -> Void = {},
                           progress: (BackupProgress) -> Void) async throws -> BackupState {
        let fm = FileManager.default
        var p = BackupProgress()
        var manifest = BackupManifest(machine: machine, taken: now, roots: roots)
        let walked = try await walk(roots, list: list) { p.done = $0; progress(p) }
        manifest.failed = walked.failed

        let final = dir.appendingPathComponent(name(for: now))
        let work = dir.appendingPathComponent("." + name(for: now) + ".partial")
        try? fm.removeItem(at: work)
        try fm.createDirectory(at: work.appendingPathComponent("files"), withIntermediateDirectories: true)
        do {
            p = BackupProgress(done: 0, total: walked.files.count)
            for path in walked.files.keys.sorted() {
                try Task.checkCancellation()
                guard let meta = walked.files[path], let rel = relative(path) else { continue }
                p.current = path; progress(p)
                let target = work.appendingPathComponent("files").appendingPathComponent(rel)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let old = previous, old.manifest.files[path] == meta, let have = old.file(path),
                   (try? fm.attributesOfItem(atPath: have.path)[.size] as? Int) == meta.size {
                    do { try fm.linkItem(at: have, to: target) } catch { try fm.copyItem(at: have, to: target) }
                    manifest.files[path] = meta
                    p.kept += 1
                } else {
                    do {
                        let data = try await fetch(path, meta.size)
                        try data.write(to: target)
                        // What arrived is what counts, if the file grew meanwhile.
                        manifest.files[path] = .init(size: data.count, date: meta.date, protection: meta.protection)
                        p.fetched += 1
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let error as AmigaWireError {
                        manifest.failed[path] = error.localizedDescription
                    }
                    await between()
                }
                p.done += 1; progress(p)
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(manifest).write(to: work.appendingPathComponent("manifest.json"))
            try fm.moveItem(at: work, to: final)
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
        return BackupState(url: final, manifest: manifest)
    }
}

extension AmigaClient {
    /// Back up `roots` into `dir`. A live view of this Amiga gets its turns
    /// between the files.
    public func backUp(machine: String, roots: [String], into dir: URL, previous: BackupState?,
                       progress: @escaping @Sendable (BackupProgress) -> Void) async throws -> BackupState {
        let lane = await Lane.of(self)
        await lane.began()
        do {
            let state = try await BackupStore.run(
                machine: machine, roots: roots, into: dir, previous: previous,
                list: { try await self.listDir($0) },
                fetch: { try await self.download($0, size: $1, chunk: 1 << 20) },
                between: { await lane.breathe() },
                progress: progress)
            await lane.ended()
            return state
        } catch {
            await lane.ended()
            throw error
        }
    }
}

extension AmigaClient {
    /// Put one file of a state back where it came from, with its protection
    /// bits. The date becomes that of the restoring.
    public func restore(_ path: String, from state: BackupState) async throws {
        guard let url = state.file(path), let meta = state.manifest.files[path] else {
            throw AmigaWireError.refused(Language.t("this state has no \(path)", "dieser Stand enthält \(path) nicht"))
        }
        try await sendFile(path, try Data(contentsOf: url))
        let bits = meta.protection.filter { $0 != "-" && $0 != "a" }
        if !bits.isEmpty { _ = try? await exec("Protect \(Self.quoted(path)) \(bits)", deadline: 10) }
    }
}
