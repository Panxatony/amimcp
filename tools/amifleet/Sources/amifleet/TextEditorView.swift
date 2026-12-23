// TextEditorView.swift — edit a text file on the Amiga, such as S:Startup-Sequence.

import SwiftUI
import AppKit
import AmigaKit

/// What an editor window shows.
struct EditTarget: Codable, Hashable {
    let machine: UUID
    let path: String
}

@MainActor
final class TextEditorModel: ObservableObject {
    @Published var text = ""
    @Published private(set) var file: AmigaTextFile?
    @Published private(set) var status = ""
    @Published private(set) var failed = false
    @Published private(set) var busy = false
    @Published var conflict = false

    let client: AmigaClient
    let path: String
    /// The backup keeps the version from when the file was opened, so a second
    /// save doesn't replace the last good one with a broken one.
    private var backedUp = false

    init(client: AmigaClient, path: String) { self.client = client; self.path = path }

    var dirty: Bool { file.map { $0.text != text } ?? false }

    func load() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        report(Language.t("loading…", "lade…"))
        do {
            let f = try await client.loadText(path)
            file = f; text = f.text; backedUp = false
            report(f.isNew ? Language.t("New file, created when you save", "Neue Datei, wird beim Sichern angelegt") : "")
        } catch { report(Self.explain(error), failed: true) }
    }

    @discardableResult
    func save(force: Bool = false) async -> Bool {
        guard let file, !busy else { return false }
        busy = true; defer { busy = false }
        report(Language.t("saving…", "sichere…"))
        let backup = !backedUp || force
        do {
            self.file = try await client.saveText(file, text, backup: backup, force: force)
            backedUp = true
            let time = Date().formatted(date: .omitted, time: .standard)
            report(file.isNew ? Language.t("Saved \(time)", "Gesichert \(time)")
                   : Language.t("Saved \(time). Previous version: \(AmigaClient.backupPath(for: path))",
                                "Gesichert \(time). Vorherige Fassung: \(AmigaClient.backupPath(for: path))"))
            return true
        } catch AmigaTextFileError.changed {
            report(Self.explain(AmigaTextFileError.changed), failed: true)
            conflict = true
        } catch { report(Self.explain(error), failed: true) }
        return false
    }

    func discard() { text = file?.text ?? "" }

    private func report(_ s: String, failed: Bool = false) { status = s; self.failed = failed }

    /// The DOS errors a person editing scripts will meet, in words.
    static func explain(_ error: Error) -> String {
        let msg = error.localizedDescription
        let known: [(String, String)] = [
            ("202", Language.t("the file is in use on the Amiga", "die Datei ist auf dem Amiga in Benutzung")),
            ("214", Language.t("the disk is write-protected", "der Datenträger ist schreibgeschützt")),
            ("218", Language.t("the volume is not mounted", "das Volume ist nicht angemeldet")),
            ("221", Language.t("the disk is full", "der Datenträger ist voll")),
            ("222", Language.t("the file is protected from deletion", "die Datei ist gegen Löschen geschützt")),
            ("223", Language.t("the file is protected from writing", "die Datei ist gegen Schreiben geschützt")),
        ]
        for (code, words) in known where msg.contains("DOS error \(code)") { return "\(msg): \(words)" }
        return msg
    }
}

struct TextEditorView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let machine: Machine
    @StateObject private var model: TextEditorModel
    @State private var confirmReload = false

    init(machine: Machine, path: String) {
        self.machine = machine
        _model = StateObject(wrappedValue: TextEditorModel(client: machine.client, path: path))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(model.path + (model.dirty ? " •" : "")).font(theme.font(12)).bold().titleText()
                    .lineLimit(1).truncationMode(.head)
                Spacer()
                Button(t("Reload", "Neu laden")) {
                    if model.dirty { confirmReload = true } else { Task { await model.load() } }
                }
                .themedButton().disabled(model.busy)
                Button(t("Save", "Sichern")) { Task { await model.save() } }
                    .themedButton().keyboardShortcut("s")
                    .disabled(model.busy || model.file == nil || !(model.dirty || model.file?.isNew == true))
            }
            .padding(8)
            .titleBar()

            PlainTextView(text: $model.text, editable: model.file != nil, theme: theme)
                .bevel(sunken: true)
                .padding(8)

            Text(model.status.isEmpty ? " " : model.status)
                .font(theme.font(10)).foregroundColor(model.failed ? theme.error : theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(minWidth: 380, minHeight: 240)
        .background(theme.background)
        .background(CloseGuard(model: model, dirty: model.dirty))
        .navigationTitle("\(model.path) — \(machine.name)")
        .task { if model.file == nil { await model.load() } }
        .alert(t("Discard your changes?", "Änderungen verwerfen?"), isPresented: $confirmReload) {
            Button(t("Discard and reload", "Verwerfen und neu laden"), role: .destructive) { Task { await model.load() } }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        }
        .alert(t("The file has changed on the Amiga since you opened it.",
                 "Die Datei wurde auf dem Amiga geändert, seit du sie geöffnet hast."), isPresented: $model.conflict) {
            Button(t("Overwrite", "Überschreiben"), role: .destructive) { Task { await model.save(force: true) } }
            Button(t("Discard mine and reload", "Meine verwerfen und neu laden")) { Task { await model.load() } }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        } message: {
            Text(t("If you overwrite it, the version there is kept as \(AmigaClient.backupPath(for: model.path)).",
                   "Beim Überschreiben bleibt die dortige Fassung als \(AmigaClient.backupPath(for: model.path)) erhalten."))
        }
    }
}

