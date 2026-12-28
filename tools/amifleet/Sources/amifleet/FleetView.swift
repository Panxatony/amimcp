// FleetView.swift — the board: one beveled tile per Amiga, Apple-Remote-
// Desktop style, dressed like a Workbench 3.x window.

import SwiftUI
import AmigaKit

struct FleetView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    @Environment(\.openWindow) private var openWindow
    @State private var editing: Machine?          // nil = closed; .some = sheet
    @State private var addingNew = false
    @State private var scanSheet = false
    @State private var rebooting: Machine?        // confirming "Restart"
    @State private var rebootError: String?
    @State private var forgetting: Machine?       // confirming "Forget certificate"
    @State private var removing: Machine?         // confirming "Remove"

    private var columns: [GridItem] { [GridItem(.adaptive(minimum: theme.wide(340)), spacing: 12)] }

    var body: some View {
        VStack(spacing: 0) {
            WindowBar {
                Text("amifleet").font(theme.font(13)).titleText().bold()
                Text(t("\(fleet.machines.count) machine\(fleet.machines.count == 1 ? "" : "s"), \(onlineCount) online",
                       "\(fleet.machines.count) Rechner, \(onlineCount) online"))
                    .font(theme.font(11)).titleText(secondary: true)
            } controls: {
                Button(fleet.scanning ? t("Scanning…", "Suche läuft…") : t("Scan LAN…", "LAN durchsuchen…")) { scanSheet = true }
                    .themedButton().disabled(fleet.scanning)
                Button(t("Add…", "Hinzufügen…")) { addingNew = true }.themedButton()
                    .help(t("Add a machine (⌘N)", "Rechner hinzufügen (⌘N)"))
                Button(t("Refresh", "Aktualisieren")) { fleet.refreshNow() }.themedButton()
                    .keyboardShortcut("r").help(t("Ask every machine now (⌘R)", "Alle Rechner jetzt abfragen (⌘R)"))
            }

            if let problem = fleet.storageProblem {
                Text("Tokens: \(problem)").font(theme.font(11)).foregroundColor(.black)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6).background(theme.warning)
            }

            if fleet.machines.isEmpty {
                EmptyFleetView(scan: { scanSheet = true }, add: { addingNew = true },
                               scanning: fleet.scanning)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(fleet.machines) { m in
                            MachineTile(machine: m, status: fleet.status[m.id] ?? MachineStatus())
                                .overlay(Rectangle().stroke(theme.accent, lineWidth: fleet.selected == m.id ? 3 : 0))
                                .accessibilityAddTraits(fleet.selected == m.id ? .isSelected : [])
                                .simultaneousGesture(TapGesture().onEnded {
                                    fleet.selected = m.id
                                    fleet.keys?.window?.makeFirstResponder(fleet.keys)
                                })
                                .contextMenu {
                                    Button(t("Open Screen", "Bildschirm öffnen")) { openWindow(id: "screen", value: m.id) }
                                    Button(t("Files", "Dateien")) { openWindow(id: "files", value: m.id) }
                                    Button("Shell") { openWindow(id: "shell", value: m.id) }
                                    Button("Tasks") { openWindow(id: "tasks", value: m.id) }
                                    Divider()
                                    Button(t("Report", "Bericht")) { openWindow(id: "detail", value: m.id) }
                                    Button(t("Boot sequence", "Boot-Ablauf")) { openWindow(id: "boot", value: m.id) }
                                    Button(t("Last crash", "Letzter Absturz")) { openWindow(id: "crash", value: m.id) }
                                    Button(t("Backup", "Sicherung")) { openWindow(id: "backup", value: m.id) }
                                    Button(t("Packages", "Pakete")) { openWindow(id: "packages", value: m.id) }
                                    Button("VNC") { openWindow(id: "vnc", value: m.id) }
                                    Button("ARexx") { openWindow(id: "arexx", value: m.id) }
                                    Divider()
                                    Button(t("Copy Values", "Werte kopieren")) {
                                        copyToClipboard(fleet.status[m.id, default: MachineStatus()].summary(of: m, t))
                                    }
                                    Button(t("Copy Address", "Adresse kopieren")) { copyToClipboard(m.host) }
                                    Divider()
                                    Button(t("Edit…", "Bearbeiten…")) { editing = m }
                                    if let st = fleet.status[m.id], st.online, st.supports(.reboot) {
                                        Button(t("Restart Amiga…", "Amiga neu starten…")) { rebooting = m }
                                    }
                                    if m.client.hasPinnedCertificate {
                                        Button(t("Forget certificate…", "Zertifikat vergessen…")) { forgetting = m }
                                    }
                                    if fleet.reserving.contains(m.id) {
                                        Button(t("Give Up the Reservation", "Reservierung freigeben")) { fleet.unreserve(m) }
                                    } else if let st = fleet.status[m.id], st.online, st.supports(.leases) {
                                        Button(t("Reserve Amiga", "Amiga reservieren")) { fleet.reserve(m) }
                                    }
                                    Divider()
                                    Button(t("Remove…", "Entfernen…"), role: .destructive) { removing = m }
                                }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .background(theme.background)
        .navigationTitle(t("amifleet — Amiga fleet", "amifleet — Amiga-Flotte"))
        .sheet(isPresented: $addingNew) { MachineSheet(existing: nil) }
        .onReceive(NotificationCenter.default.publisher(for: .addMachine)) { _ in addingNew = true }
        .background(BoardKeys(fleet: fleet) { openWindow(id: "screen", value: $0.id) })
        .onChange(of: fleet.asked) { ask in
            guard let ask, let m = fleet.machine(ask.machine) else { return }
            fleet.asked = nil
            switch ask.kind {
            case .edit: editing = m
            case .restart: rebooting = m
            case .forget: forgetting = m
            case .remove: removing = m
            }
        }
        .sheet(item: $editing) { m in MachineSheet(existing: m) }
        .sheet(isPresented: $scanSheet) { ScanSheet() }
        .alert(t("Restart \(rebooting?.name ?? "")?", "\(rebooting?.name ?? "") neu starten?"),
               isPresented: Binding(get: { rebooting != nil }, set: { if !$0 { rebooting = nil } }),
               presenting: rebooting) { m in
            Button(t("Restart", "Neu starten"), role: .destructive) {
                Task {
                    do { try await m.client.reboot() }
                    catch { rebootError = "\(m.name): \(error.localizedDescription)" }
                }
            }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        } message: { _ in
            Text(t("Unsaved work on the Amiga is lost. It comes back here only if amiagent starts at boot.",
                   "Nicht gesicherte Arbeit auf dem Amiga geht verloren. Hier erscheint er nur wieder, wenn amiagent beim Hochfahren startet."))
        }
        .alert(t("Restart failed", "Neustart fehlgeschlagen"),
               isPresented: Binding(get: { rebootError != nil }, set: { if !$0 { rebootError = nil } })) {
        } message: { Text(rebootError ?? "") }
        .alert(t("Remove \(removing?.name ?? "") from amifleet?", "\(removing?.name ?? "") aus amifleet entfernen?"),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { m in
            Button(t("Remove", "Entfernen"), role: .destructive) { fleet.remove(m) }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        } message: { _ in
            Text(t("Its token is deleted from the keychain, and its open windows go empty: "
                   + "save what you are editing there first. Nothing changes on the Amiga.",
                   "Sein Token wird aus dem Schlüsselbund gelöscht, und seine offenen Fenster werden leer: "
                   + "Sichere vorher, was du dort bearbeitest. Auf dem Amiga ändert sich nichts."))
        }
        .alert(t("Forget the TLS certificate of \(forgetting?.name ?? "")?", "TLS-Zertifikat von \(forgetting?.name ?? "") vergessen?"),
               isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
               presenting: forgetting) { m in
            Button(t("Forget", "Vergessen"), role: .destructive) { m.client.forgetCertificate(); fleet.refreshNow() }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        } message: { _ in
            Text(t("Do this only if you reinstalled the agent or removed its TLS. "
                   + "amifleet will trust the next certificate it sees, or connect unencrypted if there is none.",
                   "Nur sinnvoll, wenn du den Agenten neu installiert oder sein TLS entfernt hast. "
                   + "amifleet vertraut dann dem nächsten Zertifikat oder verbindet sich unverschlüsselt, wenn es keines gibt."))
        }
    }

    private var onlineCount: Int {
        fleet.machines.filter { fleet.status[$0.id]?.online == true }.count
    }
}

/// The board's keys: arrows move the selection, Return opens the screen.
private struct BoardKeys: NSViewRepresentable {
    let fleet: Fleet
    let open: (Machine) -> Void

    func makeNSView(context: Context) -> Catcher {
        let view = Catcher()
        view.fleet = fleet; view.open = open
        fleet.keys = view
        return view
    }
    func updateNSView(_ view: Catcher, context: Context) { view.open = open }

    final class Catcher: NSView {
        weak var fleet: Fleet?
        var open: (Machine) -> Void = { _ in }
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {
            guard let fleet, !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
            switch event.keyCode {
            case 123, 126: fleet.step(-1)                       // left, up
            case 124, 125: fleet.step(1)                        // right, down
            case 36, 76:                                        // Return, Enter
                if let m = fleet.chosen, fleet.status[m.id]?.online == true { open(m) }
            case 53: fleet.selected = nil                       // Esc
            default: super.keyDown(with: event)
            }
        }
    }
}

struct EmptyFleetView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let scan: () -> Void
    let add: () -> Void
    let scanning: Bool

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "desktopcomputer").font(.system(size: 48)).accessibilityHidden(true)
                .foregroundColor(theme.accentText)
            Text(t("No machines yet", "Noch keine Rechner")).font(theme.font(15)).bold()
            Text(t("""
                 amifleet talks straight to the amiagent daemon on each Amiga —
                 there is no server to install. Start amiagent on a machine
                 (with a token), then find it here.
                 """, """
                 amifleet spricht direkt mit dem Dienst amiagent auf jedem Amiga,
                 ein Server ist nicht nötig. Starte amiagent auf einem Rechner
                 (mit Token) und suche ihn dann hier.
                 """))
                .font(theme.font(11)).foregroundColor(theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                // Fixed, not maxWidth: the window's minimum height is measured at
                // the narrowest width, where this would wrap to one letter a line.
                .frame(width: theme.wide(380))
            HStack(spacing: 10) {
                Button(scanning ? t("Scanning…", "Suche läuft…") : t("Scan my network", "Netzwerk durchsuchen")) { scan() }
                    .themedButton().disabled(scanning)
                Button(t("Add a machine…", "Rechner hinzufügen…")) { add() }.themedButton()
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct MachineTile: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    @Environment(\.openWindow) private var openWindow
    let machine: Machine
    let status: MachineStatus

    var body: some View {
        VStack(spacing: 0) {
            // title strip, like a WB window drag bar
            HStack(spacing: 6) {
                StateMark(state: state)
                Text(machine.name).font(theme.font(12)).bold().titleText()
                Text(machine.host).font(theme.font(10)).titleText(secondary: true)
                // In words too: the colour alone tells nothing to who cannot see it.
                if let word = state.word(t) {
                    Text(word).font(theme.font(10)).bold().titleText(secondary: true)
                }
                Spacer()
                if status.online, let tls = status.encrypted {
                    Image(systemName: tls ? "lock.fill" : "lock.open")
                        .font(.system(size: 9)).titleText(secondary: true)
                        .accessibilityLabel(tls ? t("Encrypted", "Verschlüsselt") : t("Not encrypted", "Nicht verschlüsselt"))
                        .help(tls ? t("Encrypted (TLS, pinned certificate)", "Verschlüsselt (TLS, bekanntes Zertifikat)")
                                  : t("Not encrypted — token and data travel in cleartext", "Nicht verschlüsselt: Token und Daten gehen im Klartext übers Netz"))
                }
                if let ms = status.latencyMs {
                    Text("\(ms) ms").font(theme.font(10)).titleText(secondary: true)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .titleBar(active: status.online)

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 34)).accessibilityHidden(true)
                    .foregroundColor(status.online ? theme.accent : theme.disabled)
                    .frame(width: 52, height: 52)
                    .background(theme.inset(0.35))
                    .bevel(sunken: true)

                VStack(alignment: .leading, spacing: 3) {
                    row("Agent", status.agent)
                    row("CPU", "\(status.cpu)  KS \(status.kickstart)")
                    if let chip = status.ram(status.memory?.chip, "chipram_free") {
                        ramRow("Chip", chip)
                        if let fast = status.ram(status.memory?.fast, "fastram_free") { ramRow("Fast", fast) }
                    } else {
                        row("RAM", status.ramLine())
                    }
                    if status.online, let up = status.uptime { row("Uptime", AmigaLoad.duration(up)) }
                    if status.online, let load = status.load {
                        HStack(spacing: 6) {
                            Text(t("Load", "Last")).font(theme.font(11)).foregroundColor(theme.secondaryText)
                                .frame(width: theme.wide(44), alignment: .leading)
                            LoadCurve(history: status.loads).frame(width: 90, height: 18)
                            Text(load.percent.map { "\($0) %" } ?? "…").font(theme.font(11)).foregroundColor(theme.text)
                        }
                    }
                    if status.online, let lease = status.lease, lease.blocksUs {
                        Text(leaseText(lease)).font(theme.font(10)).foregroundColor(theme.errorText)
                            .lineLimit(2)
                            .wholeText(leaseText(lease) + "\n" + t("Shell, screen and files are refused until then.",
                                    "Shell, Bildschirm und Dateien sind bis dahin gesperrt."))
                    }
                    if status.online, let lease = status.lease, !lease.blocksUs, let ours = ownLeaseText(lease) {
                        Text(ours).font(theme.font(10)).foregroundColor(theme.accentText).lineLimit(2)
                            .wholeText(ours + "\n" + t("Other programs are refused meanwhile. Give it up in the Amiga menu.",
                                    "Andere Programme werden so lange abgewiesen. Freigeben im Menü Amiga."))
                    }
                    if let why = fleet.leaseTrouble[machine.id] {
                        Text(t("Not reserved: \(why)", "Nicht reserviert: \(why)")).font(theme.font(10))
                            .foregroundColor(theme.errorText).lineLimit(2)
                            .wholeText(t("Not reserved: \(why)", "Nicht reserviert: \(why)"))
                    }
                    if status.online { BusyNote(host: machine.host) }
                    if status.crashUnseen, let last = status.last {
                        Button { openWindow(id: "crash", value: machine.id) } label: {
                            Text(crashText(last)).font(theme.font(10)).foregroundColor(theme.errorText)
                                .underline().lineLimit(2).multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.plain)
                        .help(t("Show what is known about it", "Zeigen, was darüber bekannt ist"))
                    }
                    if !status.online, let err = status.lastError {
                        Text(err).font(theme.font(10)).foregroundColor(theme.errorText)
                            .lineLimit(2).wholeText(err)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(8)

            HStack(spacing: 8) {
                Button(t("Screen", "Bildschirm")) { openWindow(id: "screen", value: machine.id) }
                    .themedButton().disabled(!status.online)
                Button(t("Files", "Dateien")) { openWindow(id: "files", value: machine.id) }
                    .themedButton().disabled(!status.online)
                    .help(t("Browse the Amiga's drives and edit text files", "Laufwerke durchsuchen und Textdateien bearbeiten"))
                Button("Shell") { openWindow(id: "shell", value: machine.id) }
                    .themedButton().disabled(!status.online)
                    .help(t("Type AmigaDOS commands", "AmigaDOS-Befehle eingeben"))
                Button("Tasks") { openWindow(id: "tasks", value: machine.id) }
                    .themedButton().disabled(!status.online)
                    .help(t("Running tasks and their priorities", "Laufende Tasks und ihre Prioritäten"))
                Spacer()
            }
            .padding(.horizontal, 8).padding(.bottom, 8)
        }
        .background(theme.card)
        .bevel()
    }

    private func crashText(_ last: AmigaLast) -> String {
        let alert = last.alert.map { String(format: "%08X", $0) }
        if last.crashed {
            return alert.map { t("Crashed, last alert \($0)", "Abgestürzt, letzter Alert \($0)") }
                ?? t("Went down without an alert", "Ohne Alert ausgefallen")
        }
        return t("Alert \(alert ?? "")", "Alert \(alert ?? "")")
    }

    private var state: MachineState {
        !status.online ? .off : status.lease?.paused == true ? .paused : status.lease?.blocksUs == true ? .taken : .on
    }

    private func leaseText(_ l: LeaseStatus) -> String {
        if l.paused { return t("Paused at the Amiga", "Am Amiga pausiert") }
        let left = l.secondsLeft >= 60 ? "\(l.secondsLeft / 60) min" : "\(l.secondsLeft) s"
        return t("In use by \(l.holder), \(left) left", "Belegt von \(l.holder), noch \(left)")
            + (l.note.isEmpty || l.note == "amifleet" ? "" : ": \(l.note)")
            + (l.place.map { t(". This Mac waits, place \($0)", ". Dieser Mac wartet, Platz \($0)") } ?? "")
    }

    /// What to say while this Mac holds the Amiga; nil if it does not.
    private func ownLeaseText(_ l: LeaseStatus) -> String? {
        guard l.mine else { return nil }
        return t("Reserved for this Mac (\(l.you))", "Für diesen Mac reserviert (\(l.you))")
            + (l.queued > 0 ? t(", \(l.queued) waiting", ", \(l.queued) warten") : "")
    }

    private func ramRow(_ label: String, _ ram: (free: Int, used: Double)) -> some View {
        HStack(spacing: 6) {
            Text(label).font(theme.font(11)).foregroundColor(theme.secondaryText)
                .frame(width: theme.wide(44), alignment: .leading)
            FillBar(part: ram.used).frame(width: 90)
            Text(t("\(MachineStatus.ramSize(ram.free)) free", "\(MachineStatus.ramSize(ram.free)) frei"))
                .font(theme.font(11)).foregroundColor(theme.text).lineLimit(1)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(label).font(theme.font(11)).foregroundColor(theme.secondaryText)
                .frame(width: theme.wide(44), alignment: .leading)
            Text(value).font(theme.font(11)).foregroundColor(theme.text)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}

/// Add a new machine, or edit an existing one (`existing != nil`).
struct MachineSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    let existing: Machine?

    @State private var name: String
    @State private var host: String
    @State private var port: String
    @State private var token: String

    init(existing: Machine?) {
        self.existing = existing
        _name = State(initialValue: existing?.name ?? "")
        _host = State(initialValue: existing?.host ?? "")
        _port = State(initialValue: String(existing?.port ?? 7846))
        _token = State(initialValue: existing?.token ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(existing == nil ? t("Add a machine", "Rechner hinzufügen") : t("Edit machine", "Rechner bearbeiten")).font(theme.font(13)).bold()
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow { Text("Name").font(theme.font()); TextField("A1200", text: $name).themedField() }
                GridRow { Text("Host").font(theme.font()); TextField("192.168.0.x", text: $host).themedField() }
                GridRow { Text("Port").font(theme.font()); TextField("7846", text: $port).themedField() }
                GridRow { Text("Token").font(theme.font()); TokenField(text: $token) }
            }
            Text(LocalizedStringKey(t("The token is whatever you passed to `amiagent TOKEN=…`. Leave blank only if the agent runs open.",
                                      "Das Token ist der Wert aus `amiagent TOKEN=…`. Nur leer lassen, wenn der Agent ohne Token läuft.")))
                .font(theme.font(10)).foregroundColor(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(t("Cancel", "Abbrechen")) { dismiss() }.themedButton().keyboardShortcut(.cancelAction)
                Button(existing == nil ? t("Add", "Hinzufügen") : t("Save", "Sichern")) {
                    let m = Machine(id: existing?.id ?? UUID(),
                                    name: name.isEmpty ? host : name, host: host,
                                    port: UInt16(port) ?? 7846, token: token)
                    if existing == nil { fleet.add(m) } else { fleet.update(m) }
                    dismiss()
                }
                .themedButton().keyboardShortcut(.defaultAction)
                .disabled(host.isEmpty)
            }
        }
        .padding(16)
        .frame(width: theme.wide(400))
        .background(theme.background)
    }
}

/// Scan the Mac's own subnet(s) for agents, tagging found machines with a token.
struct ScanSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(t("Scan for Amigas", "Amigas suchen")).font(theme.font(13)).bold()
            Text(t("""
                 Asks this Mac's local network who is there (agents from 0.22 answer,
                 on any port) and then tries port 7846 on every address for older ones.
                 Enter the token your agents use so amifleet can talk to them —
                 leave it blank if they run without one.
                 """, """
                 Fragt im lokalen Netzwerk dieses Macs, wer da ist (Agenten ab 0.22
                 antworten, auf jedem Port), und probiert danach für ältere Port 7846
                 auf jeder Adresse. Gib das Token deiner Agenten ein, damit amifleet mit ihnen sprechen
                 kann. Laufen sie ohne Token, lass das Feld leer.
                 """))
                .font(theme.font(11)).foregroundColor(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Token").font(theme.font())
                TokenField(text: $token)
            }
            HStack {
                Spacer()
                Button(t("Cancel", "Abbrechen")) { dismiss() }.themedButton().keyboardShortcut(.cancelAction)
                Button(t("Scan", "Suchen")) { fleet.scan(token: token); dismiss() }.themedButton()
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: theme.wide(420))
        .background(theme.background)
    }
}

/// A token is a secret: hidden unless asked for.
struct TokenField: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @Binding var text: String
    @State private var shown = false

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if shown { TextField(t("your agent's token", "Token deines Agenten"), text: $text) }
                else { SecureField(t("your agent's token", "Token deines Agenten"), text: $text) }
            }
            .themedField()
            Toggle(t("Show", "Anzeigen"), isOn: $shown).toggleStyle(.checkbox).font(theme.font(11))
        }
    }
}

