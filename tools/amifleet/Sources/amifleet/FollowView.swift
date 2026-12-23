// FollowView.swift — read along in a text file on the Amiga as it grows.

import SwiftUI
import AppKit
import AmigaKit

/// Logs worth coming back to, per machine.
@MainActor
final class LogBookmarks: ObservableObject {
    static let shared = LogBookmarks()
    static let defaultsKey = "amifleet.logs"
    @Published private var paths: [String: [String]]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        paths = defaults.dictionary(forKey: Self.defaultsKey) as? [String: [String]] ?? [:]
    }
    func of(_ machine: UUID) -> [String] { paths[machine.uuidString] ?? [] }
    func contains(_ path: String, _ machine: UUID) -> Bool { of(machine).contains { Self.same($0, path) } }
    func toggle(_ path: String, _ machine: UUID) {
        var list = of(machine)
        if contains(path, machine) { list.removeAll { Self.same($0, path) } } else { list.append(path) }
        paths[machine.uuidString] = list.isEmpty ? nil : list.sorted()
        defaults.set(paths, forKey: Self.defaultsKey)
    }
    func forget(_ machine: UUID) {
        guard paths.removeValue(forKey: machine.uuidString) != nil else { return }
        defaults.set(paths, forKey: Self.defaultsKey)
    }
    private static func same(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }
}

struct FollowView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject private var fleet: Fleet
    @ObservedObject private var bookmarks = LogBookmarks.shared
    let machine: Machine
    let path: String
    @State private var tail: FileTail
    @State private var text = ""
    @State private var note = ""
    @State private var failed = false
    @State private var paused = false

    init(machine: Machine, path: String) {
        self.machine = machine
        self.path = path
        _tail = State(initialValue: FileTail(client: machine.client, path: path))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(path).font(theme.font(12)).bold().titleText().lineLimit(1).truncationMode(.head)
                Spacer()
                Button(marked ? "★" : "☆") { bookmarks.toggle(path, machine.id) }.themedButton()
                    .help(marked ? t("Remove from the Logs menu", "Aus dem Menü „Logs“ entfernen")
                                 : t("Keep in the Logs menu of the files window", "Im Menü „Logs“ des Dateien-Fensters merken"))
                Button(t("Clear", "Leeren")) { text = ""; Task { await tail.clear() } }.themedButton()
                    .help(t("Empties this window, not the file", "Leert nur dieses Fenster, nicht die Datei"))
                Button(paused ? t("Continue", "Weiter") : t("Pause", "Anhalten")) { paused.toggle() }.themedButton()
            }
            .padding(8)
            .titleBar()

            LogTextView(text: text, theme: theme).bevel(sunken: true).padding(8)

            Text(line).font(theme.font(10)).foregroundColor(failed && !paused ? theme.error : theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(minWidth: 400, minHeight: 240)
        .background(theme.background)
        .navigationTitle("\(path) — \(machine.name)")
        .task(id: paused) { if !paused { await follow() } }
    }

    private var marked: Bool { bookmarks.contains(path, machine.id) }
    private var line: String { paused ? t("Paused", "Angehalten") : note.isEmpty ? t("reading…", "lese…") : note }

    private func follow() async {
        while !Task.isCancelled {
            if let s = fleet.status[machine.id], s.online, !s.supports(.ranges) {
                note = t("Reading along needs amiagent 0.14 or later.", "Mitlesen braucht amiagent 0.14 oder neuer."); failed = true
            } else {
                do {
                    let new = try await tail.poll()
                    if Task.isCancelled { return }
                    if let new {
                        text = new
                        let time = Date().formatted(date: .omitted, time: .standard)
                        note = t("Last change \(time). The end of the file, up to 256 KB.", "Letzte Änderung \(time). Gezeigt wird das Dateiende, höchstens 256 KB.")
                    } else if failed { note = t("Readable again, nothing new.", "Wieder lesbar, nichts Neues.") }
                    failed = false
                } catch {
                    if Task.isCancelled { return }
                    note = explain(error); failed = true
                }
            }
            // The agent serves one client at a time, so leave it room.
            try? await Task.sleep(nanoseconds: failed ? 5_000_000_000 : 2_000_000_000)
        }
    }

    private func explain(_ error: Error) -> String {
        let msg = error.localizedDescription
        if msg.contains("DOS error 202") {
            return t("A program is writing this file and lets nobody read it. It appears here once the program closes it.",
                     "Ein Programm schreibt gerade in diese Datei und lässt niemanden mitlesen. Sie erscheint hier, sobald das Programm sie schließt.")
        }
        if msg.contains("DOS error 205") {
            return t("There is no such file (any more). It appears here once it is created.",
                     "Diese Datei gibt es nicht (mehr). Sie erscheint hier, sobald sie angelegt wird.")
        }
        return TextEditorModel.explain(error)
    }
}

/// Read-only text that stays at the end, unless the reader has scrolled up.
struct LogTextView: NSViewRepresentable {
    let text: String
    let theme: Theme

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.isRichText = false
        view.usesFindBar = true
        view.textContainerInset = NSSize(width: 4, height: 6)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! NSTextView
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: theme == .macOS ? .regular : .medium),
            .foregroundColor: NSColor(theme.text)]
        view.drawsBackground = false
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(theme.inset(0.7))
        view.font = attributes[.font] as? NSFont
        view.textColor = attributes[.foregroundColor] as? NSColor

        let old = view.string
        guard old != text, let storage = view.textStorage else { return }
        let atEnd = scroll.contentView.bounds.maxY >= view.frame.maxY - 30
        if !old.isEmpty, text.hasPrefix(old) {                  // keeps the selection
            storage.append(NSAttributedString(string: String(text.dropFirst(old.count)), attributes: attributes))
        } else {
            storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        }
        if atEnd { DispatchQueue.main.async { view.scrollToEndOfDocument(nil) } }
    }
}
