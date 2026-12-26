// BackupView.swift — copy drawers of an Amiga to the Mac, keep each run as a
// state of its own, and see what changed from one to the next.

import SwiftUI
import AppKit
import AmigaKit

@MainActor
final class BackupModel: ObservableObject {
    @Published var roots: String { didSet { UserDefaults.standard.set(roots, forKey: rootsKey) } }
    @Published private(set) var base: URL
    @Published private(set) var states: [BackupState] = []
    @Published var selected: URL?
    @Published private(set) var running = false
    @Published private(set) var status = ""
    @Published private(set) var failed = false

    static let baseKey = "amifleet.backup.folder"
    static let defaultRoots = "S:, DEVS:, ENVARC:"

    let machine: Machine
    private let rootsKey: String
    private var job: Task<Void, Never>?

    init(machine: Machine) {
        self.machine = machine
        rootsKey = "amifleet.backup.roots.\(machine.id.uuidString)"
        roots = UserDefaults.standard.string(forKey: rootsKey) ?? Self.defaultRoots
        base = UserDefaults.standard.string(forKey: Self.baseKey).map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("amifleet Backups")
        reload()
    }

    /// The states of this Amiga: a folder by its name.
    var folder: URL {
        let name = machine.name.map { "/:".contains($0) ? "-" : $0 }
        return base.appendingPathComponent(String(name).isEmpty ? machine.host : String(name))
    }

    func reload() {
        states = BackupStore.states(in: folder)
        if selected == nil || !states.contains(where: { $0.url == selected }) { selected = states.first?.url }
    }

    func choose(_ url: URL) {
        base = url
        UserDefaults.standard.set(url.path, forKey: Self.baseKey)
        selected = nil
        reload()
    }

    var chosen: BackupState? { states.first { $0.url == selected } }
    /// The one before `state`, to compare with.
    func before(_ state: BackupState) -> BackupState? {
        guard let i = states.firstIndex(of: state), i + 1 < states.count else { return nil }
        return states[i + 1]
    }

    func start() {
        let list = BackupStore.roots(from: roots)
        guard !running else { return }
        guard !list.isEmpty else {
            failed = true
            status = Language.t("Name at least one drawer, like S: or Work:Tools.", "Mindestens einen Ordner angeben, etwa S: oder Work:Tools.")
            return
        }
        running = true; failed = false
        status = Language.t("reading the drawers…", "lese die Ordner…")
        let (client, name, folder, previous) = (machine.client, machine.name, folder, states.first)
        job = Task {
            defer { running = false; job = nil }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let state = try await client.backUp(machine: name, roots: list, into: folder, previous: previous) { p in
                    Task { @MainActor in
                        guard self.running else { return }
                        self.status = p.total == 0
                            ? Language.t("reading the drawers, \(p.done) files so far…", "lese die Ordner, bisher \(p.done) Dateien…")
                            : Language.t("\(p.done) of \(p.total): \(p.current)", "\(p.done) von \(p.total): \(p.current)")
                    }
                }
                reload()
                selected = state.url
                let (n, bad) = (state.manifest.files.count, state.manifest.failed.count)
                failed = bad > 0
                status = Language.t("\(n) files backed up", "\(n) Dateien gesichert")
                    + (bad > 0 ? Language.t(", \(bad) could not be read", ", \(bad) nicht lesbar") : "")
            } catch is CancellationError {
                status = Language.t("Cancelled, nothing was kept.", "Abgebrochen, nichts wurde behalten.")
            } catch {
                failed = true
                status = Language.t("Backup failed: \(error.localizedDescription)", "Sicherung fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }

    func cancel() { job?.cancel() }

    func restore(_ path: String, from state: BackupState) {
        guard !running else { return }
        running = true; failed = false
        status = Language.t("restoring \(path)…", "stelle \(path) wieder her…")
        let client = machine.client
        Task {
            defer { running = false }
            do {
                try await client.restore(path, from: state)
                status = Language.t("\(path) restored", "\(path) wiederhergestellt")
            } catch {
                failed = true
                status = Language.t("\(path) not restored: \(error.localizedDescription)",
                                    "\(path) nicht wiederhergestellt: \(error.localizedDescription)")
            }
        }
    }

    func trash(_ state: BackupState) {
        do {
            try FileManager.default.trashItem(at: state.url, resultingItemURL: nil)
            reload()
        } catch {
            failed = true
            status = error.localizedDescription
        }
    }
}

struct BackupView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    let machine: Machine
    @StateObject private var model: BackupModel

    init(machine: Machine) {
        self.machine = machine
        _model = StateObject(wrappedValue: BackupModel(machine: machine))
    }

    private var online: Bool { fleet.status[machine.id]?.online == true }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(t("Backup", "Sicherung")).font(theme.font(12)).bold().titleText()
                Spacer()
                if model.running {
                    Button(t("Cancel", "Abbrechen")) { model.cancel() }.themedButton()
                } else {
                    Button(t("Back up now", "Jetzt sichern")) { model.start() }.themedButton().disabled(!online)
                }
            }
            .padding(8)
            .titleBar()

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(t("Drawers", "Ordner")).frame(width: 60, alignment: .leading)
                    TextField("S:, DEVS:, ENVARC:", text: $model.roots).themedField().disabled(model.running)
                        .help(t("Volumes, assigns or drawers, separated by commas. Everything below them is backed up.",
                                "Laufwerke, Zuweisungen oder Ordner, durch Kommas getrennt. Gesichert wird alles darunter."))
                }
                HStack(spacing: 8) {
                    Text(t("To", "Nach")).frame(width: 60, alignment: .leading)
                    Text(model.folder.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button(t("Choose…", "Wählen…")) { chooseFolder() }.themedButton().disabled(model.running)
                    Button(t("Show in Finder", "Im Finder zeigen")) { reveal(model.chosen?.url ?? model.folder) }.themedButton()
                }
                if !model.status.isEmpty {
                    Text(model.status).foregroundColor(model.failed ? theme.error : theme.secondaryText)
                        .lineLimit(2).truncationMode(.middle)
                }
            }
            .font(theme.font(11)).foregroundColor(theme.text)
            .padding(.horizontal, 10).padding(.vertical, 8)