extension Notification.Name {
    /// File ▸ Add Machine…, from the menu bar.
    static let addMachine = Notification.Name("amifleet.addMachine")
}

/// CPU load over the last five minutes, the present at the right edge.
struct LoadCurve: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let history: LoadHistory

    var body: some View {
        Canvas { g, size in
            guard let end = history.points.last?.at else { return }
            let line = history.points.map { p in
                CGPoint(x: size.width * (1 - end.timeIntervalSince(p.at) / LoadHistory.span),
                        y: (size.height - 2) * (1 - CGFloat(p.percent) / 100) + 1)
            }
            var curve = Path(), area = Path()
            curve.addLines(line)
            area.addLines([CGPoint(x: line[0].x, y: size.height)] + line + [CGPoint(x: size.width, y: size.height)])
            g.fill(area, with: .color(theme.gauge(0).opacity(0.3)))
            g.stroke(curve, with: .color(theme.gauge(0)), lineWidth: 1.5)
        }
        .background(theme.section)
        .overlay(Rectangle().stroke(theme.outline, lineWidth: 0.5))
        .help(label).accessibilityElement().accessibilityLabel(label)
    }
    private var label: String {
        let now = history.points.last.map { "\($0.percent) %" } ?? "–"
        return t("CPU load over the last 5 minutes, now \(now)", "CPU-Last der letzten 5 Minuten, jetzt \(now)")
    }
}

