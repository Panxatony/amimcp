// App.swift — amifleet entry point. Window kinds: the fleet board and,
// per machine, report, shell, live screen, VNC, files, ARexx, tasks, boot
// sequence and packages; per file, an editor and a view that
// follows it.

import SwiftUI
import AmigaKit

@main
struct AmifleetApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var fleet = Fleet()

    var body: some Scene {
        Window("amifleet — Amiga fleet", id: "fleet") {
            FleetView()
                .environmentObject(fleet)
                // Wide enough for the name, the count and the three buttons in
                // a Workbench title bar, in German too.
                .frame(minWidth: 640, minHeight: 300)
                .themedWindow()
        }
        .defaultSize(width: 720, height: 420)
        .commands { ThemeCommands(); TextEditingCommands(); FleetCommands(fleet: fleet) }

        Settings { SettingsView().themedWindow() }

        WindowGroup("Machine", id: "detail", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                DetailView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 420, height: 560)

        WindowGroup("Shell", id: "shell", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                ShellView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 640, height: 480)

        WindowGroup("Screen", id: "screen", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                ScreenView(machine: m)
                    .environmentObject(fleet)
                    // The Workbench title bar holds two menus, a button and
                    // three switches: narrower, their labels break or are cut.
                    .frame(minWidth: 880, minHeight: 340)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 980, height: 620)

        WindowGroup("VNC", id: "vnc", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                RFBView(machine: m)
                    .environmentObject(fleet)
                    .frame(minWidth: 640, minHeight: 340)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 1000, height: 640)

        WindowGroup("Files", id: "files", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                FilesView(machine: m).themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 460, height: 520)

        WindowGroup("ARexx", id: "arexx", for: UUID.self) { $id in
            if let m = fleet.machine(id) { ArexxView(machine: m).themedWindow() } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 760, height: 540)

        WindowGroup("Tasks", id: "tasks", for: UUID.self) { $id in
            if let m = fleet.machine(id) { TasksView(machine: m).themedWindow() } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 460, height: 560)

        WindowGroup("Packages", id: "packages", for: UUID.self) { $id in
            if let m = fleet.machine(id) { PackagesView(machine: m).themedWindow() } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 600, height: 480)

        WindowGroup("Backup", id: "backup", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                BackupView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 760, height: 520)

        WindowGroup("Crash", id: "crash", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                CrashView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 620, height: 420)

        WindowGroup("Boot", id: "boot", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                BootView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 720, height: 600)

        WindowGroup("Log", id: "follow", for: EditTarget.self) { $target in
            if let target, let m = fleet.machine(target.machine) {
                FollowView(machine: m, path: target.path)
                    .environmentObject(fleet)
                    .themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 680, height: 460)

        WindowGroup("Editor", id: "edit", for: EditTarget.self) { $target in
            if let target, let m = fleet.machine(target.machine) {
                TextEditorView(machine: m, path: target.path).themedWindow()
            } else { GoneNote().themedWindow() }
        }
        .defaultSize(width: 680, height: 560)
    }
}

/// In a window whose machine is no longer on the board: removed while the
/// window was open, or a window macOS brought back after the machine was gone.
struct GoneNote: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            Text(t("This Amiga is no longer on the board", "Dieser Amiga ist nicht mehr eingetragen"))
                .font(theme.font(13)).bold().foregroundColor(theme.text)
            Text(t("The window belonged to a machine that was removed. Add it again in the main window to use it.",
                   "Das Fenster gehörte zu einem Rechner, der entfernt wurde. Trage ihn im Hauptfenster wieder ein, um ihn zu nutzen."))
                .font(theme.font(11)).foregroundColor(theme.secondaryText)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button(t("Close Window", "Fenster schließen")) { dismiss() }.themedButton().keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .frame(minWidth: 340, maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
        .background(theme.background)
        .navigationTitle(t("Machine removed", "Rechner entfernt"))
    }
}

/// What the menu bar offers besides the windows' own buttons.
struct FleetCommands: Commands {
    @Environment(\.language) private var t
    @ObservedObject var fleet: Fleet
    @Environment(\.openWindow) private var openWindow
    static let guide = URL(string: "https://github.com/Panxatony/amimcp/blob/master/tools/amifleet/docs/GUIDE.md")!

