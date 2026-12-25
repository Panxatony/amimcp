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
                .themedWindow()
        }
        .defaultSize(width: 720, height: 420)
        .commands { ThemeCommands(); TextEditingCommands(); FleetCommands() }

        Settings { SettingsView().themedWindow() }

        WindowGroup("Machine", id: "detail", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                DetailView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 420, height: 560)

        WindowGroup("Shell", id: "shell", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                ShellView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 640, height: 480)

        WindowGroup("Screen", id: "screen", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                ScreenView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 980, height: 620)

        WindowGroup("VNC", id: "vnc", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                RFBView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 1000, height: 640)

        WindowGroup("Files", id: "files", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                FilesView(machine: m).themedWindow()
            }
        }
        .defaultSize(width: 460, height: 520)

        WindowGroup("ARexx", id: "arexx", for: UUID.self) { $id in
            if let m = fleet.machine(id) { ArexxView(machine: m).themedWindow() }
        }
        .defaultSize(width: 760, height: 540)

        WindowGroup("Tasks", id: "tasks", for: UUID.self) { $id in
            if let m = fleet.machine(id) { TasksView(machine: m).themedWindow() }
        }
        .defaultSize(width: 460, height: 560)

        WindowGroup("Packages", id: "packages", for: UUID.self) { $id in
            if let m = fleet.machine(id) { PackagesView(machine: m).themedWindow() }
        }
        .defaultSize(width: 600, height: 480)

        WindowGroup("Backup", id: "backup", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                BackupView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 760, height: 520)

        WindowGroup("Crash", id: "crash", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                CrashView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 620, height: 420)

        WindowGroup("Boot", id: "boot", for: UUID.self) { $id in
            if let m = fleet.machine(id) {
                BootView(machine: m)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 720, height: 600)

        WindowGroup("Log", id: "follow", for: EditTarget.self) { $target in
            if let target, let m = fleet.machine(target.machine) {
                FollowView(machine: m, path: target.path)
                    .environmentObject(fleet)
                    .themedWindow()
            }
        }
        .defaultSize(width: 680, height: 460)

        WindowGroup("Editor", id: "edit", for: EditTarget.self) { $target in
            if let target, let m = fleet.machine(target.machine) {
                TextEditorView(machine: m, path: target.path).themedWindow()
            }
        }
        .defaultSize(width: 680, height: 560)
    }
}

/// What the menu bar offers besides the windows' own buttons.
struct FleetCommands: Commands {
    @Environment(\.language) private var t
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
        CommandGroup(replacing: .help) {
            Button(Language.t("amifleet Guide", "Anleitung zu amifleet")) { NSWorkspace.shared.open(Self.guide) }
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `swift run` starts us as a bare executable; claim a real UI presence.
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = Theme.saved.appearance
        NSApp.activate(ignoringOtherApps: true)
    }
}