/// How full something is: blue, then amber from 90 %, red from 97 %.
struct FillBar: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let part: Double

    var body: some View {
        GeometryReader { g in
            Rectangle().fill(theme.gauge(part)).frame(width: g.size.width * min(1, max(0, part)))
        }
        .frame(height: 8)
        .background(theme.section)
        .overlay(Rectangle().stroke(theme.outline, lineWidth: 0.5))
        .help(t("\(percent) % in use", "\(percent) % belegt"))
        .accessibilityElement()
        .accessibilityLabel(t("\(percent) % in use", "\(percent) % belegt"))
    }
    private var percent: Int { Int((part * 100).rounded()) }
}

/// What the light on a tile says.
enum MachineState {
    case on, off, taken, paused

    /// The word beside the name; nothing while all is well.
    func word(_ t: Language) -> String? {
        switch self {
        case .on: return nil
        case .off: return t("off", "aus")
        case .taken: return t("in use", "belegt")
        case .paused: return t("paused", "pausiert")
        }
    }

    /// For VoiceOver, where "on" has to be said as well.
    func spoken(_ t: Language) -> String { word(t) ?? t("on", "an") }
}

/// The light: a colour and a shape of its own for each state, so that it
/// reads without colour too.
struct StateMark: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let state: MachineState

    var body: some View {
        Group {
            switch state {
            case .on: Circle().fill(.green).overlay(Circle().stroke(theme.outline, lineWidth: 0.5))
            case .off: Circle().stroke(.red, lineWidth: 2).padding(1)
            case .taken: Rectangle().fill(.orange).overlay(Rectangle().stroke(theme.outline, lineWidth: 0.5))
            case .paused:
                HStack(spacing: 2) { Rectangle().fill(.orange); Rectangle().fill(.orange) }
            }
        }
        .frame(width: 9, height: 9)
        .accessibilityElement()
        .accessibilityLabel(t("State", "Zustand"))
        .accessibilityValue(state.spoken(t))
    }
}

