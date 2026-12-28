// InspectorView.swift — the "amiinspect" panel: the frontmost screen's window/
// gadget tree beside the live view. Click a gadget row to drive the Amiga by
// object (uiClick), fill in a text field, or pick from the active window's menus.
// The analog of AmiPilot's inspector, on the Mac side.

import SwiftUI
import AmigaKit

struct InspectorPanel: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let client: AmigaClient
    /// Called after an action so the live screen pulls a fresh frame.
    var onAction: () -> Void = {}

    @State private var tree = FleetUITree(screen: "", windows: [])
    @State private var status = Language.t("Loading object tree…", "Objektbaum wird geladen…")
    @State private var busy = false
    @State private var menus = AmigaMenus()
    @State private var showMenus = false
    @State private var note = ""                  // about the last action

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(t("Inspector", "Inspektor")).font(theme.font(12)).bold().titleText()
                if !tree.screen.isEmpty {
                    Text(tree.screen).font(theme.font(9)).titleText(secondary: true)
                        .lineLimit(1)
                }
                Spacer()
                Button(busy ? "…" : t("Refresh", "Aktualisieren")) { load() }
                    .themedButton().disabled(busy)
            }
            .padding(6)
            .titleBar()

            Picker("", selection: $showMenus) {
                Text(t("Objects", "Objekte")).tag(false)
                Text(t("Menus", "Menüs")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().padding(6)
            .onChange(of: showMenus) { _ in note = ""; load() }

            if showMenus {
                MenuList(menus: menus) { pick($0) }
            } else if tree.windows.isEmpty {
                Text(status).font(theme.font(11)).foregroundColor(theme.secondaryText)
                    .multilineTextAlignment(.center).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(tree.windows) { win in
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    if win.active {
                                        Circle().fill(.green).frame(width: 7, height: 7)
                                    }
                                    Text(win.displayTitle).font(theme.font(11)).bold()
                                        .foregroundColor(theme.text).lineLimit(1)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(theme.section)

                                ForEach(win.gadgets) { g in
                                    GadgetRow(gadget: g, action: { act(g) }, setText: { fill(g, $0) })
                                }
                            }
                            .bevel()
                        }
                    }
                    .padding(8)
                }
            }
            if !note.isEmpty {
                Text(note).font(theme.font(10)).foregroundColor(theme.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6).background(theme.section)
            }
        }
        .frame(width: theme.wide(300))
        .background(theme.background)
        .onAppear { load() }
    }

    private func load() {
        busy = true
        Task {
            defer { busy = false }
            await reload()
        }
    }

    private func reload() async {
        do {
            if showMenus {
                menus = AmigaMenus.parse(try await client.menus())
                return
            }
            tree = FleetUITree.parse(try await client.uiTree())
            if tree.windows.isEmpty { status = t("No standard-GUI windows on the frontmost screen.", "Keine Standard-Fenster auf dem vordersten Bildschirm.") }
        } catch {
            if showMenus { menus = AmigaMenus(); note = error.localizedDescription }
            else { tree = FleetUITree(screen: "", windows: []); status = error.localizedDescription }
        }
    }

    /// Do something on the Amiga, then show what became of it.
    private func perform(_ action: @escaping () async throws -> Void, after: (() -> Void)? = nil) {
        guard !busy else { return }
        busy = true; note = ""
        Task {
            defer { busy = false }
            do { try await action() } catch { note = error.localizedDescription }
            onAction()
            try? await Task.sleep(nanoseconds: 400_000_000)
            await reload()
            if note.isEmpty { after?() }
        }
    }

    private func act(_ g: FleetUIGadget) {
        let address = tree.address(of: g)
        perform {
            if let (window, gadget) = address { try await client.uiClick(gadget: gadget, window: window) }
            else { try await client.click(x: g.x + g.w / 2, y: g.y + g.h / 2) }
        }
    }

    private func fill(_ g: FleetUIGadget, _ text: String) {
        guard let (window, gadget) = tree.address(of: g) else {
            note = t("The agent can't tell this field from another one. Click it and type instead.",
                     "Der Agent kann dieses Feld nicht von einem anderen unterscheiden. Klicke es an und tippe den Text.")
            return
        }
        perform({ try await client.uiSetText(gadget: gadget, window: window, text) }) {
            // The tree shows 47 characters, with anything but ASCII blanked.
            let shown = text.unicodeScalars.map { (32...126).contains($0.value) && $0 != "\"" ? Character($0) : " " }
            let now = tree.windows.flatMap(\.gadgets).first { $0.isText && $0.gadgetID == g.gadgetID && ($0.x, $0.y) == (g.x, g.y) }
            if let now, now.value != String(shown.prefix(47)) {
                note = t("The field now shows “\(now.value)”.", "Im Feld steht jetzt „\(now.value)“.")
            }
        }
    }

    /// The shortcut goes to whichever window is active, so make sure that is
    /// still the one listed: Right-Amiga-Q in the wrong program quits it.
    private func pick(_ item: AmigaMenus.Item) {
        guard let key = item.key else { return }
        let listed = menus
        perform {
            guard AmigaMenus.parse(try await client.menus()) == listed else {
                throw AmigaWireError.refused(t("The menus have changed meanwhile, nothing was picked. Please choose again.",
                                               "Die Menüs haben sich inzwischen geändert, es wurde nichts ausgewählt. Bitte wähle erneut."))
            }
            try await client.menuShortcut(key)
        }
    }
}

