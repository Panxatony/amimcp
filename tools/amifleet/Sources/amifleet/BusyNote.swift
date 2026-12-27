// BusyNote.swift — "the Amiga is busy, the request waits".

import SwiftUI
import AmigaKit

/// Shown while a request to this Amiga is kept by the agent, which then is
/// waiting for a command or a script to end (see AmigaKit's Busy).
struct BusyNote: View {
    let host: String
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    @State private var waiting = false

    var body: some View {
        Group {
            if waiting {
                Text(t("The Amiga is busy with a command or a script. The request waits and is answered afterwards.",
                       "Der Amiga ist mit einem Befehl oder Skript beschäftigt. Die Anfrage wartet und wird danach beantwortet."))
                    .font(theme.font(10)).foregroundColor(theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { waiting = Busy.isWaiting(host) }
        .onReceive(NotificationCenter.default.publisher(for: Busy.changed)) { note in
            guard note.object as? String == host else { return }
            waiting = note.userInfo?["waiting"] as? Bool ?? false
        }
    }
}
