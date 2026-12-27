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

/// What putting a whole state back would do: the files that are missing on
/// the Amiga or differ from the state. Nothing is ever deleted there.
public struct RestorePlan: Equatable, Sendable {
    /// Missing or different on the Amiga, in the order they are sent.
    public var send: [String] = []
    public var missing = 0
    public var same = 0
    /// On the Amiga under the state's drawers but not in the state. Left alone.
    public var extra: [String] = []
    public var bytes = 0
    /// Those of `send` that were changed on the Amiga after the state was
    /// taken, or whose date cannot be read: putting them back loses work.
    public var newer: [String] = []
    private var sizes: [String: Int] = [:]

    /// The same plan without the files that are newer on the Amiga.
    public var sparingNewer: RestorePlan {
        var p = self
        let spared = Set(newer)
        p.send.removeAll { spared.contains($0) }
        p.bytes -= newer.reduce(0) { $0 + (sizes[$1] ?? 0) }
        p.newer = []
        return p
    }

    public init(state: BackupManifest, now: [String: BackupManifest.File]) {
        func bits(_ f: BackupManifest.File) -> String { f.protection.filter { $0 != "a" && $0 != "-" } }
        // The Amiga does not tell "s:x" from "S:X".
        let there = Dictionary(now.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        for (path, file) in state.files {
            if let has = there[path.lowercased()] {
                if has.size == file.size, has.date == file.date, bits(has) == bits(file) { same += 1; continue }
                if has.date != file.date {
                    let theirs = AmigaDirEntry.when(has.date), ours = AmigaDirEntry.when(file.date)
                    if theirs == nil || ours == nil || theirs! > ours! { newer.append(path) }
                }
            } else {
                missing += 1
            }
            send.append(path); bytes += file.size; sizes[path] = file.size
        }
        let kept = Set(state.files.keys.map { $0.lowercased() })
        extra = now.keys.filter { !kept.contains($0.lowercased()) }.sorted { $0.lowercased() < $1.lowercased() }
        send.sort { $0.lowercased() < $1.lowercased() }
        newer.sort { $0.lowercased() < $1.lowercased() }
    }
}

extension BackupStore {
    /// The drawers above `path`, outermost first: "Work:a/b/c" has "Work:a"
    /// and "Work:a/b". Each as the drawer it is made in and its name.
    public static func drawers(above path: String) -> [(dir: String, name: String)] {
        guard let colon = path.firstIndex(of: ":") else { return [] }
        var dir = String(path[...colon])
        var out: [(String, String)] = []
        for part in path[path.index(after: colon)...].split(separator: "/").dropLast() {
            out.append((dir, String(part)))
            dir = join(dir, String(part))
        }
        return out
    }

    /// "25-Dec-26 21:04:11" as LIST gave it and SetDate takes it; nil for
    /// "Today" and the like, which mean another day by now.
    public static func setDateArgument(_ date: String) -> String? {
        let parts = date.split(separator: " ")
        guard parts.count == 2, parts[0].split(separator: "-").count == 3, parts[1].split(separator: ":").count == 3,
              date.allSatisfy({ $0.isLetter || $0.isNumber || " -:.".contains($0) }) else { return nil }
        return date
    }
}

extension AmigaClient {
    /// What is on the Amiga now under the drawers of `state`, compared with it.
    public func restorePlan(for state: BackupState,
                            found: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> RestorePlan {
        let walked = try await BackupStore.walk(state.manifest.roots, list: { try await self.listDir($0) }, found: found)
        if let (dir, why) = walked.failed.first {
            throw AmigaWireError.refused(Language.t("\(dir) cannot be read: \(why)", "\(dir) ist nicht lesbar: \(why)"))
        }
        return RestorePlan(state: state.manifest, now: walked.files)
    }

    /// Put back every file of `plan`. Drawers that are missing are made first.
    /// Answers with what could not be put back, and why.
    public func restore(_ plan: RestorePlan, from state: BackupState,
                        progress: @escaping @Sendable (Int, String) -> Void) async throws -> [String: String] {
        var failed: [String: String] = [:]
        var made = Set<String>()
        for (n, path) in plan.send.enumerated() {
            try Task.checkCancellation()
            progress(n, path)
            for (dir, name) in BackupStore.drawers(above: path) {
                let drawer = BackupStore.join(dir, name).lowercased()
                guard made.insert(drawer).inserted else { continue }
                _ = try? await makeDir(in: dir, name)           // fails where it exists, which is fine
            }
            do { try await restore(path, from: state) }
            catch is CancellationError { throw CancellationError() }
            catch { failed[path] = error.localizedDescription }
        }
        return failed
    }
}

extension AmigaClient {
    /// Put one file of a state back where it came from, with its protection
    /// bits and its date.
    public func restore(_ path: String, from state: BackupState) async throws {
        guard let url = state.file(path), let meta = state.manifest.files[path] else {
            throw AmigaWireError.refused(Language.t("this state has no \(path)", "dieser Stand enthält \(path) nicht"))
        }
        try await sendFile(path, try Data(contentsOf: url))
        let bits = meta.protection.filter { $0 != "-" && $0 != "a" }
        if !bits.isEmpty { _ = try? await exec("Protect \(Self.quoted(path)) \(bits)", deadline: 10) }
        // Its date as it was, or the next comparison finds it changed.
        if let date = BackupStore.setDateArgument(meta.date) {
            _ = try? await exec("SetDate \(Self.quoted(path)) \(date)", deadline: 10)
        }
    }
}

extension BackupStore {
    /// The whole states in `dir` beyond the `keep` newest, oldest first. None
    /// when `keep` is 0 or less: that keeps them all.
    public static func surplus(in dir: URL, keep: Int) -> [BackupState] {
        guard keep > 0 else { return [] }
        return states(in: dir).dropFirst(keep).reversed()
    }

    /// Put the states beyond the `keep` newest in the Trash, oldest first, and
    /// say how many went. A file a younger state shares with one of them is a
    /// hard link and stays with the younger one. Stops at the first that will
    /// not go; the next run tries again.
    @discardableResult
    public static func prune(in dir: URL, keep: Int,
                             remove: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) -> Int {
        var gone = 0
        for state in surplus(in: dir, keep: keep) {
            do { try remove(state.url) } catch { break }
            gone += 1
        }
        return gone
    }
}

/// How often an Amiga is backed up without being asked.
public enum BackupSchedule: String, CaseIterable, Sendable {
    case off, daily, weekly

    public var interval: TimeInterval? {
        switch self {
        case .off: return nil
        case .daily: return 24 * 3600
        case .weekly: return 7 * 24 * 3600
        }
    }

    /// Whether a run is due at `now`, the last one having been at `last`. A
    /// clock that was set back does not hold the next run off for ever.
    public func isDue(last: Date?, now: Date = Date()) -> Bool {
        guard let interval else { return false }
        guard let last, last <= now else { return true }
        return now.timeIntervalSince(last) >= interval
    }
}
