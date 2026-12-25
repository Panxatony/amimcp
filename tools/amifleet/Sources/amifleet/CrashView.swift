// CrashView.swift — what is known after a crash: the alert exec kept over the
// reset, and how the machine was doing before it, if the agent wrote that down.

import SwiftUI
import AmigaKit

struct CrashView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    let machine: Machine

    @State private var copied = false

    private var status: MachineStatus { fleet.status[machine.id] ?? MachineStatus() }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(t("Last crash", "Letzter Absturz")).font(theme.font(12)).bold().titleText()
                Spacer()
                if let last = status.last {
                    Button(copied ? t("Copied", "Kopiert") : t("Copy as text", "Als Text kopieren")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(last.report(machine: machine.name), forType: .string)
                        copied = true
                    }
                    .themedButton()
                }
                Button(t("Ask again", "Neu abfragen")) { copied = false; fleet.refreshLast(machine.id) }
                    .themedButton().disabled(!status.online || !status.supports(.last))
            }
            .padding(8)
            .titleBar()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let last = status.last { found(last) } else { missing }
                }
                .font(theme.font(11)).foregroundColor(theme.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            }
            .background(theme.inset(0.4)).bevel(sunken: true).padding(8)
        }
        .frame(minWidth: 520, minHeight: 320)
        .background(theme.background)
        .navigationTitle(t("\(machine.name) — last crash", "\(machine.name) — letzter Absturz"))
        .onAppear { fleet.markCrashSeen(machine.id) }
        .onChange(of: status.last) { _ in fleet.markCrashSeen(machine.id) }
    }

    @ViewBuilder private var missing: some View {
        if !status.online {
            Text(t("The Amiga does not answer.", "Der Amiga antwortet nicht."))
        } else if !status.supports(.last) {
            Text(t("This needs amiagent 0.19 or later; this one is \(status.agent).",
                   "Dafür ist amiagent 0.19 oder neuer nötig, hier läuft \(status.agent)."))
        } else {
            Text(t("Asking…", "Frage ab…"))
        }
    }

    @ViewBuilder private func found(_ last: AmigaLast) -> some View {
        section(t("Alert", "Alert")) {
            if let alert = last.alert {
                Text(String(format: "%08X", alert)).font(theme.mono(13)).bold().textSelection(.enabled)
                Text(AmigaAlert.describe(alert))
                if let task = last.alertTask {
                    Text(t("Task at \(String(format: "%08X", task))", "Task an Adresse \(String(format: "%08X", task))"))
                        .foregroundColor(theme.secondaryText)
                }
                Text(t("The Amiga keeps the last alert until it is switched off. It may be older than the last restart.",
                       "Der Amiga behält den letzten Alert, bis er ausgeschaltet wird. Er kann älter sein als der letzte Neustart."))
                    .foregroundColor(theme.secondaryText)
            } else {
                Text(t("None since the Amiga was switched on. A machine that just stood still, or lost power, leaves none.",
                       "Keiner, seit der Amiga eingeschaltet wurde. Ein Rechner, der nur stehen blieb oder den Strom verlor, hinterlässt keinen."))
            }
        }

        section(t("Before", "Davor")) {
            if last.stateFile == nil && last.previous.isEmpty {
                Text(t("The agent keeps no states. Start it with STATE=<file> on a hard disk, and it writes down memory and tasks once a minute; after a crash the last lines are shown here. It is off by default, because a crash during a write leaves that disk to be validated.",
                       "Der Agent hält keine Zustände fest. Mit STATE=<Datei> auf einer Festplatte gestartet, schreibt er einmal je Minute Speicher und Tasks auf; nach einem Absturz stehen die letzten Zeilen hier. Das ist normalerweise aus, weil ein Absturz mitten im Schreiben das Laufwerk zur Überprüfung zwingt."))
                    .foregroundColor(theme.secondaryText)
            } else if last.states.isEmpty {
                Text(t("Nothing from before this start.", "Nichts aus der Zeit vor diesem Start."))
            } else {
                Text(last.crashed
                     ? t("The agent's run before this one ended without a word: the Amiga went down under it. Its last states:",
                         "Der vorige Lauf des Agenten endete ohne Abmeldung: Der Amiga ist unter ihm ausgefallen. Seine letzten Zustände:")
                     : t("The agent was stopped and started again; the Amiga kept running. The states before:",
                         "Der Agent wurde beendet und neu gestartet, der Amiga lief weiter. Die Zustände davor:"))
                table(last.states)
                if let lastState = last.states.last, let boot = last.boot, last.crashed {
                    Text(t("Last sign of life \(AmigaLast.clock(lastState.at)), started again \(AmigaLast.clock(boot)) (the Amiga's clock).",
                           "Letztes Lebenszeichen \(AmigaLast.clock(lastState.at)), neu gestartet \(AmigaLast.clock(boot)) (Uhr des Amigas)."))
                        .foregroundColor(theme.secondaryText)
                }
            }
            if last.stateFailed {
                Text(t("The agent could not write \(last.stateFile ?? "") and has given up.",
                       "Der Agent konnte \(last.stateFile ?? "") nicht schreiben und hat es aufgegeben."))
                    .foregroundColor(theme.error)
            } else if let file = last.stateFile {
                Text(t("States go to \(file) every \(last.every ?? 60) s.", "Zustände gehen alle \(last.every ?? 60) s nach \(file)."))
                    .foregroundColor(theme.secondaryText)
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(theme.font(12)).bold()
            content()
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func table(_ states: [AmigaLast.State]) -> some View {
        let heads = [t("Time", "Zeit"), "Chip", "Fast", t("Largest", "Größter"), "Tasks", t("Last request", "Letzte Anfrage")]
        func size(_ v: Int?) -> String { v.map(MachineStatus.ramSize) ?? "—" }
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
            GridRow { ForEach(heads, id: \.self) { Text($0).foregroundColor(theme.secondaryText) } }
            ForEach(Array(states.enumerated()), id: \.offset) { _, s in
                GridRow {
                    Text(AmigaLast.clock(s.at))
                    Text(size(s.chip)); Text(size(s.fast)); Text(size(s.largest))
                    Text(s.tasks.map(String.init) ?? "—")
                    Text(s.command ?? "—")
                }
            }
        }
        .font(theme.mono(11)).textSelection(.enabled)
    }
}
