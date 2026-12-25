// TasksView.swift — what runs on the Amiga, and at which priority.

import SwiftUI
import AmigaKit

struct TasksView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let machine: Machine

    @State private var list = AmigaTaskList()
    @State private var filter = ""
    @FocusState private var filtering: Bool
    @State private var note = ""
    @State private var failed = false
    @State private var busy = false
    @State private var confirming: (task: AmigaTask, priority: Int)?

    static let choices = [10, 5, 2, 1, 0, -1, -2, -5, -10, -20]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(t("\(list.tasks.count) tasks", "\(list.tasks.count) Tasks")).font(theme.font(12)).bold().titleText()
                Spacer()
                TextField(t("Filter", "Filtern"), text: $filter).themedField().frame(width: 150)
                    .focused($filtering)
                    .background(Button("") { filtering = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true))
                Button(busy ? "…" : t("Refresh", "Aktualisieren")) { Task { await load() } }.themedButton().disabled(busy).keyboardShortcut("r")
            }
            .padding(8)
            .titleBar()

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(shown) { task in row(task) }
                }
                .padding(4)
            }
            .background(theme.inset(0.4)).bevel(sunken: true).padding(8)

            VStack(alignment: .leading, spacing: 3) {
                if !note.isEmpty { Text(note).foregroundColor(failed ? theme.error : theme.text) }
                if !list.complete {
                    Text(t("Some tasks may be missing: the agent can only send short lists.",
                           "Womöglich fehlen einige Tasks, der Agent kann nur kurze Listen senden."))
                }
                Text(t("The task with the highest priority runs first. Programs normally have 0; changes last until the program ends.",
                       "Der Task mit der höchsten Priorität läuft zuerst. Programme haben normalerweise 0. Änderungen gelten, bis das Programm endet."))
            }
            .font(theme.font(10)).foregroundColor(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(minWidth: 400, minHeight: 300)
        .background(theme.background)
        .navigationTitle("\(machine.name) — Tasks")
        .task { await load() }
        .alert(t("Set “\(confirming?.task.name ?? "")” to \(confirming?.priority ?? 0)?",
                 "„\(confirming?.task.name ?? "")“ auf \(confirming?.priority ?? 0) setzen?"),
               isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })) {
            Button(t("Set", "Setzen"), role: .destructive) { if let c = confirming { set(c.task, c.priority) } }
            Button(t("Cancel", "Abbrechen"), role: .cancel) {}
        } message: {
            Text(t("Above 0 a busy program can lock up the Amiga, and a system task set lower can stop mouse, disks or network. Only a reset may help then.",
                   "Über 0 kann ein rechnendes Programm den Amiga blockieren. Ein herabgesetzter System-Task kann Maus, Laufwerke oder Netzwerk lahmlegen. Dann hilft womöglich nur ein Reset."))
        }
    }

    private var shown: [AmigaTask] {
        filter.isEmpty ? list.tasks : list.tasks.filter { $0.name.localizedCaseInsensitiveContains(filter) }
    }

    private func row(_ task: AmigaTask) -> some View {
        HStack(spacing: 8) {
            Text("\(task.priority)").font(theme.mono(11)).foregroundColor(theme.accent).frame(width: 36, alignment: .trailing)
            Text(task.name).font(theme.font(11)).foregroundColor(theme.text).lineLimit(1).textSelection(.enabled)
            Spacer(minLength: 4)
            if task.name != "(unnamed)" {
                Menu(t("Priority", "Priorität")) {
                    ForEach(Self.choices, id: \.self) { p in
                        Button("\(p)") {
                            if Self.isRisky(task, p) { confirming = (task, p) } else { set(task, p) }
                        }
                        .disabled(p == task.priority)
                    }
                }
                .font(theme.font(10)).fixedSize().disabled(busy)
            }
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
    }

    /// Ordinary programs run at 0 or a little around it; anything well above
    /// is the system's: input.device, file systems, the network.
    static func isRisky(_ task: AmigaTask, _ priority: Int) -> Bool { priority > 0 || task.priority > 0 }

    private func load() async {
        busy = true; defer { busy = false }
        do { list = try await machine.client.tasks(); if failed { note = ""; failed = false } }
        catch { note = error.localizedDescription; failed = true }
    }

    private func set(_ task: AmigaTask, _ priority: Int) {
        Task {
            busy = true
            do {
                note = try await machine.client.setPriority(of: task.name, to: priority); failed = false
                if list.tasks.filter({ $0.name == task.name }).count > 1 {
                    note += t(" (several tasks have this name; the agent took the first)", " (mehrere Tasks heißen so, der Agent nahm den ersten)")
                }
            } catch { note = error.localizedDescription; failed = true }
            let said = (note, failed)
            await load()
            if !failed || said.1 { (note, failed) = said }
        }
    }
}
