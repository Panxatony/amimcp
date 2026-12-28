// PackagesView.swift — what amipkg has installed on the Amiga. Only looks:
// installing and removing stay with amipkg.

import SwiftUI
import AmigaKit

struct PackagesView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let machine: Machine

    @State private var list: AmigaPackageList?
    @State private var loaded = false
    @State private var updates: [String: String]?
    @State private var files: [String: [String]] = [:]
    @State private var open: Set<String> = []
    @State private var filter = ""
    @FocusState private var filtering: Bool
    @State private var drawer = ""
    @State private var note = ""
    @State private var failed = false
    @State private var busy = false

    /// Where amipkg is, per machine, if it can't be found by itself.
    private static let defaultsKey = "amifleet.amipkg"
    private static var drawers: [String: String] { UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:] }
    private static func remember(_ drawer: String, _ machine: UUID) {
        var all = drawers
        all[machine.uuidString] = drawer.isEmpty ? nil : drawer
        if all != drawers { UserDefaults.standard.set(all, forKey: defaultsKey) }
    }
    static func forget(_ machine: UUID) { remember("", machine) }

    var body: some View {
        VStack(spacing: 0) {
            WindowBar {
                Text(heading)
                    .font(theme.font(12)).bold().titleText()
            } controls: {
                TextField(t("Filter", "Filtern"), text: $filter).themedField().frame(width: 130)
                    .focused($filtering)
                    .background(Button("") { filtering = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true))
                Button(t("Check for updates", "Updates prüfen")) { Task { await check() } }.themedButton().disabled(busy || list == nil)
                Button(busy ? "…" : t("Refresh", "Aktualisieren")) { Task { await load() } }.themedButton().disabled(busy).keyboardShortcut("r")
            }

            if loaded, list == nil { missing } else { packages }

            VStack(alignment: .leading, spacing: 3) {
                if !note.isEmpty { Text(note).foregroundColor(failed ? theme.error : theme.text).textSelection(.enabled) }
                if list != nil {
                    Text(t("Installed with amipkg. Click a package to see its files. To install or remove one, use amipkg on the Amiga.",
                           "Mit amipkg installiert. Ein Klick auf ein Paket zeigt seine Dateien. Installieren und Entfernen geht mit amipkg auf dem Amiga."))
                }
            }
            .font(theme.font(10)).foregroundColor(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(minWidth: 520, minHeight: 300)
        .background(theme.background)
        .navigationTitle("\(machine.name) — \(t("Packages", "Pakete"))")
        .task { if !loaded { drawer = Self.drawers[machine.id.uuidString] ?? ""; await load() } }
    }

    private var heading: String {
        guard let n = list?.packages.count else { return t("Packages", "Pakete") }
        return n == 1 ? t("1 package", "1 Paket") : t("\(n) packages", "\(n) Pakete")
    }

    private var packages: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) { ForEach(shown) { row($0) } }.padding(4)
        }
        .background(theme.inset(0.4)).bevel(sunken: true).padding(8)
    }

    private var missing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(t("amipkg was not found on this Amiga.", "amipkg wurde auf diesem Amiga nicht gefunden.")).font(theme.font(12)).bold()
            Text(t("If it is installed, it may have been set up without the assign AMIPKG:. Enter the drawer it is in, then.",
                   "Falls es installiert ist, wurde es womöglich ohne die Zuweisung AMIPKG: eingerichtet. Gib dann die Schublade an, in der es liegt."))
            HStack {
                TextField("Work:amipkg", text: $drawer).themedField().frame(maxWidth: 260).onSubmit { Task { await load() } }
                Button(t("Look there", "Dort suchen")) { Task { await load() } }.themedButton().disabled(busy)
            }
        }
        .font(theme.font(11)).foregroundColor(theme.text)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(16)
    }

    private var shown: [AmigaPackage] {
        let all = list?.packages ?? []
        return filter.isEmpty ? all : all.filter { $0.id.localizedCaseInsensitiveContains(filter) }
    }

    private func row(_ p: AmigaPackage) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Button { toggle(p) } label: {
                HStack(spacing: 6) {
                    Image(systemName: open.contains(p.id) ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).frame(width: 14)
                        .accessibilityLabel(open.contains(p.id) ? t("Expanded", "Aufgeklappt") : t("Collapsed", "Zugeklappt"))
                    Text(p.id).font(theme.font(11)).lineLimit(1)
                    Spacer(minLength: 4)
                    if let new = updates?[p.id] {
                        Text(t("update: \(new)", "Update: \(new)")).font(theme.font(9)).foregroundColor(theme.accentText)
                            .padding(.horizontal, 4).overlay(Rectangle().stroke(theme.accent, lineWidth: 0.5))
                    }
                    Text(p.version.isEmpty ? t("unknown", "unbekannt") : p.version).font(theme.mono(11)).foregroundColor(theme.secondaryText)
                }
                .foregroundColor(theme.text).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open.contains(p.id) {
                VStack(alignment: .leading, spacing: 1) {
                    if let f = files[p.id] {
                        if f.isEmpty { Text(t("No files recorded.", "Keine Dateien verzeichnet.")) }
                        ForEach(f.indices, id: \.self) { i in Text(f[i]).textSelection(.enabled) }
                    } else { Text("…") }
                }
                .font(theme.mono(10)).foregroundColor(theme.secondaryText).padding(.leading, 20).padding(.bottom, 4)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
    }

    private func toggle(_ p: AmigaPackage) {
        guard open.remove(p.id) == nil, let list else { return }
        open.insert(p.id)
        guard files[p.id] == nil else { return }
        Task {
            do { files[p.id] = try await machine.client.files(of: p, in: list) }
            catch { open.remove(p.id); say(error) }
        }
    }

    private func load() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        note = t("Reading the package list…", "Lese die Paketliste…"); failed = false
        do {
            list = try await machine.client.packages(drawer: drawer)
            loaded = true; failed = false; note = ""; updates = nil; files = [:]; open = []
            if list != nil { Self.remember(drawer, machine.id) }
        } catch { say(error) }
    }

    private func check() async {
        guard !busy, let list else { return }
        busy = true; defer { busy = false }
        note = t("amipkg is comparing versions, this can take a while…", "amipkg vergleicht die Versionen, das kann etwas dauern…"); failed = false
        do {
            let found = try await machine.client.packageUpdates(in: list)
            updates = found
            note = (found.isEmpty ? t("No updates found.", "Keine Updates gefunden.") : t("Updates: \(found.count).", "Updates: \(found.count)."))
                + t(" As of the last “amipkg update” on the Amiga.", " Stand des letzten „amipkg update“ auf dem Amiga.")
        } catch { say(error) }
    }

    private func say(_ error: Error) { note = error.localizedDescription; failed = true }
}
