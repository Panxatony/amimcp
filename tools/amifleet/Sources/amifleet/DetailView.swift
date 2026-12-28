// DetailView.swift — one machine up close: the INFO report and the drives.

import SwiftUI
import AmigaKit

struct DetailView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @EnvironmentObject var fleet: Fleet
    @Environment(\.openWindow) private var openWindow
    let machine: Machine

    @State private var disks: [AmigaDisk] = []
    @State private var diskError = ""
    @State private var fills: [AmigaFill] = []
    @State private var fillError = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            report
        }
        .frame(minWidth: 380, minHeight: 300)
        .background(theme.background)
        .navigationTitle("\(machine.name) — " + t("Report", "Bericht"))
    }

    private var status: MachineStatus { fleet.status[machine.id] ?? MachineStatus() }

    private var header: some View {
        WindowBar(active: status.online) {
            StateMark(state: status.online ? .on : .off)
                .accessibilityLabel(status.online ? t("reachable", "erreichbar") : t("off", "aus"))
            Text("\(machine.name)  ·  \(status.agent)").font(theme.font(12)).bold()
                .titleText()
        } controls: {
            Button("ARexx") { openWindow(id: "arexx", value: machine.id) }
                .themedButton().disabled(!status.online)
                .help(t("Control programs by script", "Programme per Skript steuern"))
            Button("Tasks") { openWindow(id: "tasks", value: machine.id) }
                .themedButton().disabled(!status.online)
                .help(t("Running tasks and their priorities", "Laufende Tasks und ihre Prioritäten"))
            Button(t("Refresh", "Aktualisieren")) { fleet.refreshNow(); Task { await loadDrives() } }.themedButton().keyboardShortcut("r")
        }
    }

    private var report: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("Report", "Bericht")).font(theme.font(12)).bold().padding(.bottom, 2)
                if status.online, let load = status.load {
                    Text(t("CPU load, last 5 minutes", "CPU-Last, letzte 5 Minuten") + (load.percent.map { t(", now \($0) %", ", jetzt \($0) %") } ?? ""))
                        .font(theme.font(10)).foregroundColor(theme.secondaryText)
                    LoadCurve(history: status.loads).frame(height: 70).padding(.bottom, 6)
                }
                ForEach(status.info.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(key).font(theme.font(10)).foregroundColor(theme.secondaryText)
                        Text(key == "uptime" ? Int(value).map(AmigaLoad.duration) ?? value : value)
                            .font(theme.font(11)).foregroundColor(theme.text)
                            .textSelection(.enabled)
                    }
                    .padding(.bottom, 3)
                }
                if !disks.isEmpty || !fills.isEmpty || !diskError.isEmpty || !fillError.isEmpty { diskList }
                if let seen = status.lastSeen {
                    Text(t("last seen \(seen.formatted(date: .omitted, time: .standard))", "zuletzt gesehen \(seen.formatted(date: .omitted, time: .standard))"))
                        .font(theme.font(10)).foregroundColor(theme.secondaryText).padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .background(theme.inset(0.4))
        .bevel(sunken: true)
        .padding(8)
        // Once, not with every poll: the agent asks each drive.
        .task(id: status.online) { await loadDrives() }
    }

    private var diskList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t("Drives", "Laufwerke")).font(theme.font(12)).bold().padding(.top, 6)
            ForEach([diskError, fillError].filter { !$0.isEmpty }, id: \.self) {
                Text($0).font(theme.font(10)).foregroundColor(theme.errorText)
            }
            ForEach(disks) { d in
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(d.device) \(d.unit)" + (d.bytes > 0 ? "  \(AmigaDisk.size(d.bytes))" : ""))
                        .font(theme.font(10)).foregroundColor(theme.secondaryText)
                    ForEach(d.partitions) { p in
                        Text("\(p.name):  \(AmigaDisk.size(p.bytes))  \(p.fileSystem)")
                            .font(theme.font(11)).foregroundColor(theme.text)
                            .help(p.bootPriority > -128 ? t("Boot priority \(p.bootPriority)", "Boot-Priorität \(p.bootPriority)")
                                                        : t("Not bootable", "Nicht bootfähig"))
                        if let f = fills.first(where: { same($0, p) }) { fillRow(f, named: false) }
                    }
                }
                .textSelection(.enabled)
            }
            // Drives no device stands behind, or all of them before agent 0.14.
            ForEach(fills.filter { f in !disks.contains { $0.partitions.contains { same(f, $0) } } }) { fillRow($0, named: true) }
        }
    }

    private func same(_ f: AmigaFill, _ p: AmigaDisk.Partition) -> Bool { f.drive.lowercased() == p.name.lowercased() }

    private func fillRow(_ f: AmigaFill, named: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if named { Text("\(f.drive):").font(theme.font(11)).foregroundColor(theme.text) }
            HStack(spacing: 6) {
                FillBar(part: f.used).frame(width: 120)
                Text((f.volume.isEmpty ? "" : f.volume + ": ")
                     + t("\(AmigaDisk.size(f.free)) of \(AmigaDisk.size(f.bytes)) free", "\(AmigaDisk.size(f.free)) von \(AmigaDisk.size(f.bytes)) frei"))
                    .font(theme.font(10)).foregroundColor(theme.secondaryText).lineLimit(1)
            }
        }
    }

    private func loadDrives() async {
        guard status.online else { return }
        await loadDisks()
        do {
            // The RAM Disk takes what it needs, so Info calls it full at all times.
            fills = try await machine.client.fillLevels(volumes: status.volumes).filter { $0.drive.uppercased() != "RAM" }
            fillError = ""
        } catch AmigaWireError.refused(let why) where why.hasPrefix("a command is still running") {
            fillError = t("Fill levels: not now, a command is running in the shell.", "Füllstände: gerade nicht, in der Shell läuft ein Befehl.")
        } catch { fillError = t("Fill levels: ", "Füllstände: ") + error.localizedDescription }
    }

    private func loadDisks() async {
        guard status.supports(.devices) else { return }
        do { disks = try await machine.client.disks(); diskError = "" }
        catch { diskError = error.localizedDescription }
    }
}
