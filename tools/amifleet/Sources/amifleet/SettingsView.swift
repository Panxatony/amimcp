// SettingsView.swift — the Settings window (⌘,), in sections: appearance,
// machines, notifications, reserving.

import SwiftUI
import AmigaKit

struct SettingsView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @AppStorage(Theme.defaultsKey) private var themeSetting = Theme.standard
    @AppStorage(Language.defaultsKey) private var languageSetting = Language.Setting.system
    @AppStorage(Fleet.loadKey) private var showLoad = true
    @AppStorage(TextSize.defaultsKey) private var textSize = TextSize.small
    @State private var leaseName = Fleet.leaseName
    @AppStorage(Notifier.key) private var notify = false
    /// What macOS says to notifications from amifleet; nil while not asked.
    @State private var notifyAllowed: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            section(t("Appearance", "Darstellung")) {
                LabeledContent(t("Theme", "Theme")) {
                    Picker(t("Theme", "Theme"), selection: $themeSetting) {
                        ForEach(Theme.allCases) { Text($0.name).tag($0) }
                    }
                    .labelsHidden()
                }
                LabeledContent(t("Text size", "Schriftgröße")) {
                    Picker(t("Text size", "Schriftgröße"), selection: $textSize) {
                        ForEach(TextSize.allCases) { Text($0.name(t)).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.segmented)
                }
                LabeledContent(t("Language", "Sprache")) {
                    Picker(t("Language", "Sprache"), selection: $languageSetting) {
                        Text(t("System language", "Systemsprache")).tag(Language.Setting.system)
                        Text("Deutsch").tag(Language.Setting.de)
                        Text("English").tag(Language.Setting.en)
                    }
                    .labelsHidden()
                    .onChange(of: languageSetting) { $0.apply() }
                }
                note(t("macOS's own menu items change language the next time amifleet starts.",
                       "Die Standardmenüs von macOS wechseln die Sprache beim nächsten Start von amifleet."))
            }
            section(t("Machines", "Rechner")) {
                Toggle(t("Show CPU load", "CPU-Last anzeigen"), isOn: $showLoad)
                note(t("Needs agent 0.18. While this is on, a small program on the Amiga measures the load. Switched off, it ends after about 15 seconds.",
                       "Braucht Agent 0.18. Solange das an ist, misst ein kleines Programm auf dem Amiga die Last. Ausgeschaltet endet es nach etwa 15 Sekunden."))
            }
            section(t("Notifications", "Mitteilungen")) {
                Toggle(t("Notify when an Amiga stops answering or is back", "Melden, wenn ein Amiga nicht mehr antwortet oder wieder da ist"), isOn: $notify)
                    .disabled(!Notifier.possible)
                    .onChange(of: notify) { on in
                        if on { Notifier.shared.allow { notifyAllowed = $0 } }
                    }
                note(t("A notification of macOS, also while amifleet is behind other windows; amifleet has to be open. Silence of less than \(Int(OutageWatch.patience)) seconds is not reported.",
                       "Eine Mitteilung von macOS, auch wenn amifleet hinter anderen Fenstern liegt; amifleet muss dazu offen sein. Schweigen von weniger als \(Int(OutageWatch.patience)) Sekunden wird nicht gemeldet."))
                if !Notifier.possible {
                    note(t("Not available: amifleet was started as a bare program, not as an app.",
                           "Nicht verfügbar: amifleet wurde als bloßes Programm gestartet, nicht als App."))
                } else if notify, notifyAllowed == false {
                    Text(t("macOS does not let amifleet show notifications. Allow them in System Settings → Notifications → amifleet.",
                           "macOS lässt amifleet keine Mitteilungen zeigen. Erlaube sie in den Systemeinstellungen → Mitteilungen → amifleet."))
                        .font(theme.font(10)).foregroundColor(theme.errorText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            section(t("Reserving", "Reservieren")) {
                LabeledContent(t("Name", "Name")) {
                    TextField("amifleet", text: $leaseName).themedField()
                        .accessibilityLabel(t("Name when reserving", "Name beim Reservieren"))
                        .onChange(of: leaseName) { UserDefaults.standard.set(Leases.clean($0), forKey: Fleet.leaseNameKey) }
                }
                note(t("Under this name amifleet reserves an Amiga (Amiga menu, agent 0.17+). The Amiga decides by the name which priority it allows. Up to 31 characters, no spaces. A change counts from the next reservation.",
                       "Unter diesem Namen reserviert amifleet einen Amiga (Menü Amiga, ab Agent 0.17). Der Amiga legt anhand des Namens fest, welche Priorität er zulässt. Höchstens 31 Zeichen, keine Leerzeichen. Eine Änderung gilt ab der nächsten Reservierung."))
            }
        }
        .font(theme.font())
        .foregroundColor(theme.text)
        .padding(20)
        .frame(width: theme.wide(420))
        .background(theme.background)
        .navigationTitle(t("Settings", "Einstellungen"))
        .onAppear { if notify { Notifier.shared.allowed { notifyAllowed = $0 } } }
    }

    /// A headed group of settings, in a box of its own.
    private func section<Rows: View>(_ title: String, @ViewBuilder _ rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(theme.font(11)).bold().foregroundColor(theme.secondaryText)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10) { rows() }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(theme.card)
                .bevel()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(theme.font(10)).foregroundColor(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}