extension MachineStatus {
    /// What the tile shows, as lines of text for the clipboard.
    func summary(of machine: Machine, _ t: Language) -> String {
        var lines = ["\(machine.name) (\(machine.host))"]
        guard online else {
            lines.append(t("off", "aus") + (lastError.map { ": " + $0 } ?? ""))
            return lines.joined(separator: "\n")
        }
        lines.append("Agent: \(agent)")
        lines.append("CPU: \(cpu)  KS \(kickstart)")
        if let chip = ram(memory?.chip, "chipram_free") {
            lines.append("Chip: " + t("\(Self.ramSize(chip.free)) free", "\(Self.ramSize(chip.free)) frei"))
            if let fast = ram(memory?.fast, "fastram_free") {
                lines.append("Fast: " + t("\(Self.ramSize(fast.free)) free", "\(Self.ramSize(fast.free)) frei"))
            }
        } else {
            lines.append("RAM: " + ramLine())
        }
        if let up = uptime { lines.append("Uptime: " + AmigaLoad.duration(up)) }
        if let percent = load?.percent { lines.append(t("Load", "Last") + ": \(percent) %") }
        if let ms = latencyMs { lines.append(t("Answer", "Antwort") + ": \(ms) ms") }
        return lines.joined(separator: "\n")
    }
}
