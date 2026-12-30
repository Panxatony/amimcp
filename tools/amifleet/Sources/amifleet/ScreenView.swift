// ScreenView.swift — the "VNC" window: a live view of the Amiga's frontmost
// screen with mouse and keyboard forwarded through CMD_INPUT. Screens further back can
// be watched, but not operated: input always goes to the front one.
//
// Refresh strategy is straight from the protocol's design notes: poll the
// cheap HASH twice a second (no pixels move), and pull pixels only when the
// checksum changes, just the changed rows where possible (see LiveScreen). A
// whole 640x256 palette screen is a ~160 KB fetch; a 1080p RTG screen is ~6 MB
// and takes seconds on a real 68060 — the header shows the fetch time so
// slowness is visible instead of mysterious.

import SwiftUI
import CoreGraphics
import AmigaKit

@MainActor
final class ScreenSession: ObservableObject {
    @Published var image: CGImage?
    @Published var screenSize = CGSize(width: 640, height: 256)
    @Published var statusLine = Language.t("connecting…", "verbinde…")
    @Published var paused = false
    /// The last key or click did not go through. It stays until one does:
    /// the line in the title bar is written over by the next picture.
    @Published private(set) var inputTrouble: InputTrouble?

    @Published private(set) var screens: [AmigaScreenInfo] = []
    /// The screen picked by the user; nil follows the frontmost.
    @Published private(set) var viewed: AmigaScreenInfo?
    /// For programs that ignore pointer warps (SDL: ScummVM and other games).
    @Published var gameMouse = false { didSet { mouse.relative = gameMouse } }

    /// Input would land on a screen that isn't the one shown.
    var viewOnly: Bool { (viewed?.index ?? 0) != 0 }

    private let client: AmigaClient
    /// Shared with uploads to the same Amiga, which let this view in between.
    let lane: Lane
    private let input: InputQueue
    private var mouse = MouseDriver()
    private var loop: Task<Void, Never>?
    private let live: LiveScreen
    /// Fetch the whole picture at the next look.
    private var fresh = false
    /// Something was just sent, so look without waiting.
    private var acted = false
    private var lastTyped = Date.distantPast
    /// How often to look for what was typed.
    private var echo = 0
    private var typing: Bool { Date().timeIntervalSince(lastTyped) < 3 }

    init(client: AmigaClient) {
        self.client = client
        lane = Lane.of(client)
        live = LiveScreen(client: client)
        input = InputQueue(client: client)
        input.onSent = { [weak self] error in
            guard let self else { return }
            self.acted = true
            if self.typing { self.echo = 2 }
            self.inputTrouble = error.map(InputTrouble.init)
        }
    }

    func start() {
        guard loop == nil else { return }
        lane.watch()
        loop = Task { [weak self] in
            await self?.run()
        }
    }

    func stop() {
        release()
        if loop != nil { lane.unwatch() }
        loop?.cancel(); loop = nil
    }

    /// Force the next heartbeat to pull a fresh frame (after an inspector action).
    func forceRefresh() { fresh = true }

    private func run() async {
        await refreshScreens()
        await look()
        var beat = 0
        while !Task.isCancelled {
            // Look more often while a menu is open or something is dragged.
            // ... or while somebody types, perhaps in a new place.
            await rest(await live.midway ? 0.01 : mouse.holding || typing ? 0.15 : await live.pause)
            guard !paused, !Task.isCancelled else { continue }
            if echo > 0, !fresh {
                echo = await glance() ? 0 : echo - 1
                if acted { continue }                       // more was typed: show that first
            }
            if await !live.midway {
                beat += 1
                if viewed != nil || beat % 5 == 0 { await refreshScreens() }
            }
            // The first piece of a change is shown at once, the rest follows.
            for _ in 0..<3 where !Task.isCancelled {
                guard await look() else { break }
            }
        }
    }

