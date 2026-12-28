// ArexxView.swift — write ARexx, run it on the Amiga, keep it for next time.

import SwiftUI
import AmigaKit

struct SavedScript: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var text: String

    /// Shipped with the app; can be opened and run, not deleted.
    static func builtIn(_ t: Language) -> [SavedScript] {
        [SavedScript(name: t("Unfreeze IMP", "IMP lösen"), text: """
         /* \(t("Drops the imp3 player to priority -1, so that a spinning", "Setzt den Player imp3 auf Priorität -1, damit eine hängende"))
            \(t("user interface cannot starve the MP3 decoder.", "Oberfläche den MP3-Decoder nicht ausbremst."))         */
         options results
         if ~show('P','AMIAGENT') then return 'no AMIAGENT port - needs amiagent 0.12+'
         address 'AMIAGENT'
         'TASKPRI "imp3" -1'
         if rc = 5 then return 'no imp3 task running on this machine'
         if rc ~= 0 then return 'TASKPRI failed, rc=' || rc
         return 'decoder protected: ' || result
         """),
         SavedScript(name: t("Agent commands", "Befehle des Agenten"), text: """
         /* \(t("What the agent's own port understands", "Was der Port des Agenten selbst versteht")) */
         options results
         address 'AMIAGENT'
         'HELP'
         return result
         """)]
    }

    static func template(port: String) -> String {
        """
        options results
        address '\(port.replacingOccurrences(of: "'", with: "''"))'
        'HELP'
        return rc result
        """
    }
}

/// The user's scripts, shared by all machines.
@MainActor
final class ScriptLibrary: ObservableObject {
    static let shared = ScriptLibrary()
    static let defaultsKey = "amifleet.arexx"
    private let defaults: UserDefaults
    @Published private(set) var scripts: [SavedScript]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        scripts = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode([SavedScript].self, from: $0) } ?? []
    }

    /// Saving under a name already used replaces that script.
    func save(_ name: String, _ text: String) {
        if let i = scripts.firstIndex(where: { $0.name == name }) { scripts[i].text = text }
        else { scripts.append(SavedScript(name: name, text: text)) }
        store()
    }
    func delete(_ script: SavedScript) { scripts.removeAll { $0.id == script.id }; store() }
    private func store() { defaults.set(try? JSONEncoder().encode(scripts), forKey: Self.defaultsKey) }
}

