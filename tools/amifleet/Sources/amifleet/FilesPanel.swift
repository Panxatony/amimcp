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
    @Published var sort = FileSort()
    @Published var selection = FileSelection()
    /// Takes the keys once a row has been clicked.
    weak var keys: NSView?
    @Published var status = ""
    @Published var loading = false
    @Published private(set) var uploading = false
    /// The upload or download that is running, for the bar with Cancel.
    @Published private(set) var transfer: TransferNote?
    private var job: Task<Void, Never>?

    /// Stop the running transfer. The piece on its way is still finished; then
    /// nothing half-done is left on either side.
    func cancelTransfer() {
        guard transfer != nil else { return }
        transfer?.stopping = true
        job?.cancel()
    }

    private func moved(_ label: String, _ fraction: Double) {
        guard transfer != nil else { return }
        let stopping = transfer?.stopping ?? false
        transfer = TransferNote(label: label, fraction: fraction)
        transfer?.stopping = stopping
    }

    /// Download `files` from `dir`, each to its place on the Mac, one bar for
    /// all of them. A file is written only when it has arrived whole.
    private func download(_ files: [(entry: AmigaDirEntry, to: URL)], from dir: String) {
        guard transfer == nil, !files.isEmpty else {
            if transfer != nil { status = Language.t("a transfer is still running", "eine Übertragung läuft noch") }
            return
        }
        let meter = TransferMeter(sizes: files.map(\.entry.size))
        transfer = TransferNote(label: Language.t("downloading \(files[0].entry.name)…", "lade \(files[0].entry.name)…"))
        job = Task {
            defer { transfer = nil; job = nil }
            var done = 0, bytes = 0
            for (i, f) in files.enumerated() {
                let tag = files.count > 1 ? " (\(i + 1)/\(files.count))" : ""
                let label = Language.t("downloading \(f.entry.name)\(tag)…", "lade \(f.entry.name)\(tag)…")
                moved(label, meter.fraction(file: i, part: 0))
                do {
                    let data = try await client.download(Self.join(dir, f.entry.name), size: f.entry.size) { part in
                        Task { @MainActor in self.moved(label, meter.fraction(file: i, part: part)) }
                    }
                    try Task.checkCancellation()
                    try data.write(to: f.to, options: .atomic)
                    done += 1; bytes += data.count
                } catch is CancellationError {
                    status = files.count == 1
                        ? Language.t("download cancelled, nothing saved", "Laden abgebrochen, nichts gesichert")
                        : Language.t("download cancelled, \(done) of \(files.count) files saved",
                                     "Laden abgebrochen, \(done) von \(files.count) Dateien gesichert")
                    return
                } catch {
                    failed(Language.t("\(f.entry.name) was not saved", "\(f.entry.name) wurde nicht gesichert"), error)
                    return
                }
            }
            status = done == 1
                ? Language.t("saved \(files[0].entry.name) (\(bytes) bytes)", "\(files[0].entry.name) gesichert (\(bytes) Bytes)")
                : Language.t("saved \(done) files", "\(done) Dateien gesichert")
        }
    }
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
                if base != path { selection.clear() }
                entries = list; base = path
                selection.keep(only: list.map(\.name))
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

    func open(_ e: AmigaDirEntry, now: Bool = false) {
        // One click opens, so the second of a double click must not open again:
        // neither this drawer inside itself nor what has just appeared there.
        guard e.isDir, !loading, now || Date().timeIntervalSince(opened) > NSEvent.doubleClickInterval else { return }
        opened = Date()
        path = base.isEmpty ? e.name + ":" : Self.join(base, e.name); load()
    }

    func up() {
        path = Self.parent(path); load()
    }

    // ---- selection --------------------------------------------------------

    /// The entries in the order shown.
    var shown: [AmigaDirEntry] { base.isEmpty ? entries : sort.sorted(entries) }
    private var order: [String] { shown.map(\.name) }
    var selected: [AmigaDirEntry] { selection.entries(of: shown) }

    func select(_ e: AmigaDirEntry) {
        let flags = NSEvent.modifierFlags
        selection.click(e.name, command: flags.contains(.command), shift: flags.contains(.shift), in: order)
        keys?.window?.makeFirstResponder(keys)
    }

    /// What a menu on `e` acts on: the selection if `e` is part of it.
    func targets(_ e: AmigaDirEntry) -> [AmigaDirEntry] { selection.contains(e.name) ? selected : [e] }

    /// A key pressed in the list. False if it is not one of ours.
    func key(_ event: NSEvent, edit: (AmigaDirEntry) -> Void) -> Bool {
        let command = event.modifierFlags.contains(.command), shift = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 126 where command: if !path.isEmpty { up() }
        case 125 where command, 36, 76:                     // ⌘↓, Return, Enter: open
            guard selected.count == 1, let e = selected.first else { return false }
            if e.isDir { open(e, now: true) } else if e.size <= AmigaClient.maxTextSize { edit(e) }
        case 126: selection.move(-1, shift: shift, in: order)
        case 125: selection.move(1, shift: shift, in: order)
        case 51, 117: if !selected.isEmpty { delete(selected) }
        case 53: selection.clear()
        case 0 where command: selection.all(in: order)      // ⌘A
        default: return false
        }
        return true
    }

    // ---- rename, new drawer ----------------------------------------------

    /// Ask for a name. Nil if cancelled.
    private func ask(_ title: String, _ text: String, value: String, button: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = value
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespaces)
    }

    /// True to go on with a name the older file systems would cut off.
    private func longNameIsFine(_ name: String) -> Bool {
        guard name.count > UploadPlan.classicLimit, !UploadPlan.keepsLongNames(base, entries) else { return true }
        let alert = NSAlert()
        alert.messageText = Language.t("“\(name)” is longer than \(UploadPlan.classicLimit) characters",
                                       "„\(name)“ ist länger als \(UploadPlan.classicLimit) Zeichen")
        alert.informativeText = Language.t("The older Amiga file systems (OFS, FFS) cut the name off there and say nothing.",
                                           "Die älteren Amiga-Dateisysteme (OFS, FFS) schneiden den Namen dort ohne Hinweis ab.")
        alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
        alert.addButton(withTitle: Language.t("Use it anyway", "Trotzdem verwenden"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func failed(_ title: String, _ error: Error) {
        status = title + ": " + error.localizedDescription
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    func rename(_ e: AmigaDirEntry) {
        guard !base.isEmpty, !loading, !uploading else { return }
        let dir = base, full = Self.join(base, e.name)
        guard let name = ask(Language.t("Rename “\(e.name)”", "„\(e.name)“ umbenennen"),
                             Language.t("In \(dir)", "In \(dir)"), value: e.name,
                             button: Language.t("Rename", "Umbenennen")),
              name != e.name, longNameIsFine(name) else { return }
        Task {
            do {
                try await client.rename(full, to: name)
                selection.clear()
                if path == dir { load(note: Language.t("renamed to \(name)", "umbenannt in \(name)")) }
            } catch {
                failed(Language.t("\(e.name) was not renamed", "\(e.name) wurde nicht umbenannt"), error)
            }
        }
    }

    func newDrawer() {
        guard !base.isEmpty, !loading, !uploading else { return }
        let dir = base
        guard let name = ask(Language.t("New drawer in \(dir)", "Neuer Ordner in \(dir)"), "",
                             value: Language.t("New drawer", "Neuer Ordner"),
                             button: Language.t("Create", "Anlegen")),
              longNameIsFine(name) else { return }
        Task {
            do {
                try await client.makeDir(in: dir, name)
                if path == dir { load(note: Language.t("made \(name)", "\(name) angelegt")) }
            } catch {
                failed(Language.t("The drawer was not made", "Der Ordner wurde nicht angelegt"), error)
            }
        }
    }

    /// Save several files into a folder on the Mac.
    func save(_ list: [AmigaDirEntry]) {
        let files = list.filter { !$0.isDir }
        guard !files.isEmpty else { return }
        if files.count == 1 { save(files[0]); return }
        let dir = base
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = Language.t("Save here", "Hier sichern")
        panel.message = Language.t("Save \(files.count) files from \(dir)", "\(files.count) Dateien aus \(dir) sichern")
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let taken = files.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.name).path) }
        if !taken.isEmpty {
            let alert = NSAlert()
            alert.messageText = Language.t("Replace \(taken.count) files in “\(folder.lastPathComponent)”?",
                                           "\(taken.count) Dateien in „\(folder.lastPathComponent)“ ersetzen?")
            alert.informativeText = Self.lines(taken.map(\.name))
            alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
            alert.addButton(withTitle: Language.t("Replace", "Ersetzen")).hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        download(files.map { ($0, folder.appendingPathComponent($0.name)) }, from: dir)
    }

    /// Delete several, after one question that names them all.
    func delete(_ list: [AmigaDirEntry]) {
        guard !base.isEmpty, !loading, !uploading, !list.isEmpty else { return }
        if list.count == 1 { delete(list[0]); return }
        let dir = base
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = Language.t("Delete \(list.count) items in \(dir)?", "\(list.count) Objekte in \(dir) löschen?")
        alert.informativeText = Self.lines(list.map(\.name)) + "\n\n" + Language.t(
            "They are gone from the Amiga for good. Drawers are deleted only if empty.",
            "Sie sind danach endgültig vom Amiga gelöscht. Ordner werden nur gelöscht, wenn sie leer sind.")
        alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
        alert.addButton(withTitle: Language.t("Delete", "Löschen")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task {
            var done = 0, problems: [String] = []
            for e in list {
                status = Language.t("deleting \(e.name)…", "lösche \(e.name)…")
                do { try await client.delete(Self.join(dir, e.name)); done += 1 }
                catch { problems.append("\(e.name): \(error.localizedDescription)") }
            }
            let note = Language.t("deleted \(done) of \(list.count)", "\(done) von \(list.count) gelöscht")
            if path == dir { load(note: note) } else { status = note }
            if !problems.isEmpty {
                let failed = NSAlert()
                failed.messageText = Language.t("Not everything was deleted", "Nicht alles wurde gelöscht")
                failed.informativeText = Self.lines(problems)
                failed.runModal()
            }
        }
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
        download([(e, url)], from: base)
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
    var canUpload: Bool { !uploading && !loading && !path.isEmpty && transfer == nil }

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
        job = Task {
            defer { uploading = false; transfer = nil; job = nil }
            var problems: [String] = [], done: [String] = []
            var cancelled = false
            do {
                // Asked afresh: the list on screen can be old.
                let plan = Self.plan(urls, dest, try await client.listDir(dest))
                problems = plan?.problems ?? []
                guard let plan, let items = plan.replacing.isEmpty ? plan.items : Self.askReplace(plan, dest) else {
                    status = Language.t("nothing uploaded", "nichts hochgeladen")
                    return
                }
                let meter = TransferMeter(sizes: items.map { Self.size(of: $0.source) })
                transfer = TransferNote(label: "")
                for (i, item) in items.enumerated() {
                    let tag = items.count > 1 ? " (\(i + 1)/\(items.count))" : ""
                    let line = Language.t("uploading \(item.name)\(tag)…", "lade \(item.name)\(tag) hoch…")
                    status = line
                    moved(line, meter.fraction(file: i, part: 0))
                    do {
                        try Task.checkCancellation()
                        let data = try Data(contentsOf: item.source)
                        try await client.sendFile(Self.join(dest, item.name), data) { f in
                            Task { @MainActor in self.moved(line, meter.fraction(file: i, part: f)) }
                        }
                        done.append(item.name)
                    } catch is CancellationError {
                        cancelled = true
                        break
                    } catch {
                        problems.append("\(item.name): \(error.localizedDescription)")
                    }
                }
            } catch {
                problems.append(Language.t("can’t read \(dest): \(error.localizedDescription)",
                                           "\(dest) nicht lesbar: \(error.localizedDescription)"))
            }
            let result = cancelled
                ? Language.t("upload cancelled, \(done.count) file(s) arrived whole", "Hochladen abgebrochen, \(done.count) Datei(en) vollständig angekommen")
                : done.count == 1 ? Language.t("uploaded \(done[0]) to \(dest)", "\(done[0]) nach \(dest) hochgeladen")
                : Language.t("uploaded \(done.count) files to \(dest)", "\(done.count) Dateien nach \(dest) hochgeladen")
            if path == dest { load(note: result) } else { status = result }
            if !problems.isEmpty { Self.report(problems) }
        }
    }

    static func size(of url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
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
                if width == nil {
                    Button(t("New Drawer…", "Neuer Ordner…")) { model.newDrawer() }.disabled(!model.canUpload).themedButton()
                }
                Button("↑") { model.up() }.disabled(model.path.isEmpty).themedButton()
                    .help(t("To the drawer above (⌘↑)", "Zum Ordner darüber (⌘↑)"))
                    .accessibilityLabel(t("To the drawer above", "Zum Ordner darüber"))
                Button("⟳") { model.load() }.themedButton()
                    .help(t("Read the drawer again", "Ordner neu lesen"))
                    .accessibilityLabel(t("Read the drawer again", "Ordner neu lesen"))
            }

            if width == nil, !model.base.isEmpty { header }

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(model.shown) { e in
                        FileRow(entry: e,
                                path: FilesModel.join(model.base, e.name),
                                volume: model.base.isEmpty,
                                wide: width == nil,
                                selected: model.selection.contains(e.name),
                                count: model.targets(e).count,
                                onSelect: { model.select(e) },
                                onOpen: { model.open(e) },
                                provider: { model.itemProvider(for: e) },
                                onSave: { model.save(model.targets(e)) },
                                onEdit: { edit(e) },
                                onFollow: { follow(FilesModel.join(model.base, e.name)) },
                                onRename: { model.rename(e) },
                                onNewDrawer: { model.newDrawer() },
                                onDelete: { model.delete(model.targets(e)) },
                                onDeleteOne: { model.delete(e) })
                    }
                }
            }
            .background(KeyCatcher(model: model) { edit($0) })
            .background(theme.section)
            .overlay(Rectangle().stroke(Color.accentColor, lineWidth: 2).opacity(dropping && model.canUpload ? 1 : 0)
                .allowsHitTesting(false))

            BusyNote(host: model.client.host, onSidebar: true)
            if let note = model.transfer {
                // The bar says what is going on; the line below would repeat
                // it, or still show what came before.
                TransferBar(note: note) { model.cancelTransfer() }
            } else {
                Text(model.status).font(theme.font(9)).foregroundColor(theme.sidebarText.opacity(0.7)).lineLimit(1)
                    .wholeText(model.status)
            }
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

    private func edit(_ e: AmigaDirEntry) {
        openWindow(id: "edit", value: EditTarget(machine: machine.id, path: FilesModel.join(model.base, e.name)))
    }

    /// Column heads: a click sorts, a second one turns the order round.
    private var header: some View {
        func head(_ title: String, _ key: FileSort.Key) -> some View {
            Button { model.sort.pick(key) } label: {
                Text(title + (model.sort.key == key ? (model.sort.ascending ? " ▲" : " ▼") : ""))
                    .font(theme.font(9)).foregroundColor(theme.sidebarText.opacity(0.8))
                    .lineLimit(1).fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(t("Sort by \(title)", "Nach \(title) sortieren"))
        }
        return HStack(spacing: 6) {
            head("Name", .name).padding(.leading, 22)
            Spacer(minLength: 0)
            head(t("Size", "Größe"), .size).frame(width: theme.wide(60), alignment: .trailing)
            head(t("Date", "Datum"), .date).frame(width: theme.wide(130), alignment: .leading)
            // The room the three buttons of a row take.
            Group {
                Button("✎") {}.themedButton()
                Button("⤓") {}.themedButton()
                Button {} label: { Image(systemName: "trash") }.themedButton()
            }
            .hidden().accessibilityHidden(true)
        }
        .padding(.horizontal, 4)
    }

    private func follow(_ path: String) {
        openWindow(id: "follow", value: EditTarget(machine: machine.id, path: path))
    }
}

/// Takes the keys of the list once a row has been clicked: arrows, Return,
/// Backspace, ⌘A. SwiftUI offers that only from macOS 14.
private struct KeyCatcher: NSViewRepresentable {
    let model: FilesModel
    let edit: (AmigaDirEntry) -> Void

    func makeNSView(context: Context) -> Catcher {
        let view = Catcher()
        view.model = model; view.edit = edit
        model.keys = view
        return view
    }
    func updateNSView(_ view: Catcher, context: Context) { view.edit = edit }

    final class Catcher: NSView {
        weak var model: FilesModel?
        var edit: (AmigaDirEntry) -> Void = { _ in }
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            if model?.key(event, edit: edit) != true { super.keyDown(with: event) }
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self, event.modifierFlags.contains(.command) else { return false }
            return model?.key(event, edit: edit) ?? false
        }
    }
}

