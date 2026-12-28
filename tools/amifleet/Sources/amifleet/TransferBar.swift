import SwiftUI
import AmigaKit

/// A running upload or download: what it is, how far, and a way to stop it.
struct TransferBar: View {
    @Environment(\.theme) private var theme
    @Environment(\.language) private var t
    let note: TransferNote
    /// Text on a dark backdrop, as over the VNC picture.
    var onDark = false
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(note.stopping ? t("stopping after this piece…", "breche nach diesem Stück ab…") : note.label)
                    .font(theme.font(10)).foregroundColor(onDark ? .white : theme.sidebarText)
                    .lineLimit(1).truncationMode(.middle)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(onDark ? Color.white.opacity(0.25) : theme.section)
                        Rectangle().fill(onDark ? Color.white : theme == .macOS ? Color.accentColor : theme.sidebarText)
                            .frame(width: geo.size.width * CGFloat(min(max(0, note.fraction), 1)))
                    }
                    .overlay(Rectangle().stroke(onDark ? Color.white.opacity(0.6) : theme.outline, lineWidth: 0.5))
                }
                .frame(height: 7)
                .accessibilityElement()
                .accessibilityLabel(t("Progress", "Fortschritt"))
                .accessibilityValue("\(note.percent) %")
            }
            Text("\(note.percent) %").font(theme.font(10)).monospacedDigit()
                .foregroundColor(onDark ? .white : theme.sidebarText)
                .frame(minWidth: 34, alignment: .trailing)
            Button(t("Cancel", "Abbrechen"), action: cancel).themedButton().disabled(note.stopping)
                .help(t("Stop the transfer. Nothing half-finished is left behind.",
                        "Übertragung abbrechen. Es bleibt nichts Halbes zurück."))
        }
    }
}
