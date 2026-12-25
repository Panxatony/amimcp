// FilesPanel.swift — the Amiga's files, in a window of their own and beside the
// VNC screen.
// Browse the Amiga's drives (LIST), then drag a file straight to the Finder or
// hit Save — the bytes come down over the agent's GET on demand. Files dropped
// here from the Finder go into the open drawer. Text files open in the editor.

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AmigaKit

@MainActor
final class FilesModel: ObservableObject {
    /// Empty means the list of volumes, one level above "SYS:".
    @Published var path: String
    @Published var entries: [AmigaDirEntry] = []
    @Published var status = ""
    @Published var loading = false
    @Published private(set) var uploading = false
    /// Where `entries` are from: while a drawer loads, `path` is ahead of them.
    private(set) var base = ""
    private var opened = Date.distantPast

    let client: AmigaClient

    init(client: AmigaClient, start: String = "SYS:") {
        self.client = client
        self.path = start
    }

    /// `note` takes the place of the item count, to keep a result readable.
    func load(note: String? = nil) {
        let path = self.path
        let shown = path.isEmpty ? Language.t("volumes", "Laufwerke") : path
        loading = true; status = Language.t("reading \(shown)…", "lese \(shown)…")
        Task {
            do {
                let list = path.isEmpty ? try await client.volumes() : try await client.listDir(path)
                guard path == self.path else { return }         // moved on meanwhile
                entries = list; base = path
                status = note ?? Language.t("\(list.count) items", "\(list.count) Objekte")
            } catch {
                guard path == self.path else { return }
                entries = []; base = path
                status = Language.t("can’t read \(shown): \(error.localizedDescription)",
                                    "\(shown) nicht lesbar: \(error.localizedDescription)")
            }
            loading = false
        }
    }

    func open(_ e: AmigaDirEntry) {
        // One click opens, so the second of a double click must not open again:
        // neither this drawer inside itself nor what has just appeared there.
        guard e.isDir, !loading, Date().timeIntervalSince(opened) > NSEvent.doubleClickInterval else { return }
        opened = Date()
        path = base.isEmpty ? e.name + ":" : Self.join(base, e.name); load()
    }

    func up() {
        path = Self.parent(path); load()
    }

    func go(to newPath: String) {
        let p = newPath.trimmingCharacters(in: .whitespaces)
        // "RAM" alone can only mean the volume or assign.
        path = p.isEmpty || p.contains(":") || p.contains("/") ? p : p + ":"
        load()
    }