private struct FileRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let entry: AmigaDirEntry
    /// Where the entry is on the Amiga, for the clipboard.
    let path: String
    let volume: Bool
    let wide: Bool
    let selected: Bool
    /// How many entries a menu on this row acts on.
    let count: Int
    let onSelect: () -> Void
    let onOpen: () -> Void
    let provider: () -> NSItemProvider
    let onSave: () -> Void
    let onEdit: () -> Void
    let onFollow: () -> Void
    let onRename: () -> Void
    let onNewDrawer: () -> Void
    let onDelete: () -> Void
    /// The button in the row deletes this row, whatever else is selected.
    let onDeleteOne: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(volume ? "💾" : entry.isDir ? "📁" : entry.isLink ? "🔗" : "📄").font(.system(size: 10))
                .accessibilityHidden(true)
            Text(entry.name).font(theme.font(10)).foregroundColor(theme.sidebarText).lineLimit(1)
                .accessibilityLabel((volume ? t("Volume", "Laufwerk") : entry.isDir ? t("Drawer", "Ordner")
                                     : entry.isLink ? t("Link", "Verknüpfung") : t("File", "Datei")) + " " + entry.name)
            Spacer(minLength: 0)
            if !entry.isDir {
                Text(byteSize(entry.size)).font(theme.font(9)).foregroundColor(theme.sidebarText.opacity(0.6))
                    .frame(width: wide ? theme.wide(60) : nil, alignment: .trailing)
            }
            if wide, !volume {
                Text(entry.date).font(theme.font(9)).foregroundColor(theme.sidebarText.opacity(0.6))
                    .lineLimit(1).frame(width: theme.wide(130), alignment: .leading)
            }
            if !volume, !entry.isDir || wide {
                // A drawer keeps the room of the two buttons it has no use for,
                // so the columns stay in line.
                Button("✎") { onEdit() }.themedButton()
                    .disabled(!editable)
                    .help(t("Edit as text", "Als Text bearbeiten"))
                    .accessibilityLabel(t("Edit as text", "Als Text bearbeiten"))
                    .opacity(entry.isDir ? 0 : 1).disabled(entry.isDir).accessibilityHidden(entry.isDir)
                Button("⤓") { onSave() }.themedButton()
                    .help(t("Save to the Mac", "Auf dem Mac sichern"))
                    .accessibilityLabel(t("Save to the Mac", "Auf dem Mac sichern"))
                    .opacity(entry.isDir ? 0 : 1).disabled(entry.isDir).accessibilityHidden(entry.isDir)
                if wide {
                    Button { onDeleteOne() } label: { Image(systemName: "trash") }.themedButton()
                        .help(entry.isDir ? t("Delete the empty drawer…", "Leeren Ordner löschen…") : t("Delete…", "Löschen…"))
                        .accessibilityLabel(t("Delete", "Löschen"))
                }
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 2)
        .background(selected ? theme.accent.opacity(0.3) : Color.clear)
        .contentShape(Rectangle())
        // Like the Finder: one click selects, two open.
        .onTapGesture(count: 2) { if entry.isDir { onOpen() } else if editable { onEdit() } }
        .simultaneousGesture(TapGesture().onEnded { if volume { onOpen() } else { onSelect() } })
        .ifFile(entry.isDir == false) { view in
            view.onDrag(provider)                           // drag a file to Finder
                .contextMenu {
                    if count == 1 {
                        Button(t("Edit", "Bearbeiten")) { onEdit() }.disabled(!editable)
                        Button(t("Read along", "Mitlesen")) { onFollow() }
                        Button(t("Save to the Mac…", "Auf dem Mac sichern…")) { onSave() }
                        Button(t("Rename…", "Umbenennen…")) { onRename() }
                        Button(t("Copy Path", "Pfad kopieren")) { copyToClipboard(path) }
                        Divider()
                        Button(t("Delete…", "Löschen…"), role: .destructive) { onDelete() }
                    } else {
                        Button(t("Save \(count) to the Mac…", "\(count) auf dem Mac sichern…")) { onSave() }
                        Divider()
                        Button(t("Delete \(count)…", "\(count) löschen…"), role: .destructive) { onDelete() }
                    }
                    Divider()
                    Button(t("New Drawer…", "Neuer Ordner…")) { onNewDrawer() }
                }
        }
        .ifFile(entry.isDir && !volume) { view in
            view.contextMenu {
                if count == 1 {
                    Button(t("Open", "Öffnen")) { onOpen() }
                    Button(t("Rename…", "Umbenennen…")) { onRename() }
                    Button(t("Copy Path", "Pfad kopieren")) { copyToClipboard(path) }
                    Divider()
                    Button(t("Delete empty drawer…", "Leeren Ordner löschen…"), role: .destructive) { onDelete() }
                } else {
                    Button(t("Save \(count) to the Mac…", "\(count) auf dem Mac sichern…")) { onSave() }
                    Divider()
                    Button(t("Delete \(count)…", "\(count) löschen…"), role: .destructive) { onDelete() }
                }
                Divider()
                Button(t("New Drawer…", "Neuer Ordner…")) { onNewDrawer() }
            }
        }
        .ifFile(volume) { view in
            // With its colon, so that it can be pasted as the start of a path.
            view.contextMenu {
                Button(t("Copy Name", "Namen kopieren")) {
                    copyToClipboard(entry.name.hasSuffix(":") ? entry.name : entry.name + ":")
                }
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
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
