// ScreenView.swift — the "VNC" window: a live view of the Amiga's frontmost
// screen with mouse and keyboard forwarded through CMD_INPUT. Screens further back can
// be watched, but not operated: input always goes to the front one.
//
// Refresh strategy is straight from the protocol's design notes: poll the
// cheap HASH twice a second (no pixels move), and pull a full SHOT only when
// the checksum changes. A 640x256 palette screen is a ~160 KB fetch; a 1080p
// RTG screen is ~6 MB and takes seconds on a real 68060 — the header shows
// the fetch time so slowness is visible instead of mysterious.

import SwiftUI
import CoreGraphics
import AmigaKit

@MainActor
final class ScreenSession: ObservableObject {
    @Published var image: CGImage?
    @Published var screenSize = CGSize(width: 640, height: 256)
    @Published var statusLine = Language.t("connecting…", "verbinde…")
    @Published var paused = false

    @Published private(set) var screens: [AmigaScreenInfo] = []
    /// The screen picked by the user; nil follows the frontmost.
    @Published private(set) var viewed: AmigaScreenInfo?
    /// For programs that ignore pointer warps (SDL: ScummVM and other games).
    @Published var gameMouse = false { didSet { mouse.relative = gameMouse } }

    /// Input would land on a screen that isn't the one shown.
    var viewOnly: Bool { (viewed?.index ?? 0) != 0 }

    private let client: AmigaClient
    private let input: InputQueue
    private var mouse = MouseDriver()
    private var loop: Task<Void, Never>?
    private var lastHash: UInt32?

    init(client: AmigaClient) {
        self.client = client
        input = InputQueue(client: client)
        input.onSent = { [weak self] error in
            guard let self else { return }
            if !self.mouse.holding { self.lastHash = nil }  // look again soon
            if let error {
                self.statusLine = Language.t("input failed: \(error.localizedDescription)",
                                              "Eingabe fehlgeschlagen: \(error.localizedDescription)")
            }
        }
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            await self?.run()
        }
    }

    func stop() { release(); loop?.cancel(); loop = nil }

    /// Force the next heartbeat to pull a fresh frame (after an inspector action).
    func forceRefresh() { lastHash = nil }

    private func run() async {
        await refreshScreens()
        await fetchFrame()
        var beat = 0
        while !Task.isCancelled {
            // Look more often while a menu is open or something is dragged.
            try? await Task.sleep(nanoseconds: mouse.holding ? 150_000_000 : 500_000_000)
            guard !paused, !Task.isCancelled else { continue }
            beat += 1
            if viewed != nil || beat % 10 == 0 { await refreshScreens() }
            do {
                let h = try await client.regionHash(screen: viewed?.index ?? 0)
                if h != lastHash {
                    lastHash = h
                    await fetchFrame()
                }
            } catch {
                statusLine = "offline: \(error.localizedDescription)"
            }
        }
    }

    private func fetchFrame() async {
        do {
            let t0 = Date()
            let shot = try await client.screenshot(screen: viewed?.index ?? 0)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            screenSize = CGSize(width: shot.width, height: shot.height)
            image = Self.makeImage(shot)
            statusLine = Language.t("\(shot.width)×\(shot.height) — frame in \(ms) ms", "\(shot.width)×\(shot.height), Bild in \(ms) ms")
        } catch {
            statusLine = Language.t("capture failed: \(error.localizedDescription)", "Aufnahme fehlgeschlagen: \(error.localizedDescription)")
        }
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
        lastHash = nil
    }

    private func refreshScreens() async {
        guard let list = try? await client.screens() else { return }
        if screens != list { screens = list }
        if let v = viewed {
            let now = v.find(in: list)                      // nil: it has closed
            if now != v { viewed = now; lastHash = nil }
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
        input.type(text)
    }

    func pressKey(named name: String) {
        guard !viewOnly, let code = amigaRawkeys[name] else { return }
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
            HStack(spacing: 8) {
                Text("\(machine.name) — live").font(theme.font(12)).bold().titleText()
                Text(session.statusLine).font(theme.font(10)).titleText(secondary: true).lineLimit(1)
                Spacer()
                screenMenu
                Button("VNC") { openWindow(id: "vnc", value: machine.id) }
                    .themedButton()
                    .help(t("Open the native VNC view (installs/starts AmiVNC as needed)", "Eigene VNC-Ansicht öffnen (installiert und startet AmiVNC bei Bedarf)"))
                Toggle(t("Game mouse", "Spielemaus"), isOn: $session.gameMouse)
                    .toggleStyle(.checkbox).font(theme.font(11)).titleText()
                    .help(t("For ScummVM and other SDL programs that ignore clicks. A click takes about a second.",
                            "Für ScummVM und andere SDL-Programme, die auf Klicks nicht reagieren. Ein Klick dauert etwa eine Sekunde."))
                Toggle(t("Inspect", "Inspektor"), isOn: $showInspector)
                    .toggleStyle(.checkbox).font(theme.font(11)).titleText()
                Toggle("Pause", isOn: $session.paused)
                    .toggleStyle(.checkbox).font(theme.font(11)).titleText()
            }
            .padding(8)
            .titleBar()

            HStack(spacing: 0) {
                GeometryReader { geo in
                    let fitted = fittedRect(in: geo.size)
                    ZStack {
                        theme.backdrop
                        if let cg = session.image {
                            Image(decorative: cg, scale: 1)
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
        .frame(maxWidth: 190)
        .help(t("Look at a screen behind the front one, say when a crashed program covers it",
                "Einen hinteren Bildschirm ansehen, etwa wenn ein abgestürztes Programm davor liegt"))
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
            if let chars = event.characters, !chars.isEmpty,
               !event.modifierFlags.contains(.command) {
                session.type(chars)
            }
        }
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
