// AmigaLast.swift — what can be told after a crash (LAST, agent 0.19): the
// last alert, which exec carries over a reset, and the states the agent wrote
// down before it, if it was started with STATE=.

import Foundation

public struct AmigaLast: Equatable, Sendable {
    /// One line the agent wrote down while it ran.
    public struct State: Equatable, Sendable {
        public var at = 0, boot = 0                 // the Amiga's clock, seconds
        public var chip: Int?, fast: Int?, largest: Int?, tasks: Int?
        public var command: String?
        /// The agent ended on purpose here.
        public var stopped = false
    }

    public var alert: UInt32?
    public var alertTask: UInt32?
    public var now: Int?
    /// When the Amiga booted, by its own clock; nil if it cannot tell.
    public var boot: Int?
    /// Where the agent keeps its states; nil if it keeps none.
    public var stateFile: String?
    public var every: Int?
    public var stateFailed = false
    /// From the run before this one, oldest first.
    public var previous: [State] = []

    public init() {}

    static func parse(_ text: String) -> AmigaLast {
        var out = AmigaLast()
        for line in text.split(whereSeparator: \.isNewline) {
            let pair = line.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let value = String(pair[1])
            switch pair[0] {
            case "alert": out.alert = UInt32(value, radix: 16)
            case "alert_task": out.alertTask = UInt32(value, radix: 16)
            case "now": out.now = Int(value)
            case "boot": out.boot = Int(value).flatMap { $0 > 0 ? $0 : nil }
            case "state": out.stateFile = value == "off" ? nil : value
            case "every": out.every = Int(value)
            case "state_error": out.stateFailed = true
            case "prev": if let s = state(value) { out.previous.append(s) }
            default: break
            }
        }
        return out
    }

    private static func state(_ line: String) -> State? {
        var s = State(), seen = false
        for field in line.split(separator: " ") {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let n = Int(pair[1])
            switch pair[0] {
            case "t": if let n { s.at = n; seen = true }
            case "boot": s.boot = n ?? 0
            case "chip": s.chip = n
            case "fast": s.fast = n
            case "largest": s.largest = n
            case "tasks": s.tasks = n
            case "cmd": s.command = pair[1] == "-" ? nil : String(pair[1])
            case "stop": s.stopped = n == 1
            default: break
            }
        }
        return seen ? s : nil
    }

    /// The run before this one ended without a word, on another boot: the
    /// Amiga went down under it. An agent that was only started again has the
    /// same boot time, give or take what the two clocks drift.
    public var crashed: Bool {
        guard let last = previous.last, !last.stopped else { return false }
        guard let boot, last.boot > 0 else { return true }
        return abs(boot - last.boot) > 30
    }

    /// The states of the run that crashed; the closing line of a clean stop is
    /// not one.
    public var states: [State] { previous.filter { !$0.stopped } }

    /// Names what there is to tell, so that it can be marked as seen; nil if
    /// there is nothing.
    public var mark: String? {
        guard alert != nil || crashed else { return nil }
        return String(format: "%08X", alert ?? 0) + "/" + String(crashed ? previous.last?.at ?? 0 : 0)
    }

    /// The Amiga's clock counts seconds from 1978 in its own local time, so it
    /// is shown as it stands, whatever zone the Mac is in.
    public static func clock(_ seconds: Int, in language: Language = .current) -> String {
        let f = DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.locale = Locale(identifier: language == .de ? "de_DE" : "en_GB")
        f.dateStyle = .short
        f.timeStyle = .medium
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(seconds + 252_460_800)))
    }

    /// As text, for a bug report: in English, whatever the app speaks.
    public func report(machine: String) -> String {
        var out = ["\(machine)"]
        if let alert {
            out.append("Alert \(String(format: "%08X", alert)): \(AmigaAlert.describe(alert, in: .en))")
            if let alertTask { out.append("Task \(String(format: "%08X", alertTask))") }
        } else {
            out.append("No alert")
        }
        if let boot { out.append("Booted \(Self.clock(boot, in: .en))") }
        if !states.isEmpty {
            out.append(crashed ? "Before the crash:" : "Before the agent was started again:")
            for s in states {
                var fields = [Self.clock(s.at, in: .en)]
                if let v = s.chip { fields.append("chip \(v)") }
                if let v = s.fast { fields.append("fast \(v)") }
                if let v = s.largest { fields.append("largest \(v)") }
                if let v = s.tasks { fields.append("tasks \(v)") }
                if let v = s.command { fields.append("last \(v)") }
                out.append("  " + fields.joined(separator: ", "))
            }
        }
        return out.joined(separator: "\n")
    }
}

