// SettingsView.swift — the Settings window (⌘,): theme, language, CPU load.

import SwiftUI
import AmigaKit

struct SettingsView: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @AppStorage(Theme.defaultsKey) private var themeSetting = Theme.standard
    @AppStorage(Language.defaultsKey) private var languageSetting = Language.Setting.system
    @AppStorage(Fleet.loadKey) private var showLoad = true
    @State private var leaseName = Fleet.leaseName

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text(t("Theme", "Theme")).font(theme.font())
                    Picker("", selection: $themeSetting) {
                        ForEach(Theme.allCases) { Text($0.name).tag($0) }
                    }
                }
                GridRow {
                    Text(t("Language", "Sprache")).font(theme.font())
                    Picker("", selection: $languageSetting) {
                        Text(t("System language", "Systemsprache")).tag(Language.Setting.system)
                        Text("Deutsch").tag(Language.Setting.de)
                        Text("English").tag(Language.Setting.en)
                    }
                    .onChange(of: languageSetting) { $0.apply() }
                }
            }
            .labelsHidden()
            Toggle(t("Show CPU load", "CPU-Last anzeigen"), isOn: $showLoad)
                .font(theme.font())
            Text(t("Needs agent 0.18. While this is on, a small program on the Amiga measures the load. Switched off, it ends after about 15 seconds.",
                   "Braucht Agent 0.18. Solange das an ist, misst ein kleines Programm auf dem Amiga die Last. Ausgeschaltet endet es nach etwa 15 Sekunden."))
                .font(theme.font(10)).foregroundColor(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(t("Name when reserving", "Name beim Reservieren")).font(theme.font())
                TextField("amifleet", text: $leaseName).themedField()
                    .onChange(of: leaseName) { UserDefaults.standard.set(Leases.clean($0), forKey: Fleet.leaseNameKey) }
            }
            Text(t("Under this name amifleet reserves an Amiga (Amiga menu, agent 0.17+). The Amiga decides by the name which priority it allows. Up to 31 characters, no spaces. A change counts from the next reservation.",
                   "Unter diesem Namen reserviert amifleet einen Amiga (Menü Amiga, ab Agent 0.17). Der Amiga legt anhand des Namens fest, welche Priorität er zulässt. Höchstens 31 Zeichen, keine Leerzeichen. Eine Änderung gilt ab der nächsten Reservierung."))
                .font(theme.font(10)).foregroundColor(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Text(t("macOS's own menu items change language the next time amifleet starts.",
                   "Die Standardmenüs von macOS wechseln die Sprache beim nächsten Start von amifleet."))
                .font(theme.font(10)).foregroundColor(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(theme.text)
        .padding(20)
        .frame(width: 380)
        .background(theme.background)
        .navigationTitle(t("Settings", "Einstellungen"))
    }
}
