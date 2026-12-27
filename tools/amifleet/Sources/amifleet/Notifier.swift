// Notifier.swift — a notification of macOS when an Amiga stops answering and
// when it is back. Off unless switched on in Settings.

import Foundation
import UserNotifications
import AmigaKit

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    static let key = "amifleet.notify"
    static var wanted: Bool { UserDefaults.standard.bool(forKey: key) }

    /// macOS gives notifications only to an app with a bundle; started as a
    /// bare program (`swift run`) there is nobody to ask.
    static var possible: Bool { Bundle.main.bundleIdentifier != nil }

    private var center: UNUserNotificationCenter? { Self.possible ? .current() : nil }

    /// Show them while amifleet is in front too: its window may be behind others.
    func start() { center?.delegate = self }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }

    /// Ask macOS for its yes, once; answers whether notifications may be shown.
    func allow(_ done: @escaping (Bool) -> Void) {
        guard let center else { done(false); return }
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// Whether macOS lets amifleet show them, as far as it says.
    func allowed(_ done: @escaping (Bool) -> Void) {
        guard let center else { done(false); return }
        center.getNotificationSettings { s in
            let ok = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
            DispatchQueue.main.async { done(ok) }
        }
    }

    func tell(_ event: OutageWatch.Event, about m: Machine) {
        guard Self.wanted, let center else { return }
        let note = UNMutableNotificationContent()
        switch event {
        case .down(let since):
            note.title = Language.t("\(m.name) does not answer", "\(m.name) antwortet nicht")
            note.body = Language.t("No answer from \(m.host) since \(since.formatted(date: .omitted, time: .standard)).",
                                   "Keine Antwort von \(m.host) seit \(since.formatted(date: .omitted, time: .standard)).")
        case .back(let after):
            note.title = Language.t("\(m.name) is back", "\(m.name) ist wieder da")
            note.body = Language.t("It did not answer for \(OutageWatch.words(after)).",
                                   "Er hat \(OutageWatch.words(after)) lang nicht geantwortet.")
        }
        note.sound = .default
        // One per Amiga: "back" takes the place of "does not answer".
        center.add(UNNotificationRequest(identifier: m.id.uuidString, content: note, trigger: nil))
    }
}
