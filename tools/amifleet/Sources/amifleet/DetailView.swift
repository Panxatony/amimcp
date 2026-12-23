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
        HStack(spacing: 8) {
            Circle().fill(status.online ? .green : .red).frame(width: 9, height: 9)
            Text("\(machine.name)  ·  \(status.agent)").font(theme.font(12)).bold()
                .titleText()
            Spacer()
            Button("ARexx") { openWindow(id: "arexx", value: machine.id) }
                .themedButton().disabled(!status.online)
                .help(t("Control programs by script", "Programme per Skript steuern"))
            Button("Tasks") { openWindow(id: "tasks", value: machine.id) }
                .themedButton().disabled(!status.online)
                .help(t("Running tasks and their priorities", "Laufende Tasks und ihre Prioritäten"))
            Button(t("Refresh", "Aktualisieren")) { fleet.refreshNow(); Task { await loadDisks() } }.themedButton()
        }
        .padding(8)
        .titleBar(active: status.online)
    }

    private var report: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("Report", "Bericht")).font(theme.font(12)).bold().padding(.bottom, 2)
                ForEach(status.info.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(key).font(theme.font(10)).foregroundColor(theme.secondaryText)
                        Text(value).font(theme.font(11)).foregroundColor(theme.text)
                            .textSelection(.enabled)
                    }
                    .padding(.bottom, 3)
                }
                if status.supports(.devices) { diskList }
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
        .task(id: status.supports(.devices)) { await loadDisks() }
    }

    private var diskList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t("Drives", "Laufwerke")).font(theme.font(12)).bold().padding(.top, 6)
            if !diskError.isEmpty { Text(diskError).font(theme.font(10)).foregroundColor(theme.error) }
            ForEach(disks) { d in
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(d.device) \(d.unit)" + (d.bytes > 0 ? "  \(AmigaDisk.size(d.bytes))" : ""))
                        .font(theme.font(10)).foregroundColor(theme.secondaryText)
                    ForEach(d.partitions) { p in
                        Text("\(p.name):  \(AmigaDisk.size(p.bytes))  \(p.fileSystem)")
                            .font(theme.font(11)).foregroundColor(theme.text)
                            .help(p.bootPriority > -128 ? t("Boot priority \(p.bootPriority)", "Boot-Priorität \(p.bootPriority)")
                                                        : t("Not bootable", "Nicht bootfähig"))
                    }
                }
                .textSelection(.enabled)
            }
        }
    }

    private func loadDisks() async {
        guard status.supports(.devices) else { return }
        do { disks = try await machine.client.disks(); diskError = "" }
        catch { diskError = error.localizedDescription }
    }
}