/// An NSTextView rather than SwiftUI's TextEditor, which would turn " into
/// typographic quotes and -- into a dash: both break a script.
struct PlainTextView: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let theme: Theme

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let view = scroll.documentView as! NSTextView
        view.delegate = context.coordinator
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.textContainerInset = NSSize(width: 4, height: 6)
        // A script line is one command: scroll sideways, never wrap.
        let huge = CGFloat.greatestFiniteMagnitude
        view.isHorizontallyResizable = true
        view.maxSize = NSSize(width: huge, height: huge)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.size = NSSize(width: huge, height: huge)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! NSTextView
        context.coordinator.text = $text
        if view.string != text {
            view.string = text
            view.undoManager?.removeAllActions(withTarget: view.textStorage as Any)
        }
        view.isEditable = editable
        view.font = .monospacedSystemFont(ofSize: 12, weight: theme == .macOS ? .regular : .medium)
        view.textColor = NSColor(theme.text)
        view.insertionPointColor = NSColor(theme.text)
        let back = NSColor(theme.inset(0.7))
        view.drawsBackground = false
        scroll.drawsBackground = true
        scroll.backgroundColor = back
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ note: Notification) {
            if let view = note.object as? NSTextView { text.wrappedValue = view.string }
        }
    }
}

/// Asks before a window with unsaved changes closes. SwiftUI offers no hook for
/// that, so this sits in front of its window delegate and passes the rest on.
private struct CloseGuard: NSViewRepresentable {
    let model: TextEditorModel
    let dirty: Bool

    func makeCoordinator() -> Delegate { Delegate(model: model) }
    func makeNSView(context: Context) -> NSView { Probe(guardian: context.coordinator) }
    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.dirty = dirty
        view.window?.isDocumentEdited = dirty
    }

    final class Probe: NSView {
        let guardian: Delegate
        init(guardian: Delegate) { self.guardian = guardian; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            guard let window, window.delegate !== guardian else { return }
            guardian.next = window.delegate
            window.delegate = guardian
            window.isDocumentEdited = guardian.dirty
        }
    }

    @MainActor final class Delegate: NSObject, NSWindowDelegate {
        let model: TextEditorModel
        var dirty = false
        nonisolated(unsafe) weak var next: NSWindowDelegate?
        init(model: TextEditorModel) { self.model = model }

        func windowShouldClose(_ window: NSWindow) -> Bool {
            guard model.dirty else { return next?.windowShouldClose?(window) ?? true }
            let alert = NSAlert()
            alert.messageText = Language.t("Save the changes to \(model.path)?", "Änderungen an \(model.path) sichern?")
            alert.addButton(withTitle: Language.t("Save", "Sichern"))
            alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
            alert.addButton(withTitle: Language.t("Don’t save", "Nicht sichern"))
            alert.beginSheetModal(for: window) { answer in
                switch answer {
                case .alertFirstButtonReturn:
                    Task { if await self.model.save() { window.close() } }
                case .alertThirdButtonReturn:
                    self.model.discard()
                    window.close()
                default: break
                }
            }
            return false
        }

        nonisolated override func responds(to sel: Selector!) -> Bool {
            super.responds(to: sel) || next?.responds(to: sel) == true
        }
        nonisolated override func forwardingTarget(for sel: Selector!) -> Any? { next }
    }
}
