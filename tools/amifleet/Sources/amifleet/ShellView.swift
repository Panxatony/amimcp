// ShellView.swift — a shell that EXECs AmigaDOS commands on one machine and
// shows rc + captured output.

import SwiftUI
import AmigaKit

struct ShellView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    let machine: Machine

    @State private var command = ""
    @State private var transcript: [ShellEntry] = []
    @State private var running = false
    /// A command that outlived the agent's wait; it blocks the next one.
    @State private var job: RunningCommand?
    @State private var jobNote = ""

    struct ShellEntry: Identifiable {
        let id = UUID()
        let command: String
        let rc: Int32?             // nil: ended in the background, code unknown
        let output: String
    }

    var body: some View {
        shell
            .frame(minWidth: 380, minHeight: 240)
            .background(theme.background)
            .navigationTitle("\(machine.name) — Shell")
    }

    private var status: MachineStatus { fleet.status[machine.id] ?? MachineStatus() }

    private var shell: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if transcript.isEmpty {
                            Text(t("AmigaDOS shell — commands run on \(machine.name) via EXEC.", "AmigaDOS-Shell: Befehle laufen per EXEC auf \(machine.name)."))
                                .font(theme.font(11)).foregroundColor(theme.secondaryText)
                        }
                        ForEach(transcript) { e in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("> \(e.command)").font(theme.mono(11)).bold()
                                    .foregroundColor(theme.accent)
                                Text(e.output.isEmpty ? t("(no output)", "(keine Ausgabe)") : e.output)
                                    .font(theme.mono(11)).foregroundColor(theme.text)
                                    .textSelection(.enabled)
                                if let rc = e.rc, rc != 0 {
                                    Text("rc \(rc)").font(theme.font(10)).foregroundColor(theme.error)
                                }
                            }
                            .id(e.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .onChange(of: transcript.count) { _ in
                    if let last = transcript.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            .background(theme.inset(0.55))
            .bevel(sunken: true)

            if let job { jobBar(job) }

            HStack(spacing: 8) {
                Text(running ? "…" : ">").font(theme.mono(12)).bold()
                TextField(t("Dir SYS: — press Return", "Dir SYS: und Return drücken"), text: $command)
                    .textFieldStyle(.plain)
                    .font(theme.mono(12))
                    .onSubmit(run)
                    .disabled(running || job != nil)
            }
            .padding(8)
            .background(theme.inset(0.7))
            .bevel(sunken: true)
        }
        .padding(8)
        .task(id: job?.id) { if let job { await follow(job) } }
    }

    private func jobBar(_ job: RunningCommand) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                TimelineView(.periodic(from: job.started, by: 1)) { now in
                    let s = max(0, Int(now.date.timeIntervalSince(job.started)))
                    Text(t("Still running (\(s) s): \(job.command)", "Läuft noch (\(s) s): \(job.command)"))
                        .font(theme.font(11)).lineLimit(1).truncationMode(.middle)
                }
                if !jobNote.isEmpty {
                    Text(jobNote).font(theme.font(10)).foregroundColor(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Button(t("Stop", "Abbrechen")) { stop(job) }.themedButton()
                .help(t("Send Ctrl-C to the command", "Ctrl-C an den Befehl senden"))
            if status.supports(.reboot) {                       // ABANDON is as old as REBOOT
                Button(t("Let go", "Freigeben")) { letGo(job) }.themedButton()
                    .help(t("Leave the command running and free the shell. Its output is lost.",
                            "Den Befehl weiterlaufen lassen und die Shell freigeben. Seine Ausgabe geht verloren."))
            }
        }
        .foregroundColor(theme.text)
        .padding(8)
    }

    /// Wait for a background command to end, then show what it printed.
    private func follow(_ job: RunningCommand) async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            do {
                guard let out = try await machine.client.output(of: job) else { continue }
                finish(job, AmigaText.console(out).trimmingCharacters(in: .whitespacesAndNewlines))
                return
            } catch AmigaWireError.refused(let why) {
                if !Task.isCancelled { jobNote = why }
            } catch {}                                          // offline for a moment
        }
    }

    private func finish(_ ended: RunningCommand, _ output: String) {
        guard job?.id == ended.id else { return }
        transcript.append(ShellEntry(command: ended.command, rc: nil, output: output))
        job = nil
    }

    private func stop(_ current: RunningCommand) {
        Task {
            do {
                try await machine.client.breakCommand()
                jobNote = t("Ctrl-C sent. Not every program obeys it.", "Ctrl-C gesendet. Nicht jedes Programm reagiert darauf.")
            } catch AmigaWireError.refused("no command is running") {
                finish(current, t("(already ended)", "(war schon beendet)"))
            } catch { jobNote = error.localizedDescription }
        }
    }

    private func letGo(_ stuck: RunningCommand) {
        Task {
            do {
                try await machine.client.abandonCommand()
                finish(stuck, t("(left running on the Amiga)", "(läuft auf dem Amiga weiter)"))
            } catch { jobNote = error.localizedDescription }
        }
    }

    private func run() {
        let cmd = command.trimmingCharacters(in: .whitespaces)
        guard !cmd.isEmpty, !running else { return }
        command = ""
        running = true
        Task {
            defer { running = false }
            do {
                switch try await machine.client.execFollowing(cmd) {
                case .finished(let rc, let out):
                    transcript.append(ShellEntry(command: cmd, rc: rc,
                        output: AmigaText.console(out).trimmingCharacters(in: .whitespacesAndNewlines)))
                case .running(let started):
                    jobNote = ""
                    job = started
                case .blocked(let earlier):
                    jobNote = t("The Amiga runs one command at a time; “\(cmd)” was not started.",
                                "Der Amiga führt nur einen Befehl gleichzeitig aus; „\(cmd)“ wurde nicht gestartet.")
                    command = cmd
                    job = earlier
                }
            } catch {
                transcript.append(ShellEntry(command: cmd, rc: -1,
                    output: error.localizedDescription))
            }
        }
    }
}
