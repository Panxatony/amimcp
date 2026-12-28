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
    @Published var schedule: BackupSchedule {
        didSet { UserDefaults.standard.set(schedule.rawValue, forKey: Self.scheduleKey(machine)) }
    }
    /// How many states of this Amiga are kept; 0 keeps them all.
    @Published var keep: Int {
        didSet { UserDefaults.standard.set(keep, forKey: Self.keepKey(machine)) }
    }
    /// What "Restore all" found, waiting for the user's yes.
    @Published var plan: (state: BackupState, plan: RestorePlan)?

    /// Machines a backup or a restore is running for, in a window or by schedule.
    static var busy = Set<UUID>()
    static let done = Notification.Name("amifleet.backup.done")

    static func scheduleKey(_ m: Machine) -> String { "amifleet.backup.schedule.\(m.id.uuidString)" }
    static func ranKey(_ m: Machine) -> String { "amifleet.backup.ran.\(m.id.uuidString)" }
    static func rootsKey(_ m: Machine) -> String { "amifleet.backup.roots.\(m.id.uuidString)" }
    static func keepKey(_ m: Machine) -> String { "amifleet.backup.keep.\(m.id.uuidString)" }
    static let keepChoices = [0, 5, 10, 20, 50]
    static func keep(of m: Machine) -> Int { max(0, UserDefaults.standard.integer(forKey: keepKey(m))) }
    /// ", 2 older ones moved to the Trash", or nothing.
    static func pruned(_ n: Int) -> String {
        n == 0 ? "" : Language.t(n == 1 ? ", the oldest one moved to the Trash" : ", the \(n) oldest moved to the Trash",
                                 n == 1 ? ", der älteste Stand kam in den Papierkorb" : ", die \(n) ältesten Stände kamen in den Papierkorb")
    }
    static func schedule(of m: Machine) -> BackupSchedule {
        UserDefaults.standard.string(forKey: scheduleKey(m)).flatMap(BackupSchedule.init) ?? .off
    }
    static func roots(of m: Machine) -> String { UserDefaults.standard.string(forKey: rootsKey(m)) ?? defaultRoots }
    static var base: URL {
        UserDefaults.standard.string(forKey: baseKey).map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("amifleet Backups")
    }
    static func folder(of m: Machine, in base: URL) -> URL {
        let name = m.name.map { "/:".contains($0) ? "-" : $0 }
        return base.appendingPathComponent(String(name).isEmpty ? m.host : String(name))
    }
    /// When this Amiga was last backed up or found unchanged.
    static func lastRun(of m: Machine) -> Date? {
        let ran = UserDefaults.standard.object(forKey: ranKey(m)) as? Date
        let newest = BackupStore.states(in: folder(of: m, in: base)).first?.manifest.taken
        return [ran, newest].compactMap { $0 }.max()
    }

    /// A run nobody asked for. A state in which nothing changed is not kept.
    static func runScheduled(_ m: Machine) async {
        guard !busy.contains(m.id) else { return }
        let roots = BackupStore.roots(from: roots(of: m))
        guard !roots.isEmpty else { return }
        busy.insert(m.id)
        defer { busy.remove(m.id) }
        let dir = folder(of: m, in: base)
        let previous = BackupStore.states(in: dir).first
        var note = ""
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let state = try await m.client.backUp(machine: m.name, roots: roots, into: dir, previous: previous) { _ in }
            UserDefaults.standard.set(Date(), forKey: ranKey(m))
            if let previous, state.manifest.failed.isEmpty,
               BackupDiff(from: previous.manifest, to: state.manifest).isEmpty {
                try? FileManager.default.removeItem(at: state.url)
                note = Language.t("Checked by schedule: nothing changed.", "Nach Zeitplan geprüft: nichts geändert.")
            } else {
                let gone = BackupStore.prune(in: dir, keep: keep(of: m))
                note = Language.t("Backed up by schedule: \(state.manifest.files.count) files",
                                  "Nach Zeitplan gesichert: \(state.manifest.files.count) Dateien") + pruned(gone) + "."
            }
        } catch {
            // Tried: the next attempt is a while off, not at every look.
            UserDefaults.standard.set(Date().addingTimeInterval(3600 - (schedule(of: m).interval ?? 3600)), forKey: ranKey(m))
            note = Language.t("Scheduled backup failed: \(error.localizedDescription)",
                              "Sicherung nach Zeitplan fehlgeschlagen: \(error.localizedDescription)")
        }
        NotificationCenter.default.post(name: done, object: m.id, userInfo: ["note": note])
    }

    static let baseKey = "amifleet.backup.folder"
    static let defaultRoots = "S:, DEVS:, ENVARC:"

    let machine: Machine
    private let rootsKey: String
    private var job: Task<Void, Never>?

    init(machine: Machine) {
        self.machine = machine
        rootsKey = Self.rootsKey(machine)
        roots = Self.roots(of: machine)
        base = Self.base
        schedule = Self.schedule(of: machine)
        keep = Self.keep(of: machine)
        reload()
    }

    /// The states of this Amiga: a folder by its name.
    var folder: URL { Self.folder(of: machine, in: base) }

    /// A scheduled run ended while this window was open.
    func scheduled(_ note: String) {
        reload()
        if !running { failed = false; status = note }
    }

    private func begin() -> Bool {
        guard !running, !Self.busy.contains(machine.id) else {
            if !running { status = Language.t("A scheduled backup is running.", "Eine Sicherung nach Zeitplan läuft gerade.") }
            return false
        }
        Self.busy.insert(machine.id)
        running = true; failed = false
        return true
    }
    private func end() { running = false; Self.busy.remove(machine.id) }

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
        guard begin() else { return }
        status = Language.t("reading the drawers…", "lese die Ordner…")
        let (client, name, folder, previous) = (machine.client, machine.name, folder, states.first)
        let ranKey = Self.ranKey(machine)
        let keep = keep
        job = Task {
            defer { end(); job = nil }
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
                UserDefaults.standard.set(Date(), forKey: ranKey)
                let gone = BackupStore.prune(in: folder, keep: keep)
                reload()
                selected = state.url
                let (n, bad) = (state.manifest.files.count, state.manifest.failed.count)
                failed = bad > 0
                status = Language.t("\(n) files backed up", "\(n) Dateien gesichert")
                    + (bad > 0 ? Language.t(", \(bad) could not be read", ", \(bad) nicht lesbar") : "")
                    + Self.pruned(gone)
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
        guard begin() else { return }
        status = Language.t("restoring \(path)…", "stelle \(path) wieder her…")
        let client = machine.client
        Task {
            defer { end() }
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

    /// Look what putting `state` back would change; the view then asks.
    func planRestore(of state: BackupState) {
        guard begin() else { return }
        status = Language.t("comparing with the Amiga…", "vergleiche mit dem Amiga…")
        let client = machine.client
        job = Task {
            defer { end(); job = nil }
            do {
                let found = try await client.restorePlan(for: state) { n in
                    Task { @MainActor in
                        if self.running { self.status = Language.t("comparing with the Amiga, \(n) files so far…", "vergleiche mit dem Amiga, bisher \(n) Dateien…") }
                    }
                }
                if found.send.isEmpty {
                    status = Language.t("The Amiga has every file of this backup as it is here: nothing to restore.",
                                        "Auf dem Amiga liegt jede Datei dieser Sicherung so wie hier: nichts wiederherzustellen.")
                } else {
                    status = ""
                    plan = (state, found)
                }
            } catch is CancellationError {
                status = Language.t("Cancelled.", "Abgebrochen.")
            } catch {
                failed = true
                status = Language.t("Could not compare: \(error.localizedDescription)", "Vergleich fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }

    func restoreAll(_ found: RestorePlan, from state: BackupState) {
        guard begin() else { return }
        let client = machine.client
        let total = found.send.count
        job = Task {
            defer { end(); job = nil }
            do {
                let bad = try await client.restore(found, from: state) { n, path in
                    Task { @MainActor in
                        if self.running { self.status = Language.t("restoring \(n + 1) of \(total): \(path)", "stelle wieder her, \(n + 1) von \(total): \(path)") }
                    }
                }
                failed = !bad.isEmpty
                status = Language.t("\(total - bad.count) files restored", "\(total - bad.count) Dateien wiederhergestellt")
                    + (bad.isEmpty ? "" : Language.t(", \(bad.count) failed, first: \(bad.keys.sorted()[0]): \(bad[bad.keys.sorted()[0]] ?? "")",
                                                     ", \(bad.count) fehlgeschlagen, zuerst: \(bad.keys.sorted()[0]): \(bad[bad.keys.sorted()[0]] ?? "")"))
            } catch is CancellationError {
                failed = true
                status = Language.t("Cancelled: some files are restored, the rest is as it was.",
                                    "Abgebrochen: ein Teil der Dateien ist wiederhergestellt, der Rest ist wie zuvor.")
            } catch {
                failed = true
                status = Language.t("Restore failed: \(error.localizedDescription)", "Wiederherstellen fehlgeschlagen: \(error.localizedDescription)")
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
            WindowBar {
                Text(t("Backup", "Sicherung")).font(theme.font(12)).bold().titleText()
            } controls: {
                if model.running {
                    Button(t("Cancel", "Abbrechen")) { model.cancel() }.themedButton()
                } else {
                    Button(t("Back up now", "Jetzt sichern")) { model.start() }.themedButton().disabled(!online)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(t("Drawers", "Ordner")).frame(width: theme.wide(60), alignment: .leading)
                    TextField("S:, DEVS:, ENVARC:", text: $model.roots).themedField().disabled(model.running)
                        .help(t("Volumes, assigns or drawers, separated by commas. Everything below them is backed up.",
                                "Laufwerke, Zuweisungen oder Ordner, durch Kommas getrennt. Gesichert wird alles darunter."))
                }
                HStack(spacing: 8) {
                    Text(t("To", "Nach")).frame(width: theme.wide(60), alignment: .leading)
                    Text(model.folder.path).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 4)
                    Button(t("Choose…", "Wählen…")) { chooseFolder() }.themedButton().disabled(model.running)
                    Button(t("Show in Finder", "Im Finder zeigen")) { reveal(model.chosen?.url ?? model.folder) }.themedButton()
                }
                HStack(spacing: 8) {
                    Text(t("Schedule", "Zeitplan")).frame(width: theme.wide(60), alignment: .leading)
                    Picker("", selection: $model.schedule) {
                        Text(t("Off", "Aus")).tag(BackupSchedule.off)
                        Text(t("Daily", "Täglich")).tag(BackupSchedule.daily)
                        Text(t("Weekly", "Wöchentlich")).tag(BackupSchedule.weekly)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: theme.wide(260))
                    .help(t("Backs up by itself when the time has come, while amifleet is open and the Amiga is on. A run in which nothing changed keeps no new state.",
                            "Sichert von selbst, sobald es Zeit ist, solange amifleet offen und der Amiga an ist. Ein Lauf ohne Änderungen legt keinen neuen Stand an."))
                    if model.schedule != .off {
                        Text(t("while amifleet is open", "solange amifleet offen ist")).foregroundColor(theme.secondaryText)
                    }
                    Spacer()
                }
                HStack(spacing: 8) {
                    Text(t("Keep", "Behalten")).frame(width: theme.wide(60), alignment: .leading)
                    Picker("", selection: $model.keep) {
                        ForEach(BackupModel.keepChoices, id: \.self) { n in
                            Text(n == 0 ? t("All states", "Alle Stände") : t("The newest \(n)", "Die neuesten \(n)")).tag(n)
                        }
                    }
                    .labelsHidden().frame(width: theme.wide(170)).disabled(model.running)
                    .accessibilityLabel(t("States to keep", "Stände, die behalten werden"))
                    .help(t("After each backup the states beyond this number go to the Trash, the oldest first. The states that stay are whole: each has every file of its own.",
                            "Nach jeder Sicherung kommen die Stände über dieser Zahl in den Papierkorb, die ältesten zuerst. Die übrigen Stände bleiben vollständig: jeder hat jede seiner Dateien selbst."))
                    if model.keep > 0, model.states.count > model.keep {
                        let n = model.states.count - model.keep
                        Text(t(n == 1 ? "the next backup moves the oldest one to the Trash" : "the next backup moves the \(n) oldest to the Trash",
                               n == 1 ? "die nächste Sicherung legt den ältesten in den Papierkorb" : "die nächste Sicherung legt die \(n) ältesten in den Papierkorb"))
                            .foregroundColor(theme.secondaryText).lineLimit(1)
                    }
                    Spacer()
                }
                if !model.status.isEmpty {
                    Text(model.status).foregroundColor(model.failed ? theme.error : theme.secondaryText)
                        .lineLimit(2).truncationMode(.middle).wholeText(model.status)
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
                .frame(width: theme.wide(230))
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
        .onReceive(NotificationCenter.default.publisher(for: BackupModel.done)) { note in
            if note.object as? UUID == machine.id { model.scheduled(note.userInfo?["note"] as? String ?? "") }
        }
        .onChange(of: model.plan?.state.url) { _ in
            if let found = model.plan { model.plan = nil; askRestoreAll(found.plan, found.state) }
        }
    }

    /// "1 file" and "3 files", "1 Datei" and "3 Dateien".
    private func files(_ n: Int) -> String { t(n == 1 ? "1 file" : "\(n) files", n == 1 ? "1 Datei" : "\(n) Dateien") }

    private func askRestoreAll(_ plan: RestorePlan, _ state: BackupState) {
        let alert = NSAlert()
        let when = state.manifest.taken.formatted(date: .numeric, time: .shortened)
        alert.messageText = t("Put \(files(plan.send.count)) back on \(machine.name)?", "\(files(plan.send.count)) auf \(machine.name) zurückspielen?")
        let changed = plan.send.count - plan.missing
        var text = t("Backup of \(when), \(size(plan.bytes)). ", "Sicherung vom \(when), \(size(plan.bytes)). ")
        text += t("On the Amiga \(changed) \(changed == 1 ? "differs and is" : "differ and are") replaced, \(plan.missing) \(plan.missing == 1 ? "is missing and comes" : "are missing and come") back, \(plan.same) \(plan.same == 1 ? "is the same and stays" : "are the same and stay"). ",
                  "Auf dem Amiga \(changed == 1 ? "weicht 1 ab und wird" : "weichen \(changed) ab und werden") ersetzt, \(plan.missing == 1 ? "1 fehlt und kommt" : "\(plan.missing) fehlen und kommen") zurück, \(plan.same == 1 ? "1 ist gleich und bleibt" : "\(plan.same) sind gleich und bleiben"). ")
        if !plan.extra.isEmpty {
            let n = plan.extra.count
            text += t("\(files(n)) on the Amiga \(n == 1 ? "is" : "are") not in this backup and \(n == 1 ? "is" : "are") left alone. ",
                      "\(files(n)) auf dem Amiga \(n == 1 ? "ist" : "sind") nicht in dieser Sicherung und \(n == 1 ? "bleibt" : "bleiben") unberührt. ")
        }
        text += t("Nothing is deleted on the Amiga.", "Auf dem Amiga wird nichts gelöscht.")
        alert.addButton(withTitle: t("Cancel", "Abbrechen"))
        guard !plan.newer.isEmpty else {
            alert.informativeText = text
            alert.addButton(withTitle: t("Restore \(files(plan.send.count))", "\(files(plan.send.count)) wiederherstellen")).hasDestructiveAction = true
            if alert.runModal() == .alertSecondButtonReturn { model.restoreAll(plan, from: state) }
            return
        }
        // Changed on the Amiga since the backup: replacing them loses that work.
        let n = plan.newer.count
        let names = plan.newer.prefix(5).joined(separator: ", ") + (n > 5 ? ", …" : "")
        text += "\n\n" + t(
            "Careful: \(n == 1 ? "one of them was" : "\(n) of them were") changed on the Amiga after this backup (\(names)). Replacing \(n == 1 ? "it" : "them") brings back the older version.",
            "Achtung: \(n == 1 ? "Eine davon wurde" : "\(n) davon wurden") auf dem Amiga nach dieser Sicherung geändert (\(names)). Beim Ersetzen kommt die ältere Fassung zurück.")
        alert.alertStyle = .warning
        alert.informativeText = text
        let spared = plan.sparingNewer
        if !spared.send.isEmpty {
            alert.addButton(withTitle: t("Restore \(files(spared.send.count)), Keep the Newer", "\(files(spared.send.count)) wiederherstellen, neuere behalten"))
        }
        alert.addButton(withTitle: t(n == 1 ? "Replace the Newer One Too" : "Replace the \(n) Newer Too",
                                     n == 1 ? "Auch die neuere ersetzen" : "Auch die \(n) neueren ersetzen")).hasDestructiveAction = true
        let answer = alert.runModal()
        if spared.send.isEmpty {
            if answer == .alertSecondButtonReturn { model.restoreAll(plan, from: state) }
        } else if answer == .alertSecondButtonReturn {
            model.restoreAll(spared, from: state)
        } else if answer == .alertThirdButtonReturn {
            model.restoreAll(plan, from: state)
        }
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
        HStack {
            Text(t("\(state.manifest.files.count) files from \(state.manifest.roots.joined(separator: ", "))",
                   "\(state.manifest.files.count) Dateien aus \(state.manifest.roots.joined(separator: ", "))")).bold()
            Spacer()
            Button(t("Restore All…", "Alles wiederherstellen…")) { model.planRestore(of: state) }
                .themedButton().disabled(!online || model.running)
                .help(t("Compares this backup with the Amiga and, after asking, puts back what is missing or different there. Nothing is deleted.",
                        "Vergleicht diese Sicherung mit dem Amiga und spielt nach Rückfrage zurück, was dort fehlt oder abweicht. Gelöscht wird nichts."))
        }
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
                Text(t("Could not be read", "Nicht lesbar")).bold().foregroundColor(theme.errorText)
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