/// The active window's menus. Only items with a shortcut can be picked here.
private struct MenuList: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let menus: AmigaMenus
    let pick: (AmigaMenus.Item) -> Void

    var body: some View {
        if menus.menus.isEmpty {
            Text(t("The active window has no menus.", "Das aktive Fenster hat keine Menüs."))
                .font(theme.font(11)).foregroundColor(theme.secondaryText)
                .multilineTextAlignment(.center).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(menus.window).font(theme.font(11)).bold().foregroundColor(theme.text).lineLimit(1)
                    ForEach(menus.menus) { menu in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(menu.name).font(theme.font(11)).bold().foregroundColor(theme.text)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(theme.section)
                            ForEach(menu.items) { item in
                                if item.text.isEmpty { Divider().padding(.vertical, 2) }
                                else { row(item, in: menu) }
                            }
                        }
                        .bevel()
                    }
                    Text(t("Grey items are disabled or have no shortcut. To pick one without: on the screen, hold the right mouse button, "
                           + "move to the item and let go.",
                           "Graue Einträge sind gesperrt oder haben kein Tastenkürzel. Ohne Kürzel wählst du sie auf dem "
                           + "Bildschirm: rechte Maustaste gedrückt halten, zum Eintrag ziehen und loslassen."))
                        .font(theme.font(10)).foregroundColor(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
            }
        }
    }

    private func row(_ item: AmigaMenus.Item, in menu: AmigaMenus.Menu) -> some View {
        let usable = item.key != nil && item.enabled && menu.enabled && !item.isSubmenu
        return Button { pick(item) } label: {
            HStack(spacing: 6) {
                Text(item.checked ? "✓" : "").frame(width: 10)
                Text(item.text + (item.isSubmenu ? " »" : "")).lineLimit(1)
                Spacer(minLength: 4)
                if let key = item.key { Text("A-\(String(key))").foregroundColor(theme.secondaryText) }
            }
            .font(theme.font(11))
            .foregroundColor(usable || item.isSubmenu ? theme.text : theme.disabled)
            .padding(.leading, item.isSub ? 20 : 6).padding(.trailing, 6).padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!usable)
    }
}

/// One clickable gadget row: role tag, label/value, and a hint of its bounds.
struct GadgetRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let gadget: FleetUIGadget
    let action: () -> Void
    let setText: (String) -> Void
    @State private var editing = false
    @State private var text = ""

    var body: some View {
        HStack(spacing: 0) {
            clickable
            if gadget.isText {
                Button("✎") { text = ""; editing = true }
                    .buttonStyle(.plain).foregroundColor(theme.accentText).padding(.horizontal, 6)
                    .help(t("Fill in this field", "Dieses Feld ausfüllen"))
                    .accessibilityLabel(t("Fill in this field", "Dieses Feld ausfüllen"))
                    .popover(isPresented: $editing) { editor }
            }
        }
    }

    private var editor: some View {
        HStack(spacing: 6) {
            // Not prefilled: the value arrives cut short and without umlauts.
            TextField(t("New text", "Neuer Text"), text: $text).themedField().frame(width: 240).onSubmit { apply() }
            Button(t("Replace", "Ersetzen")) { apply() }.themedButton()
        }
        .padding(10).background(theme.background)
    }

    private func apply() { editing = false; setText(text) }

    private var clickable: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(gadget.kind).font(theme.font(9))
                    .foregroundColor(theme.accentText).frame(width: theme.wide(62), alignment: .leading)
                Text(gadget.display).font(theme.font(11)).foregroundColor(theme.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if gadget.state != "-" {
                    Text(gadget.state).font(theme.font(9)).foregroundColor(theme.secondaryText)
                }
            }
            .padding(.horizontal, 6).padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(t("Click \(gadget.display) on the Amiga (\(gadget.x),\(gadget.y) \(gadget.w)×\(gadget.h))", "\(gadget.display) auf dem Amiga anklicken (\(gadget.x),\(gadget.y) \(gadget.w)×\(gadget.h))"))
    }
}