    private func rest(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !Task.isCancelled {
            if acted, !mouse.holding { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        acted = false
    }

    /// True if what was typed has shown up.
    private func glance() async -> Bool {
        let shown = viewed
        try? await Task.sleep(nanoseconds: 60_000_000)      // give the program time to draw
        guard let u = try? await live.glance(at: shown?.index ?? 0) else { return false }
        if shown == viewed { show(u) }
        return true
    }

    /// True if there is more to fetch right away.
    @discardableResult private func look() async -> Bool {
        let shown = viewed
        do {
            if fresh { fresh = false; await live.reset() }
            guard let u = try await live.look(at: shown?.index ?? 0, typing: typing) else { return false }
            guard shown == viewed else { return true }          // another one was picked meanwhile
            show(u)
            return u.more
        } catch {
            statusLine = Language.t("capture failed: \(error.localizedDescription)", "Aufnahme fehlgeschlagen: \(error.localizedDescription)")
            return false
        }
    }

    private func show(_ u: LiveScreen.Update) {
        let (w, h, ms) = (u.image.width, u.image.height, Int(u.seconds * 1000))
        screenSize = CGSize(width: w, height: h)
        image = Self.makeImage(u.image)
        statusLine = "\(w)×\(h)" + (u.rows == h
            ? Language.t(" — frame in \(ms) ms", ", Bild in \(ms) ms")
            : Language.t(" — \(u.rows) rows in \(ms) ms", ", \(u.rows) Zeilen in \(ms) ms"))
    }

    private static func makeImage(_ shot: AmigaScreenshot) -> CGImage? {
        let data = Data(shot.rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: shot.width, height: shot.height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: shot.width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    // ---- which screen ----------------------------------------------------

    /// Show one screen, or the frontmost (nil), whichever that is.
    func show(_ screen: AmigaScreenInfo?) {
        release()
        viewed = screen
        fresh = true
    }

    private func refreshScreens() async {
        let client = client
        guard let list = try? await lane.turn({ try await client.screens() }) else { return }
        // The strips of a screen don't tell that another one is taller.
        if viewed == nil, let a = screens.first, let b = list.first, (a.width, a.height) != (b.width, b.height) { fresh = true }
        if screens != list { screens = list }
        if let v = viewed {
            let now = v.find(in: list)                      // nil: it has closed
            if now != v { viewed = now; fresh = true }
        }
    }

    // ---- input forwarding ------------------------------------------------
    // Points are in *Amiga screen pixels* (the input view does the mapping).

    private func clamp(_ p: CGPoint) -> (Int, Int) {
        (max(0, min(Int(p.x), Int(screenSize.width) - 1)), max(0, min(Int(p.y), Int(screenSize.height) - 1)))
    }

    func click(at point: CGPoint, button: UInt8, count: Int) {
        guard !viewOnly else { return }
        let (x, y) = clamp(point)
        input.send(mouse.click(x, y, button: button, count: min(count, 3)))
    }

    func press(at point: CGPoint, button: UInt8) {
        guard !viewOnly else { return }
        let (x, y) = clamp(point)
        input.send(mouse.press(x, y, button: button))
    }

    func drag(to point: CGPoint) {
        let (x, y) = clamp(point)
        input.send(mouse.drag(x, y))
    }

    func release(at point: CGPoint) {
        let (x, y) = clamp(point)
        input.send(mouse.release(x, y))
    }

    /// Let go of a button still held, wherever the pointer is.
    func release() { input.send(mouse.release()) }

    func type(_ text: String) {
        guard !viewOnly else { return }
        lastTyped = Date()
        input.type(text)
    }

    // ---- clipboard: only when asked ----------------------------------------

    @Published var clipNote = ""

    private func note(_ text: String) {
        clipNote = text
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if clipNote == text { clipNote = "" }
        }
    }

    private func failed(_ title: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    /// ⌘V: the Mac's text onto the Amiga's clipboard, and pasted there.
    func paste() { toAmiga(thenPaste: true) }
    /// ⌘C: copied on the Amiga, and its text onto the Mac's clipboard.
    func copy() { fromAmiga(copyFirst: true) }

    func toAmiga(thenPaste: Bool) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            note(Language.t("No text on the Mac", "Kein Text auf dem Mac"))
            return
        }
        let client = client
        Task {
            do {
                try await client.setClipboard(text)
                if thenPaste, !viewOnly {
                    lastTyped = Date()
                    input.send(InputEvent.rightAmiga("v"))
                }
                note(Language.t("\(text.count) characters sent", "\(text.count) Zeichen gesendet"))
            } catch {
                failed(Language.t("The text did not go to the Amiga", "Der Text ging nicht zum Amiga"), error)
            }
        }
    }

    func fromAmiga(copyFirst: Bool) {
        let client = client
        Task {
            do {
                if copyFirst, !viewOnly {
                    input.send(InputEvent.rightAmiga("c"))
                    try? await Task.sleep(nanoseconds: 700_000_000)     // the program on the Amiga writes it
                }
                let text = try await client.clipboardText()
                guard !text.isEmpty else { note(Language.t("No text on the Amiga", "Kein Text auf dem Amiga")); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                note(Language.t("\(text.count) characters fetched", "\(text.count) Zeichen geholt"))
            } catch {
                failed(Language.t("The text did not come from the Amiga", "Der Text kam nicht vom Amiga"), error)
            }
        }
    }

    func pressKey(named name: String) {
        guard !viewOnly, let code = amigaRawkeys[name] else { return }
        lastTyped = Date()
        input.send([.key(code, true), .key(code, false)])
    }
}

struct ScreenView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    @Environment(\.openWindow) private var openWindow
    let machine: Machine
    @StateObject private var session: ScreenSession
    @State private var showInspector = false

    init(machine: Machine) {
        self.machine = machine
        _session = StateObject(wrappedValue: ScreenSession(client: machine.client))
    }

    var body: some View {
        VStack(spacing: 0) {
            WindowBar(subtitle: session.statusLine) {
                Text("\(machine.name) — live").font(theme.font(12)).bold().titleText().layoutPriority(1)
                Text(session.statusLine).font(theme.font(10)).titleText(secondary: true).lineLimit(1)
                    .wholeText(session.statusLine)
            } controls: {
                screenMenu
                clipMenu
                Button("VNC") { openWindow(id: "vnc", value: machine.id) }
                    .themedButton()
                    .help(t("Open the native VNC view (installs/starts AmiVNC as needed)", "Eigene VNC-Ansicht öffnen (installiert und startet AmiVNC bei Bedarf)"))
                Toggle(t("Game mouse", "Spielemaus"), isOn: $session.gameMouse)
                    .toggleStyle(.checkbox).font(theme.font(11)).titleText().padding(.leading, theme == .macOS ? 8 : 0)
                    .help(t("For ScummVM and other SDL programs that ignore clicks. A click takes about a second.",
                            "Für ScummVM und andere SDL-Programme, die auf Klicks nicht reagieren. Ein Klick dauert etwa eine Sekunde."))
                Toggle(t("Inspect", "Inspektor"), isOn: $showInspector)
                    .toggleStyle(.checkbox).font(theme.font(11)).titleText().padding(.leading, theme == .macOS ? 8 : 0)
                Toggle("Pause", isOn: $session.paused)
                    .toggleStyle(.checkbox).font(theme.font(11)).titleText().padding(.leading, theme == .macOS ? 8 : 0)
            }

            HStack(spacing: 0) {
                GeometryReader { geo in
                    let fitted = fittedRect(in: geo.size)
                    ZStack {
                        theme.backdrop
                        if let cg = session.image {
                            Image(cg, scale: 1, label: Text(t("Screen of \(machine.name), \(cg.width) by \(cg.height) pixels",
                                                              "Bildschirm von \(machine.name), \(cg.width) mal \(cg.height) Pixel")))
                                .resizable()
                                .interpolation(.none)      // chunky pixels, as nature intended
                                .frame(width: fitted.width, height: fitted.height)
                        } else {
                            Text(t("waiting for the first frame…", "warte auf das erste Bild…"))
                                .font(theme.font(12)).foregroundColor(.white)
                        }
                        RemoteInputView(session: session,
                                        displayed: fitted,
                                        screenSize: session.screenSize)
                            .frame(width: fitted.width, height: fitted.height)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .overlay(alignment: .bottom) {
                        VStack(spacing: 0) {
                            if let trouble = session.inputTrouble { inputHint(trouble) }
                            UploadHint(lane: session.lane)
                        }
                    }
                    .overlay(alignment: .top) {
                        if session.viewOnly {
                            Text(t("View only: the Amiga takes input on its front screen", "Nur Ansicht: Eingaben nimmt der Amiga nur auf dem vordersten Bildschirm an"))
                                .font(theme.font(11)).foregroundColor(.white)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(theme.toast).padding(8)
                                .allowsHitTesting(false)
                        }
                    }
                }
                if showInspector {
                    Divider()
                    InspectorPanel(client: machine.client) { session.forceRefresh() }
                }
            }
        }
        .background(theme.background)
        .navigationTitle(t("\(machine.name) — screen", "\(machine.name) — Bildschirm"))
        .onAppear { session.start() }
        .onDisappear { session.stop() }
        // Which may not come when the window closes, leaving a button held down.
        .background(WindowCloseObserver { session.stop() })
    }

    /// Text between the two clipboards, only when asked.
    private var clipMenu: some View {
        let can = fleet.status[machine.id]?.supports(.clipboard) ?? false
        return Menu {
            Button(t("Paste on the Amiga  ⌘V", "Auf dem Amiga einfügen  ⌘V")) { session.paste() }
            Button(t("Copy on the Amiga  ⌘C", "Auf dem Amiga kopieren  ⌘C")) { session.copy() }
            Divider()
            Button(t("Mac → Amiga, without pasting", "Mac → Amiga, ohne Einfügen")) { session.toAmiga(thenPaste: false) }
            Button(t("Amiga → Mac, without copying", "Amiga → Mac, ohne Kopieren")) { session.fromAmiga(copyFirst: false) }
        } label: {
            Text(session.clipNote.isEmpty ? t("Clipboard", "Zwischenablage") : session.clipNote).font(theme.font(11))
        }
        .frame(maxWidth: theme.wide(170))
        .disabled(!can)
        .help(can
              ? t("⌘V in this window puts the Mac's clipboard text on the Amiga's and pastes it there with Right Amiga-V. ⌘C copies on the Amiga with Right Amiga-C and fetches the text.",
                  "⌘V in diesem Fenster legt den Text aus der Zwischenablage des Macs in die des Amigas und fügt ihn dort mit Rechte Amiga-V ein. ⌘C kopiert auf dem Amiga mit Rechte Amiga-C und holt den Text.")
              : t("Needs amiagent 0.20 or later on the Amiga", "Braucht amiagent 0.20 oder neuer auf dem Amiga"))
    }

    private var screenMenu: some View {
        Menu {
            Button(mark(session.viewed == nil) + t("Front screen", "Vorderster Bildschirm")) { session.show(nil) }
            Divider()
            ForEach(session.screens, id: \.index) { s in
                Button(mark(session.viewed == s) + "\(name(s)), \(s.width)×\(s.height)") { session.show(s) }
            }
        } label: {
            Text(session.viewed.map(name) ?? t("Front screen", "Vorderster Bildschirm")).font(theme.font(11))
        }
        .frame(maxWidth: theme.wide(190))
        .help(t("Look at a screen behind the front one, say when a crashed program covers it",
                "Einen hinteren Bildschirm ansehen, etwa wenn ein abgestürztes Programm davor liegt"))
    }

    private func inputHint(_ trouble: InputTrouble) -> some View {
        let text: String
        switch trouble {
        case .blocked:
            text = t("The Amiga takes no input: its own input stands still. The picture goes on, keys and mouse do not arrive.",
                     "Der Amiga nimmt keine Eingaben an: seine eigene Eingabe steht. Das Bild läuft weiter, Tasten und Maus kommen nicht an.")
        case .other(let why):
            text = t("Input failed: \(why)", "Eingabe fehlgeschlagen: \(why)")
        }
        return Text(text)
            .font(theme.font(11)).foregroundColor(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(theme.toast).padding(8)
            .allowsHitTesting(false)
            .accessibilityAddTraits(.updatesFrequently)
    }

    private func mark(_ on: Bool) -> String { on ? "✓ " : "" }
    private func name(_ s: AmigaScreenInfo) -> String {
        s.title.isEmpty ? t("Untitled \(s.index + 1)", "Ohne Titel \(s.index + 1)") : s.title
    }

    private func fittedRect(in container: CGSize) -> CGSize {
        let s = session.screenSize
        guard s.width > 0, s.height > 0, container.width > 0, container.height > 0 else {
            return CGSize(width: 320, height: 200)
        }
        let scale = min(container.width / s.width, container.height / s.height)
        return CGSize(width: s.width * scale, height: s.height * scale)
    }
}

/// Says why the picture stands: an upload has the Amiga, and this view gets
/// its turn only between two pieces of it.
private struct UploadHint: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @ObservedObject var lane: Lane

    var body: some View {
        if lane.uploading {
            Text(t("Files are being transferred: picture and typing follow in steps, nothing is lost",
                   "Dateien werden übertragen: Bild und Eingaben folgen in Schüben, es geht nichts verloren"))
                .font(theme.font(11)).foregroundColor(.white)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(theme.toast).padding(8)
                .allowsHitTesting(false)
        }
    }
}

// ---- AppKit layer: raw mouse + keyboard capture --------------------------

struct RemoteInputView: NSViewRepresentable {
    let session: ScreenSession
    let displayed: CGSize
    let screenSize: CGSize

    func makeNSView(context: Context) -> InputCatcher {
        let v = InputCatcher()
        v.session = session
        return v
    }

    func updateNSView(_ v: InputCatcher, context: Context) {
        v.session = session
        v.displayed = displayed
        v.screenSize = screenSize
    }

    final class InputCatcher: NSView {
        weak var session: ScreenSession?
        var displayed: CGSize = .zero
        var screenSize: CGSize = .zero

        override var acceptsFirstResponder: Bool { true }
        override var isFlipped: Bool { true }      // top-left origin, like the Amiga

        // A plain click goes out whole, when the button comes up, so its timing
        // is the Amiga's. Moving or holding still turns it into a real hold. The
        // right button is held at once: that is what opens an Amiga menu.
        private var active: (button: UInt8, start: NSPoint, held: Bool)?
        private var holdTimer: Timer?

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            down(event, button: event.modifierFlags.contains(.control) ? 1 : 0)
        }
        override func rightMouseDown(with event: NSEvent) { down(event, button: 1) }
        override func otherMouseDown(with event: NSEvent) { down(event, button: 2) }
        override func mouseDragged(with event: NSEvent) { moved(event) }
        override func rightMouseDragged(with event: NSEvent) { moved(event) }
        override func otherMouseDragged(with event: NSEvent) { moved(event) }
        override func mouseUp(with event: NSEvent) { up(event) }
        override func rightMouseUp(with event: NSEvent) { up(event) }
        override func otherMouseUp(with event: NSEvent) { up(event) }

        private func down(_ event: NSEvent, button: UInt8) {
            guard active == nil else { return }
            active = (button, convert(event.locationInWindow, from: nil), false)
            if button == 1 { hold(); return }
            let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.hold() }
            }
            RunLoop.main.add(timer, forMode: .common)
            holdTimer = timer
        }

        private func hold() {
            holdTimer?.invalidate(); holdTimer = nil
            guard let a = active, !a.held else { return }
            active?.held = true
            session?.press(at: amiga(a.start), button: a.button)
        }

        private func moved(_ event: NSEvent) {
            guard let a = active else { return }
            let p = convert(event.locationInWindow, from: nil)
            if !a.held {
                guard hypot(p.x - a.start.x, p.y - a.start.y) > 3 else { return }
                hold()
            }
            session?.drag(to: amiga(p))
        }

        private func up(_ event: NSEvent) {
            holdTimer?.invalidate(); holdTimer = nil
            guard let a = active else { return }
            active = nil
            let p = amiga(convert(event.locationInWindow, from: nil))
            if a.held { session?.release(at: p) }
            else { session?.click(at: p, button: a.button, count: max(1, event.clickCount)) }
        }

        /// View point → Amiga screen pixels.
        private func amiga(_ p: NSPoint) -> CGPoint {
            guard displayed.width > 0, displayed.height > 0 else { return .zero }
            return CGPoint(x: p.x / displayed.width * screenSize.width,
                           y: p.y / displayed.height * screenSize.height)
        }

        override func keyDown(with event: NSEvent) {
            guard let session else { return }
            if let name = Self.specialKeys[event.keyCode] {
                session.pressKey(named: name)
                return
            }
            if event.modifierFlags.contains(.command) {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "v": session.paste()
                case "c": session.copy()
                default: break
                }
                return
            }
            if let chars = event.characters, !chars.isEmpty { session.type(chars) }
        }

        // The Edit menu's Paste and Copy, when the menu takes the key first.
        @objc func paste(_ sender: Any?) { session?.paste() }
        @objc func copy(_ sender: Any?) { session?.copy() }
        override func keyUp(with event: NSEvent) {}     // handled as press+release pairs

        /// macOS virtual keycode → Amiga rawkey name (see amigaRawkeys).
        static let specialKeys: [UInt16: String] = [
            36: "return", 48: "tab", 51: "backspace", 53: "esc",
            76: "enter", 114: "help", 117: "delete",
            123: "left", 124: "right", 125: "down", 126: "up",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5",
            97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10",
        ]
    }
}