    var body: some Commands {
        // Instead of "New Window": the windows here belong to a machine.
        CommandGroup(replacing: .newItem) {
            Button(Language.t("Add Machine…", "Rechner hinzufügen…")) {
                openWindow(id: "fleet")
                // A board that was closed has to appear before it can listen.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    NotificationCenter.default.post(name: .addMachine, object: nil)
                }
            }
            .keyboardShortcut("n")
        }
        // Everything the tile's context menu has, for the selected machine: a
        // context menu must not be the only way to a function.
        CommandMenu("Amiga") {
            let m = fleet.chosen
            let st = m.flatMap { fleet.status[$0.id] }
            let online = st?.online == true
            Text(m?.name ?? Language.t("No machine selected", "Kein Rechner ausgewählt"))
            Divider()
            Group {
                Button(Language.t("Open Screen", "Bildschirm öffnen")) { open("screen", m) }.keyboardShortcut("1").disabled(!online)
                Button(Language.t("Files", "Dateien")) { open("files", m) }.keyboardShortcut("2").disabled(!online)
                Button("Shell") { open("shell", m) }.keyboardShortcut("3").disabled(!online)
                Button("Tasks") { open("tasks", m) }.keyboardShortcut("4").disabled(!online)
            }
            Divider()
            Group {
                Button(Language.t("Report", "Bericht")) { open("detail", m) }.keyboardShortcut("i")
                Button(Language.t("Boot sequence", "Boot-Ablauf")) { open("boot", m) }
                Button(Language.t("Last crash", "Letzter Absturz")) { open("crash", m) }
                Button(Language.t("Backup", "Sicherung")) { open("backup", m) }.keyboardShortcut("b")
                Button(Language.t("Packages", "Pakete")) { open("packages", m) }
                Button("VNC") { open("vnc", m) }
                Button("ARexx") { open("arexx", m) }
            }
            .disabled(m == nil)
            Divider()
            Group {
                Button(Language.t("Edit…", "Bearbeiten…")) { ask(.edit, m) }.keyboardShortcut("e")
                Button(Language.t("Restart Amiga…", "Amiga neu starten…")) { ask(.restart, m) }
                    .disabled(!(online && st?.supports(.reboot) == true))
                Button(Language.t("Forget certificate…", "Zertifikat vergessen…")) { ask(.forget, m) }
                    .disabled(m?.client.hasPinnedCertificate != true)
                if let m, fleet.reserving.contains(m.id) {
                    Button(Language.t("Give Up the Reservation", "Reservierung freigeben")) { fleet.unreserve(m) }
                } else {
                    Button(Language.t("Reserve Amiga", "Amiga reservieren")) { if let m { fleet.reserve(m) } }
                        .disabled(!(online && st?.supports(.leases) == true))
                }
                Divider()
                Button(Language.t("Remove…", "Entfernen…")) { ask(.remove, m) }
            }
            .disabled(m == nil)
        }
        CommandGroup(replacing: .help) {
            Button(Language.t("amifleet Guide", "Anleitung zu amifleet")) { NSWorkspace.shared.open(Self.guide) }
        }
    }
}

extension FleetCommands {
    private func open(_ id: String, _ machine: Machine?) {
        if let machine { openWindow(id: id, value: machine.id) }
    }

    /// The board asks, so it has to be there first.
    private func ask(_ kind: MachineAsk.Kind, _ machine: Machine?) {
        guard let machine else { return }
        openWindow(id: "fleet")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            fleet.asked = MachineAsk(kind: kind, machine: machine.id)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard sender.windows.contains(where: { $0.isVisible && $0.isDocumentEdited }) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = Language.t("Quit without saving your changes?", "Beenden, ohne die Änderungen zu sichern?")
        let open = sender.windows.filter { $0.isVisible && $0.isDocumentEdited }.map(\.title)
        alert.informativeText = Language.t(
            "What you changed in \(open.joined(separator: ", ")) has not been saved to the Amiga and will be lost.",
            "Die Änderungen in \(open.joined(separator: ", ")) sind nicht auf dem Amiga gesichert und gehen verloren.")
        alert.addButton(withTitle: Language.t("Cancel", "Abbrechen"))
        alert.addButton(withTitle: Language.t("Quit", "Beenden")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    /// What this Mac had reserved is given back, so nobody waits for an app
    /// that is gone.
    func applicationWillTerminate(_ notification: Notification) { Reserved.shared.releaseAll() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `swift run` starts us as a bare executable; claim a real UI presence.
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = Theme.saved.appearance
        NSApp.activate(ignoringOtherApps: true)
        Notifier.shared.start()
    }
}