struct ArexxView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let machine: Machine
    @ObservedObject private var library = ScriptLibrary.shared

    @State private var ports: [String] = []
    @State private var allPorts = false
    @State private var portError = ""
    @State private var text = ""
    @State private var name = ""
    @State private var original = ""            // text as loaded or saved
    /// Unsaved text, kept in case the window is closed.
    @AppStorage("amifleet.arexx.draft") private var draft = ""
    @State private var running = false
    @State private var output = ""
    @State private var failed = false
    @State private var naming = false
    @State private var newName = ""
    @State private var pending: (name: String, text: String)?   // would replace unsaved text
    @State private var deleting: SavedScript?

    var body: some View {
        VStack(spacing: 0) {
            WindowBar {
                Text(name.isEmpty ? t("New script", "Neues Skript") : name).font(theme.font(12)).bold().titleText().lineLimit(1)
            } controls: {
                Button(t("New", "Neu")) { open("", "") }.themedButton()
                Button(t("Save…", "Sichern…")) { newName = name; naming = true }
                    .themedButton().keyboardShortcut("s").disabled(isBlank)
                Button(running ? t("Running…", "Läuft…") : t("Run", "Ausführen")) { run() }
                    .themedButton().keyboardShortcut("r").disabled(running || isBlank)
            }

            HStack(spacing: 0) {
                sidebar.frame(width: theme.wide(210))
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    PlainTextView(text: $text, editable: true, theme: theme).bevel(sunken: true)
                    ScrollView {
                        Text(output.isEmpty ? t("The result appears here: whatever the script hands to return. Output of say is not transmitted.",
                                                "Hier erscheint das Ergebnis, also was das Skript mit return zurückgibt. Ausgaben von say werden nicht übertragen.") : output)
                            .font(theme.mono(11))
                            .foregroundColor(failed ? theme.error : output.isEmpty ? theme.secondaryText : theme.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                    .frame(height: 120)
                    .background(theme.inset(0.4)).bevel(sunken: true)
                    Text(t("While a script runs, the agent answers status requests only (from 0.21; before that, nothing) and keeps everything else until it has ended. One that never ends blocks it until you type HI in a Shell on the Amiga.",
                           "Solange ein Skript läuft, beantwortet der Agent nur Statusabfragen (ab 0.21, davor gar nichts) und hält alles andere zurück, bis es endet. Endet es nie, hilft nur HI in einer Shell am Amiga."))
                        .font(theme.font(10)).foregroundColor(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
            }
        }
        .frame(minWidth: 560, minHeight: 380)
        .background(theme.background)
        .navigationTitle("\(machine.name) — ARexx")
        .onAppear { if text.isEmpty { text = draft } }
        .onChange(of: text) { draft = $0 == original ? "" : $0 }
        .onChange(of: original) { draft = text == $0 ? "" : text }
        .task { await loadPorts() }
        .alert(t("Save script", "Skript sichern"), isPresented: $naming) {
            TextField(t("Name", "Name"), text: $newName)
            Button(t("Save", "Sichern")) {
                let n = newName.trimmingCharacters(in: .whitespaces)
                guard !n.isEmpty else { return }
                library.save(n, text); name = n; original = text
            }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        } message: {
            Text(t("A script of the same name is replaced.", "Ein Skript mit demselben Namen wird ersetzt."))
        }
        .alert(t("Discard your changes?", "Änderungen verwerfen?"),
               isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
            Button(t("Discard", "Verwerfen"), role: .destructive) { if let p = pending { show(p.name, p.text) } }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        }
        .alert(t("Delete “\(deleting?.name ?? "")”?", "„\(deleting?.name ?? "")“ löschen?"),
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { s in
            Button(t("Delete", "Löschen"), role: .destructive) { library.delete(s) }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        }
    }

    private var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                heading(t("Scripts", "Skripte"))
                ForEach(SavedScript.builtIn(t), id: \.name) { s in row(s.name) { open(s.name, s.text) } }
                ForEach(library.scripts) { s in
                    row(s.name) { open(s.name, s.text) }
                        .contextMenu { Button(t("Delete…", "Löschen…"), role: .destructive) { deleting = s } }
                }
                HStack {
                    heading(t("Programs", "Programme"))
                    Spacer()
                    Button("⟳") { Task { await loadPorts() } }.buttonStyle(.plain).foregroundColor(theme.text)
                        .help(t("Look again", "Neu suchen"))
                        .accessibilityLabel(t("Look for programs again", "Programme neu suchen"))
                }
                .padding(.top, 10)
                if !portError.isEmpty {
                    Text(portError).font(theme.font(10)).foregroundColor(theme.errorText).padding(.horizontal, 6)
                }
                ForEach(shownPorts, id: \.self) { p in
                    row(p) { open("", SavedScript.template(port: p)) }
                        .help(t("Start a script for this program", "Skript für dieses Programm beginnen"))
                }
                Toggle(t("Show all ports", "Alle Ports zeigen"), isOn: $allPorts)
                    .toggleStyle(.checkbox).font(theme.font(10)).foregroundColor(theme.text).padding(6)
                    .help(t("Also those that are probably not meant for ARexx", "Auch solche, die vermutlich nicht für ARexx gedacht sind"))
            }
            .padding(6)
        }
    }

    /// ARexx ports are upper case by convention; the rest is mostly internal.
    private var shownPorts: [String] {
        Array(Set(ports)).filter { allPorts || ($0 == $0.uppercased() && $0.contains(where: \.isLetter) && $0 != "REXX") }.sorted()
    }

    private func heading(_ s: String) -> some View {
        Text(s).font(theme.font(11)).bold().foregroundColor(theme.text).padding(.horizontal, 6)
    }

    private func row(_ s: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(s).font(theme.font(11)).foregroundColor(theme.text).lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(!name.isEmpty && s == name ? theme.section : .clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func open(_ name: String, _ text: String) {
        if self.text != original { pending = (name, text) } else { show(name, text) }
    }

    private func show(_ name: String, _ text: String) {
        self.name = name; self.text = text; original = text
        output = ""; failed = false
    }

    private func loadPorts() async {
        do { ports = try await machine.client.rexxPorts(); portError = "" }
        catch { portError = error.localizedDescription }
    }

    private func run() {
        running = true; failed = false; output = ""
        Task {
            defer { running = false }
            let started = Date()
            do {
                let (rc, result) = try await machine.client.arexx(text, timeout: 120)
                failed = rc != 0
                output = rc == 0 ? (result.isEmpty ? t("(finished, no result)", "(fertig, kein Ergebnis)") : result)
                    : t("The script ended with code \(rc). A code of 10 or more usually means an error in the script; ARexx does not pass on which.",
                        "Das Skript endete mit Code \(rc). Ab 10 ist es meist ein Fehler im Skript, welcher genau, gibt ARexx nicht weiter.")
            } catch {
                failed = true
                output = error.localizedDescription
                if Date().timeIntervalSince(started) > 110 {
                    output += "\n" + t("The script is probably still running, and the agent waits for it.",
                                       "Das Skript läuft vermutlich noch, und der Agent wartet darauf.")
                }
            }
        }
    }
}