            HStack(spacing: 8) {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if model.states.isEmpty {
                            Text(t("No backup yet.", "Noch keine Sicherung.")).foregroundColor(theme.secondaryText).padding(8)
                        }
                        ForEach(model.states) { state in stateRow(state) }
                    }
                    .padding(4)
                }
                .frame(width: 230)
                .background(theme.inset(0.4)).bevel(sunken: true)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if let state = model.chosen { details(state) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .background(theme.inset(0.4)).bevel(sunken: true)
            }
            .font(theme.font(11)).foregroundColor(theme.text)
            .padding([.horizontal, .bottom], 8)
        }
        .frame(minWidth: 640, minHeight: 380)
        .background(theme.background)
        .navigationTitle(t("\(machine.name) — backup", "\(machine.name) — Sicherung"))
    }

    private func stateRow(_ state: BackupState) -> some View {
        let diff = BackupDiff(from: model.before(state)?.manifest, to: state.manifest)
        let changes = diff.new.count + diff.changed.count + diff.gone.count
        return Button { model.selected = state.url } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(state.manifest.taken.formatted(date: .numeric, time: .standard)).bold()
                Text(t("\(state.manifest.files.count) files, \(size(state.manifest.bytes)), \(changes) changes",
                       "\(state.manifest.files.count) Dateien, \(size(state.manifest.bytes)), \(changes) Änderungen"))
                    .foregroundColor(theme.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(model.selected == state.url ? theme.accent.opacity(0.25) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(t("Show in Finder", "Im Finder zeigen")) { reveal(state.url) }
            Button(t("Move to Trash…", "In den Papierkorb legen…"), role: .destructive) { askTrash(state) }
        }
    }

    @ViewBuilder private func details(_ state: BackupState) -> some View {
        let older = model.before(state)
        let diff = BackupDiff(from: older?.manifest, to: state.manifest)
        Text(older == nil
             ? t("The first backup: everything is new.", "Die erste Sicherung: alles ist neu.")
             : diff.isEmpty ? t("Nothing changed since the backup before.", "Seit der Sicherung davor hat sich nichts geändert.")
             : t("Compared with the backup before:", "Im Vergleich zur Sicherung davor:"))
            .foregroundColor(theme.secondaryText)
        if older != nil {
            group(t("Changed", "Geändert"), diff.changed, from: state)
            group(t("New", "Neu"), diff.new, from: state)
            if let older { group(t("Gone", "Gelöscht"), diff.gone, from: older) }
        } else {
            group(t("Files", "Dateien"), diff.new, from: state)
        }
        if !state.manifest.failed.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("Could not be read", "Nicht lesbar")).bold().foregroundColor(theme.error)
                ForEach(state.manifest.failed.keys.sorted(), id: \.self) { path in
                    Text("\(path): \(state.manifest.failed[path] ?? "")").textSelection(.enabled)
                }
            }
        }
    }

    /// `source` is the state the Restore button takes the file from.
    @ViewBuilder private func group(_ title: String, _ paths: [String], from source: BackupState) -> some View {
        if !paths.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(title) (\(paths.count))").bold()
                ForEach(paths.prefix(300), id: \.self) { path in
                    HStack(spacing: 6) {
                        Text(path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        Spacer(minLength: 4)
                        Button(t("Restore…", "Wiederherstellen…")) { askRestore(path, source) }
                            .themedButton().disabled(!online || model.running)
                    }
                }
                if paths.count > 300 {
                    Text(t("and \(paths.count - 300) more, see the folder", "und \(paths.count - 300) weitere, siehe Ordner"))
                        .foregroundColor(theme.secondaryText)
                }
            }
        }
    }

    private func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }

    private func reveal(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = t("Choose", "Wählen")
        panel.message = t("Backups of every Amiga go into a folder of its own in here.",
                          "Die Sicherungen jedes Amigas kommen hier in einen eigenen Ordner.")
        if panel.runModal() == .OK, let url = panel.url { model.choose(url) }
    }

    private func askRestore(_ path: String, _ state: BackupState) {
        let alert = NSAlert()
        alert.messageText = t("Put “\(path)” back on \(machine.name)?", "„\(path)“ auf \(machine.name) zurückspielen?")
        alert.informativeText = t(
            "The file as it was on \(state.manifest.taken.formatted(date: .numeric, time: .shortened)) replaces what is there now.",
            "Die Datei vom \(state.manifest.taken.formatted(date: .numeric, time: .shortened)) ersetzt, was jetzt dort liegt.")
        // As where a file is deleted: Cancel is the button Return presses.
        alert.addButton(withTitle: t("Cancel", "Abbrechen"))
        alert.addButton(withTitle: t("Restore", "Wiederherstellen")).hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { model.restore(path, from: state) }
    }

    private func askTrash(_ state: BackupState) {
        let alert = NSAlert()
        alert.messageText = t("Move this backup to the Trash?", "Diese Sicherung in den Papierkorb legen?")
        alert.informativeText = t("The other backups stay whole: each has its own copy of every file.",
                                  "Die anderen Sicherungen bleiben vollständig, jede hat ihre eigene Kopie jeder Datei.")
        alert.addButton(withTitle: t("Cancel", "Abbrechen"))
        alert.addButton(withTitle: t("Move to Trash", "In den Papierkorb")).hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn { model.trash(state) }
    }
}