    /// Lazy drag-to-Finder: the file downloads only if the drop is accepted.
    func itemProvider(for e: AmigaDirEntry) -> NSItemProvider {
        let full = Self.join(base, e.name)
        let client = self.client
        let provider = NSItemProvider()
        provider.suggestedName = e.name
        let size = e.size
        provider.registerFileRepresentation(forTypeIdentifier: UTType.data.identifier,
                                             fileOptions: [], visibility: .all) { completion in
            Task {
                do {
                    let data = try await client.download(full, size: size)
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(e.name)
                    try? FileManager.default.removeItem(at: tmp)
                    try data.write(to: tmp)
                    completion(tmp, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }

    /// Save-panel fallback (and the obvious button for people who don't drag).
    func save(_ e: AmigaDirEntry) {
        let full = Self.join(base, e.name)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = e.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        status = Language.t("downloading \(e.name)…", "lade \(e.name)…")
        let size = e.size
        Task {
            do {
                let data = try await client.download(full, size: size) { f in
                    Task { @MainActor in self.status = Language.t("downloading \(e.name)…", "lade \(e.name)…") + " \(Int(f * 100))%" }
                }
                try data.write(to: url)
                status = Language.t("saved \(e.name) (\(data.count) bytes)", "\(e.name) gesichert (\(data.count) Bytes)")
            } catch {
                status = Language.t("download failed: \(error.localizedDescription)",
                                    "Laden fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }

    /// Delete one file or one empty drawer, after a yes.
    func delete(_ e: AmigaDirEntry) {
        guard !base.isEmpty, !loading, !uploading else { return }
        let dir = base, full = Self.join(base, e.name)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Language.t("Delete \(full)?", "\(full) löschen?")
        alert.informativeText = e.isDir
            ? Language.t("Only an empty drawer can be deleted here. This cannot be undone.",
                         "Hier lässt sich nur ein leerer Ordner löschen. Das lässt sich nicht rückgängig machen.")
            : Language.t("The file is gone from the Amiga for good; there is no trashcan in between.",
                         "Die Datei ist danach endgültig vom Amiga gelöscht, ohne Umweg über einen Papierkorb.")
        alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
        let yes = alert.addButton(withTitle: Language.t("Delete", "Löschen"))
        yes.hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        status = Language.t("deleting \(e.name)…", "lösche \(e.name)…")
        Task {
            do {
                try await client.delete(full)
                let note = Language.t("deleted \(e.name)", "\(e.name) gelöscht")
                if path == dir { load(note: note) } else { status = note }
            } catch {
                status = Language.t("\(e.name) not deleted: \(error.localizedDescription)",
                                    "\(e.name) nicht gelöscht: \(error.localizedDescription)")
                let failed = NSAlert()
                failed.messageText = Language.t("\(full) was not deleted", "\(full) wurde nicht gelöscht")
                failed.informativeText = error.localizedDescription
                failed.runModal()
            }
        }
    }

    /// Files can go into the drawer shown, but not among the volumes.
    var canUpload: Bool { !uploading && !loading && !path.isEmpty }

    func chooseUpload() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.prompt = Language.t("Upload", "Hochladen")
        panel.message = Language.t("Upload to \(path)", "Hochladen nach \(path)")
        guard panel.runModal() == .OK else { return }
        upload(panel.urls)
    }

    /// Send files into the drawer shown now, even if the user moves on meanwhile.
    func upload(_ urls: [URL]) {
        guard canUpload, !urls.isEmpty else { return }
        let dest = path
        uploading = true
        Task {
            defer { uploading = false }
            var problems: [String] = [], done: [String] = []
            do {
                // Asked afresh: the list on screen can be old.
                let plan = Self.plan(urls, dest, try await client.listDir(dest))
                problems = plan?.problems ?? []
                guard let plan, let items = plan.replacing.isEmpty ? plan.items : Self.askReplace(plan, dest) else {
                    status = Language.t("nothing uploaded", "nichts hochgeladen")
                    return
                }
                for (i, item) in items.enumerated() {
                    let tag = items.count > 1 ? "[\(i + 1)/\(items.count)] " : ""
                    let line = Language.t("uploading \(tag)\(item.name)…", "lade \(tag)\(item.name) hoch…")
                    status = line
                    do {
                        let data = try Data(contentsOf: item.source)
                        try await client.sendFile(Self.join(dest, item.name), data) { f in
                            Task { @MainActor in if self.uploading, f < 1 { self.status = line + " \(Int(f * 100))%" } }
                        }
                        done.append(item.name)
                    } catch {
                        problems.append("\(item.name): \(error.localizedDescription)")
                    }
                }
            } catch {
                problems.append(Language.t("can’t read \(dest): \(error.localizedDescription)",
                                           "\(dest) nicht lesbar: \(error.localizedDescription)"))
            }
            let result = done.count == 1 ? Language.t("uploaded \(done[0]) to \(dest)", "\(done[0]) nach \(dest) hochgeladen")
                : Language.t("uploaded \(done.count) files to \(dest)", "\(done.count) Dateien nach \(dest) hochgeladen")
            if path == dest { load(note: result) } else { status = result }
            if !problems.isEmpty { Self.report(problems) }
        }
    }

    /// What to send into `dest`, or nil to send nothing. Asks first if a name
    /// is longer than the older file systems keep, unless this drawer is known
    /// to keep long names.
    static func plan(_ urls: [URL], _ dest: String, _ entries: [AmigaDirEntry]) -> UploadPlan? {
        let plan = UploadPlan(urls, into: entries)
        let long = plan.long
        if long.isEmpty || UploadPlan.keepsLongNames(dest, entries) { return plan }
        let limit = UploadPlan.classicLimit
        let alert = NSAlert()
        alert.messageText = long.count == 1
            ? Language.t("“\(long[0].name)” is longer than \(limit) characters",
                         "„\(long[0].name)“ ist länger als \(limit) Zeichen")
            : Language.t("\(long.count) names are longer than \(limit) characters",
                         "\(long.count) Namen sind länger als \(limit) Zeichen")
        alert.informativeText = Language.t(
            "The older Amiga file systems (OFS, FFS) cut a name off after \(limit) characters, the ending included, and say nothing. Shortened, the ending stays:",
            "Die älteren Amiga-Dateisysteme (OFS, FFS) schneiden einen Namen nach \(limit) Zeichen ab, samt Endung und ohne Hinweis. Gekürzt bleibt die Endung erhalten:")
            + "\n\n" + lines(long.map { UploadPlan.shortened($0.name) })
        alert.addButton(withTitle: Language.t("Shorten", "Kürzen"))
        alert.addButton(withTitle: Language.t("Keep the names", "Namen behalten"))
        alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: return UploadPlan(urls, into: entries, limit: limit)
        case .alertSecondButtonReturn: return plan
        default: return nil
        }
    }

    /// The items to send, or nil to send none.
    static func askReplace(_ plan: UploadPlan, _ dest: String) -> [UploadPlan.Item]? {
        let old = plan.replacing, fresh = plan.items.filter { $0.replaces == nil }
        let alert = NSAlert()
        alert.messageText = old.count == 1
            ? Language.t("Replace \(old[0].replaces ?? "") in \(dest)?", "\(old[0].replaces ?? "") in \(dest) ersetzen?")
            : Language.t("Replace \(old.count) files in \(dest)?", "\(old.count) Dateien in \(dest) ersetzen?")
        alert.informativeText = Language.t("The old contents are lost.", "Der alte Inhalt geht verloren.")
            + (old.count > 1 ? "\n\n" + lines(old.map { $0.replaces ?? $0.name }) : "")
        alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
        alert.addButton(withTitle: Language.t("Replace", "Ersetzen"))
        if !fresh.isEmpty { alert.addButton(withTitle: Language.t("Only new files", "Nur neue Dateien")) }
        switch alert.runModal() {
        case .alertSecondButtonReturn: return plan.items
        case .alertThirdButtonReturn: return fresh
        default: return nil
        }
    }

    static func report(_ problems: [String]) {
        let alert = NSAlert()
        alert.messageText = Language.t("Not everything was uploaded", "Nicht alles wurde hochgeladen")
        alert.informativeText = lines(problems)
        alert.runModal()
    }

    private static func lines(_ all: [String]) -> String {
        (all.prefix(8) + (all.count > 8 ? ["…"] : [])).joined(separator: "\n")
    }

    // AmigaDOS path helpers: "SYS:" + "Tools" → "SYS:Tools"; nested → "…/name".
    static func join(_ base: String, _ name: String) -> String {
        base.hasSuffix(":") || base.hasSuffix("/") ? base + name : "\(base)/\(name)"
    }
    static func parent(_ p: String) -> String {
        guard let colon = p.firstIndex(of: ":") else { return p }
        let after = p.index(after: colon)
        let tail = p[after...]
        if tail.isEmpty { return "" }                           // a volume root: up to the volumes
        if let slash = tail.lastIndex(of: "/") {
            return String(p[..<slash])                          // drop last drawer
        }
        return String(p[...colon])                              // back to "Vol:"
    }
}

/// The files window.
struct FilesView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let machine: Machine

    var body: some View {
        FilesPanel(machine: machine, width: nil)
            .frame(minWidth: 360, minHeight: 240)
            .background(theme.background)
            .navigationTitle("\(machine.name) — \(t("Files", "Dateien"))")
    }
}

struct FilesPanel: View {
    @Environment(\.openWindow) private var openWindow
    private let machine: Machine
    private let width: CGFloat?
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @StateObject private var model: FilesModel
    @State private var pathField: String
    @State private var dropping = false
    @ObservedObject private var logs = LogBookmarks.shared

    /// `width` nil fills the window.
    init(machine: Machine, width: CGFloat? = 260) {
        self.machine = machine
        self.width = width
        _model = StateObject(wrappedValue: FilesModel(client: machine.client))
        _pathField = State(initialValue: "SYS:")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(t("Files", "Dateien")).font(theme.font(11)).bold().foregroundColor(theme.sidebarText)
                Spacer()
                if !logs.of(machine.id).isEmpty {
                    Menu("Logs") { ForEach(logs.of(machine.id), id: \.self) { p in Button(p) { follow(p) } } }
                        .font(theme.font(11)).fixedSize()
                        .help(t("Logs you marked with ☆", "Mit ☆ gemerkte Logs"))
                }
                Button(t("Volumes", "Laufwerke")) { model.go(to: "") }.themedButton()
                    .help(t("Show all volumes, the RAM Disk included", "Alle Laufwerke zeigen, auch die RAM Disk"))
            }

            HStack(spacing: 4) {
                TextField(t("Vol:path", "Vol:Pfad"), text: $pathField)
                    .themedField()
                    .onSubmit { model.go(to: pathField); pathField = model.path }
                    .help(t("Type a path such as RAM: and press Return", "Pfad wie RAM: eingeben und Return drücken"))
                Button(width == nil ? t("Upload…", "Hochladen…") : "⤒") { model.chooseUpload() }.disabled(!model.canUpload).themedButton()
                    .help(t("Copy files from the Mac into this drawer, or drag them here from the Finder",
                            "Dateien vom Mac in diesen Ordner kopieren, oder aus dem Finder hierher ziehen"))
                Button("↑") { model.up() }.disabled(model.path.isEmpty).themedButton()
                Button("⟳") { model.load() }.themedButton()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(model.entries) { e in
                        FileRow(entry: e,
                                volume: model.base.isEmpty,
                                onOpen: { model.open(e) },
                                provider: { model.itemProvider(for: e) },
                                onSave: { model.save(e) },
                                onEdit: {
                                    openWindow(id: "edit", value: EditTarget(
                                        machine: machine.id, path: FilesModel.join(model.base, e.name)))
                                },
                                onFollow: { follow(FilesModel.join(model.base, e.name)) },
                                onDelete: { model.delete(e) })
                    }
                }
            }
            .background(theme.section)
            .overlay(Rectangle().stroke(Color.accentColor, lineWidth: 2).opacity(dropping && model.canUpload ? 1 : 0)
                .allowsHitTesting(false))

            Text(model.status).font(theme.font(9)).foregroundColor(theme.sidebarText.opacity(0.7)).lineLimit(1)
                .help(model.status)
        }
        .padding(8)
        .frame(width: width)
        .background(theme.sidebar)
        .onDrop(of: [.fileURL], isTargeted: $dropping) { providers in
            guard model.canUpload else { return false }
            Task { @MainActor in
                var urls: [URL] = []
                for p in providers { if let u = await Self.fileURL(p) { urls.append(u) } }
                model.upload(urls)
            }
            return true
        }
        .onChange(of: model.path) { pathField = $0 }
        .onAppear { model.load() }
    }

    private static func fileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { done in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
        }
    }

    private func follow(_ path: String) {
        openWindow(id: "follow", value: EditTarget(machine: machine.id, path: path))
    }
}

private struct FileRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let entry: AmigaDirEntry
    let volume: Bool
    let onOpen: () -> Void
    let provider: () -> NSItemProvider
    let onSave: () -> Void
    let onEdit: () -> Void
    let onFollow: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(volume ? "💾" : entry.isDir ? "📁" : entry.isLink ? "🔗" : "📄").font(.system(size: 10))
            Text(entry.name).font(theme.font(10)).foregroundColor(theme.sidebarText).lineLimit(1)
            Spacer(minLength: 0)
            if entry.isDir {
                Text("").frame(width: 0)
            } else {
                Text(byteSize(entry.size)).font(theme.font(9)).foregroundColor(theme.sidebarText.opacity(0.6))
                Button("✎") { onEdit() }.themedButton()
                    .disabled(!editable)
                    .help(t("Edit as text", "Als Text bearbeiten"))
                Button("⤓") { onSave() }.themedButton()
                    .help(t("Save to the Mac", "Auf dem Mac sichern"))
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { if entry.isDir { onOpen() } }
        .ifFile(entry.isDir == false) { view in
            view.onTapGesture(count: 2) { if editable { onEdit() } }
                .onDrag(provider)                           // drag a file to Finder
                .contextMenu {
                    Button(t("Read along", "Mitlesen")) { onFollow() }
                    Button(t("Edit", "Bearbeiten")) { onEdit() }.disabled(!editable)
                    Button(t("Save to the Mac…", "Auf dem Mac sichern…")) { onSave() }
                    Divider()
                    Button(t("Delete…", "Löschen…"), role: .destructive) { onDelete() }
                }
        }
        .ifFile(entry.isDir && !volume) { view in
            view.contextMenu {
                Button(t("Delete empty drawer…", "Leeren Ordner löschen…"), role: .destructive) { onDelete() }
            }
        }
    }

    private var editable: Bool { entry.size <= AmigaClient.maxTextSize }

    private func byteSize(_ n: Int) -> String {
        if n >= 1024 * 1024 { return "\(n / (1024 * 1024)) MB" }
        if n >= 1024 { return "\(n / 1024) KB" }
        return "\(n) B"
    }
}

private extension View {
    /// Apply a modifier only to some rows (dirs aren't draggable, volumes not deletable).
    @ViewBuilder func ifFile(_ cond: Bool, _ transform: (Self) -> some View) -> some View {
        if cond { transform(self) } else { self }
    }
}
