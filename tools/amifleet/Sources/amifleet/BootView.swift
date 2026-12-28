// BootView.swift — the startup files as a tree, in the order they run.

import SwiftUI
import AmigaKit

struct BootView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var fleet: Fleet
    let machine: Machine

    @State private var root: BootStep?
    @State private var closed: Set<UUID> = []
    @State private var busy = false
    @State private var error = ""

    private struct Row: Identifiable {
        let step: BootStep, depth: Int
        var id: UUID { step.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            WindowBar {
                Text(t("Boot sequence", "Boot-Ablauf")).font(theme.font(12)).bold().titleText()
            } controls: {
                Button(t("Expand all", "Alles aufklappen")) { closed = [] }.themedButton().disabled(closed.isEmpty)
                Button(t("Collapse all", "Alles zuklappen")) { closed = Set(parents) }.themedButton().disabled(parents.isEmpty)
                Button(t("Read again", "Neu lesen")) { Task { await load() } }.themedButton().disabled(busy).keyboardShortcut("r")
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row($0) }
                }
                .padding(6)
            }
            .background(theme.inset(0.55)).bevel(sunken: true).padding(8)

            VStack(alignment: .leading, spacing: 3) {
                if busy { Text(t("Reading the startup files…", "Lese die Startdateien…")).foregroundColor(theme.text) }
                else if !error.isEmpty { Text(error).foregroundColor(theme.errorText) }
                else if let root { Text(summary(root)).foregroundColor(theme.text) }
                Text(t("This is what the startup files say, not a record of the last boot. Which branch of an If ran is not recorded anywhere.",
                       "Das steht in den Startdateien, es ist kein Protokoll des letzten Starts. Welcher Zweig eines If lief, ist nirgends festgehalten."))
            }
            .font(theme.font(10)).foregroundColor(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(minWidth: 480, minHeight: 320)
        .background(theme.background)
        .navigationTitle("\(machine.name) — \(t("Boot sequence", "Boot-Ablauf"))")
        .task { if root == nil { await load() } }
    }

    private var parents: [UUID] { (root?.children ?? []).flatMap(\.all).filter { !$0.children.isEmpty }.map(\.id) }

    private var rows: [Row] {
        func visible(_ s: BootStep, _ depth: Int) -> [Row] {
            [Row(step: s, depth: depth)] + (closed.contains(s.id) ? [] : s.children.flatMap { visible($0, depth + 1) })
        }
        return root.map { visible($0, 0) } ?? []
    }

    private func row(_ r: Row) -> some View {
        let s = r.step
        return HStack(spacing: 6) {
            Text(s.line > 0 ? "\(s.line)" : "").font(theme.mono(9)).foregroundColor(theme.secondaryText)
                .frame(width: theme.wide(30), alignment: .trailing)
            Button { if closed.remove(s.id) == nil { closed.insert(s.id) } } label: {
                Image(systemName: closed.contains(s.id) ? "chevron.right" : "chevron.down").font(.system(size: 9, weight: .bold))
                    .frame(width: 14, height: 14).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundColor(theme.text)
            .opacity(s.children.isEmpty ? 0 : 1).disabled(s.children.isEmpty)
            .accessibilityLabel(closed.contains(s.id) ? t("Expand", "Aufklappen") : t("Collapse", "Zuklappen"))
            Image(systemName: symbol(s.kind)).font(.system(size: 10)).foregroundColor(theme.accentText).frame(width: 14)
                .accessibilityHidden(true)
            Text(s.text).font(theme.mono(11)).bold(s.kind == .script)
                .foregroundColor(s.kind == .condition || s.kind == .flow ? theme.secondaryText : theme.text)
                .lineLimit(1).truncationMode(.tail).help(s.text)
            if s.background { badge(t("background", "Hintergrund"), theme.secondaryText) }
            if s.running { badge(t("running", "läuft"), theme.accentText) }
            if let why = s.trouble { badge(explain(why), [.skipped, .empty, .iconOnly].contains(why) ? theme.secondaryText : theme.error) }
            Spacer(minLength: 0)
        }
        .padding(.leading, CGFloat(r.depth) * 16).padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if let f = editable(s).first { edit(f) } }
        .contextMenu {
            ForEach(editable(s), id: \.self) { f in Button(t("Edit \(f)", "\(f) bearbeiten")) { edit(f) } }
            Button(t("Copy Line", "Zeile kopieren")) { copyToClipboard(s.text) }
            ForEach(editable(s), id: \.self) { f in Button(t("Copy Path \(f)", "Pfad \(f) kopieren")) { copyToClipboard(f) } }
        }
    }

    private func badge(_ s: String, _ color: Color) -> some View {
        Text(s).font(theme.font(9)).foregroundColor(color).lineLimit(1).help(s)
            .padding(.horizontal, 4).overlay(Rectangle().stroke(color, lineWidth: 0.5))
    }

    private func symbol(_ k: BootStep.Kind) -> String {
        switch k {
        case .command: return "terminal"
        case .script: return "doc.text"
        case .condition: return "arrow.triangle.branch"
        case .flow: return "arrow.turn.down.right"
        case .program: return "app"
        case .drawer: return "folder"
        }
    }

    private func explain(_ why: BootStep.Trouble) -> String {
        switch why {
        case .skipped: return t("not there, skipped", "nicht vorhanden, wird übersprungen")
        case .empty: return t("empty", "leer")
        case .iconOnly: return t("icon only", "nur Icon")
        case .missing: return t("missing", "fehlt")
        case .loop: return t("calls itself", "ruft sich selbst auf")
        case .tooDeep: return t("not followed further", "nicht weiter verfolgt")
        case .unreadable(let s): return s
        }
    }

    /// The script a line calls, then the one it stands in.
    private func editable(_ s: BootStep) -> [String] {
        var out: [String] = []
        if s.kind == .script, s.trouble == nil || s.trouble == .loop, let f = s.target { out.append(f) }
        if !s.file.isEmpty, !out.contains(where: { $0.lowercased() == s.file.lowercased() }) { out.append(s.file) }
        return out
    }
    private func edit(_ path: String) { openWindow(id: "edit", value: EditTarget(machine: machine.id, path: path)) }

    private func summary(_ root: BootStep) -> String {
        let all = root.all
        let scripts = all.filter { $0.kind == .script }.count, missing = all.filter { $0.trouble == .missing }.count
        let commands = all.filter { $0.kind == .command || $0.kind == .program }.count
        return t("Scripts: \(scripts). Commands and programs: \(commands). Missing: \(missing).",
                 "Skripte: \(scripts). Befehle und Programme: \(commands). Fehlend: \(missing).")
    }

    private func load() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            let canProbe = fleet.status[machine.id]?.supports(.ranges) ?? false
            root = try await BootPlan.load(from: machine.client, canProbe: canProbe)
            closed = []; error = ""
        } catch { self.error = TextEditorModel.explain(error) }
    }
}