/// An alert number in words, as far as the number itself says it.
public enum AmigaAlert {
    static let cpu: [UInt32: (String, String)] = [
        2: ("bus error", "Busfehler"), 3: ("address error", "Adressfehler"),
        4: ("illegal instruction", "ungültiger Befehl"), 5: ("division by zero", "Division durch null"),
        6: ("CHK instruction", "CHK-Befehl"), 7: ("TRAPV instruction", "TRAPV-Befehl"),
        8: ("privilege violation", "Privilegverletzung"), 9: ("trace", "Trace"),
        10: ("line-A emulator, an unknown instruction", "Line-A, ein unbekannter Befehl"),
        11: ("line-F emulator, an unknown or FPU instruction", "Line-F, ein unbekannter oder FPU-Befehl"),
    ]
    static let subsystem: [UInt32: String] = [
        0x01: "exec.library", 0x02: "graphics.library", 0x03: "layers.library", 0x04: "intuition.library",
        0x05: "math library", 0x07: "dos.library", 0x08: "ramlib", 0x09: "icon.library",
        0x0A: "expansion.library", 0x0B: "diskfont.library", 0x10: "audio.device", 0x11: "console.device",
        0x12: "gameport.device", 0x13: "keyboard.device", 0x14: "trackdisk.device", 0x15: "timer.device",
        0x20: "cia.resource", 0x21: "disk.resource", 0x22: "misc.resource", 0x30: "bootstrap",
        0x31: "Workbench", 0x32: "DiskCopy", 0x33: "gadtools.library", 0x34: "utility.library",
    ]
    static let general: [UInt32: (String, String)] = [
        0x01: ("not enough memory", "zu wenig Speicher"), 0x02: ("could not make a library", "Bibliothek ließ sich nicht anlegen"),
        0x03: ("could not open a library", "Bibliothek ließ sich nicht öffnen"),
        0x04: ("could not open a device", "Gerät ließ sich nicht öffnen"),
        0x05: ("could not open a resource", "Ressource ließ sich nicht öffnen"), 0x06: ("I/O error", "Ein-/Ausgabefehler"),
        0x07: ("no signal", "kein Signal frei"), 0x08: ("bad parameter", "falscher Parameter"),
        0x09: ("too many closes of a library", "Bibliothek zu oft geschlossen"),
        0x0A: ("too many closes of a device", "Gerät zu oft geschlossen"),
        0x0B: ("could not create a process", "Prozess ließ sich nicht anlegen"),
    ]
    /// The ones worth knowing by heart.
    static let specific: [UInt32: (String, String)] = [
        0x0100_0005: ("the list of free memory is damaged", "die Liste des freien Speichers ist beschädigt"),
        0x0100_0009: ("memory was freed twice", "Speicher wurde zweimal freigegeben"),
        0x0100_000C: ("a semaphore is in a bad state", "eine Semaphore ist in einem ungültigen Zustand"),
        0x0100_000F: ("memory was freed at a bad address", "Speicher wurde an einer falschen Adresse freigegeben"),
        0x0100_0006: ("no memory for an interrupt server", "kein Speicher für einen Interrupt-Server"),
        0x0400_000E: ("a bad message arrived at Intuition", "Intuition bekam eine ungültige Nachricht"),
        0x0700_0007: ("a disk block is damaged (bitmap)", "ein Block des Datenträgers ist beschädigt (Bitmap)"),
        0x0700_000B: ("bad checksum on a disk block", "falsche Prüfsumme in einem Block des Datenträgers"),
    ]

    public static func describe(_ code: UInt32, in language: Language = .current) -> String {
        func t(_ pair: (String, String)) -> String { language(pair.0, pair.1) }
        let dead = code & 0x8000_0000 != 0, plain = code & 0x7FFF_FFFF
        let kind = dead ? language("the system could not go on", "das System konnte nicht weiterlaufen")
                        : language("recoverable", "behebbar")
        if plain < 0x100 {
            let what = cpu[plain].map(t) ?? language("processor exception \(plain)", "Prozessor-Ausnahme \(plain)")
            return language("processor: \(what) — usually a program gone wrong, or bad memory",
                              "Prozessor: \(what). Meist ein fehlerhaftes Programm oder defekter Speicher")
        }
        var parts: [String] = []
        if let s = subsystem[plain >> 24] { parts.append(s) }
        if let s = specific[plain] { parts.append(t(s)) }
        else if let g = general[(plain >> 16) & 0xFF] { parts.append(t(g)) }
        if parts.isEmpty { parts.append(language("not a number the system defines", "keine vom System festgelegte Nummer")) }
        return parts.joined(separator: ": ") + " (\(kind))"
    }
}
