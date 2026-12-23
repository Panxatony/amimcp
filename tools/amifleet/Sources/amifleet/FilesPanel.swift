// FilesPanel.swift — the Amiga's files, in a window of their own and beside the
// VNC screen, where they are the Amiga → Mac half of the file transfer.
// Browse the Amiga's drives (LIST), then drag a file straight to the Finder or
// hit Save — the bytes come down over the agent's GET on demand. Text files
// open in the editor.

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

    let client: AmigaClient

    init(client: AmigaClient, start: String = "SYS:") {
        self.client = client
        self.path = start
    }

    func load() {
        let path = self.path
        let shown = path.isEmpty ? Language.t("volumes", "Laufwerke") : path
        loading = true; status = Language.t("reading \(shown)…", "lese \(shown)…")
        Task {
            do {
                let list = path.isEmpty ? try await client.volumes() : try await client.listDir(path)
                guard path == self.path else { return }         // moved on meanwhile
                entries = list
                status = Language.t("\(list.count) items", "\(list.count) Objekte")
            } catch {
                guard path == self.path else { return }
                entries = []
                status = Language.t("can’t read \(shown): \(error.localizedDescription)",
                                    "\(shown) nicht lesbar: \(error.localizedDescription)")
            }
            loading = false
        }
    }

    func open(_ e: AmigaDirEntry) {
        guard e.isDir else { return }
        path = path.isEmpty ? e.name + ":" : Self.join(path, e.name); load()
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
        let full = Self.join(path, e.name)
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
        let full = Self.join(path, e.name)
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

/// The files window: the browser, and the two scripts everyone edits.
struct FilesView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @Environment(\.openWindow) private var openWindow
    let machine: Machine

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(t("Edit:", "Bearbeiten:")).font(theme.font(12)).bold().titleText()
                ForEach(["Startup-Sequence", "User-Startup"], id: \.self) { name in
                    Button(name) { openWindow(id: "edit", value: EditTarget(machine: machine.id, path: "S:" + name)) }
                        .themedButton()
                }
                Spacer()
            }
            .padding(8)
            .titleBar()
            FilesPanel(machine: machine, width: nil)
        }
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
                Button("↑") { model.up() }.disabled(model.path.isEmpty).themedButton()
                Button("⟳") { model.load() }.themedButton()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(model.entries) { e in
                        FileRow(entry: e,
                                volume: model.path.isEmpty,
                                onOpen: { model.open(e) },
                                provider: { model.itemProvider(for: e) },
                                onSave: { model.save(e) },
                                onEdit: {
                                    openWindow(id: "edit", value: EditTarget(
                                        machine: machine.id, path: FilesModel.join(model.path, e.name)))
                                },
                                onFollow: { follow(FilesModel.join(model.path, e.name)) })
                    }
                }
            }
            .background(theme.section)

            Text(model.status).font(theme.font(9)).foregroundColor(theme.sidebarText.opacity(0.7)).lineLimit(1)
        }
        .padding(8)
        .frame(width: width)
        .background(theme.sidebar)
        .onChange(of: model.path) { pathField = $0 }
        .onAppear { model.load() }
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
    /// Apply a modifier only for file rows (dirs aren't draggable).
    @ViewBuilder func ifFile(_ cond: Bool, _ transform: (Self) -> some View) -> some View {
        if cond { transform(self) } else { self }
    }
}
