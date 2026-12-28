// VNCLauncher.swift — the Amiga-side lifecycle for amifleet's native VNC view:
// check whether AmiVNC is installed, install it on request (amipkg), set its
// password, and start it detached. RFBView then renders it natively (RFBClient)
// — no macOS Screen Sharing, which can't complete a session with AmiVNC's
// 2001-era RFB. See amivnc-modern-client-quirks for the gory details.

import Foundation
import AmigaKit

enum VNCLauncher {
    /// AmiVNC's password store tops out at 8 characters, and an exactly-8 value
    /// is stored one short of what a modern client sends — so its VNC-auth DES
    /// key differs and every login is rejected. Keep this ≤ 7 (verified live:
    /// 8-char fails auth outright, 5-char passes).
    static let passwordLength = 7
    /// What amifleet set on every Amiga up to 1.8. An AmiVNC started back then
    /// may still run with it, until the Amiga restarts.
    static let oldPassword = "amiga"

    private static let store = KeychainTokenStore(service: "amifleet VNC password")
    /// For as long as the app runs, when the keychain will not take one.
    @MainActor private static var unsaved: [UUID: String] = [:]

    /// The VNC password of this machine: made up at first use and kept in the
    /// keychain. Anybody on the network can reach the VNC port, whatever token
    /// the agent asks for, so it must not be one that everybody knows.
    @MainActor static func password(for machine: Machine) -> String {
        if let known = (try? store.read(machine.id)) ?? unsaved[machine.id], known.count == passwordLength {
            return known
        }
        let fresh = newPassword()
        do { try store.write(fresh, for: machine.id, label: "\(machine.name) (VNC)") }
        catch { unsaved[machine.id] = fresh }
        return fresh
    }

    /// Letters and digits only: it travels inside a shell line. None that look alike.
    static func newPassword() -> String {
        let letters = Array("abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<passwordLength).map { _ in letters.randomElement()! })
    }

    @MainActor static func forget(_ id: UUID) {
        try? store.delete(id)
        unsaved[id] = nil
    }
    /// Where the server started for `port` writes what it has to say.
    static func log(_ port: Int) -> String { "T:amifleet-vnc-\(port).log" }

    /// What AmiVNC said when it was started and did not stay: "Cannot open
    /// cybergraphics.library" on an Amiga without a graphics card system, for
    /// one. Nil when it said nothing, or still runs and holds the file.
    static func startupMessage(_ client: AmigaClient, fast: Bool) async -> String? {
        try? await Task.sleep(nanoseconds: 700_000_000)      // let it finish writing
        guard let (rc, out) = try? await client.exec("Type \(log(activePort(fast: fast)))", deadline: 15), rc == 0 else { return nil }
        // Run's own line is no reason.
        let text = out.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("[CLI ") }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(300))
    }

    static let port = 5900          // full colour (native depth)
    static let fastPort = 5901      // "Fast": AmiVNC -a, BGR233 = 1 byte/pixel

    static func activePort(fast: Bool) -> Int { fast ? fastPort : port }
    /// The .020 build runs on every CPU (040/060/Emu68); performance here is
    /// I/O-bound, so we favour compatibility over an 060-tuned binary.
    static let exe = "SYS:Programs/AmiVNC/AmiVNC.020"

    struct Result { let ok: Bool; let message: String }

    /// True when the AmiVNC executable exists (`List` returns rc 0 only then).
    static func isInstalled(_ client: AmigaClient) async -> Bool {
        let (rc, _) = (try? await client.exec("List \(exe) LFORMAT=%N", deadline: 15)) ?? (-1, "")
        return rc == 0
    }

    /// Install AmiVNC via amipkg (on request). Refreshes the catalog first so a
    /// machine that has never seen the `amivnc` package can still find it, then
    /// installs. Both `amipkg` (in C:) and the `AMIPKG:` assign are tried, since
    /// which one resolves varies by machine. Network fetch → generous deadlines.
    static func install(_ client: AmigaClient) async -> Result {
        // By its own drawer first: the bare name only works where amipkg is in
        // the path, and where a drawer of that name is in reach instead, the
        // Shell takes "amipkg install …" for a change of directory.
        var said = ""
        for tool in ["AMIPKG:amipkg", "AMIGAIMAGER:amipkg", "amipkg"] {
            _ = try? await client.exec("\(tool) update", deadline: 120)
            let (rc, out) = (try? await client.exec("\(tool) install amivnc", deadline: 180)) ?? (-1, "")
            if rc == 0 { return Result(ok: true, message: Language.t("AmiVNC installed.", "AmiVNC ist installiert.")) }
            if await isInstalled(client) {
                return Result(ok: true, message: Language.t("AmiVNC installed.", "AmiVNC ist installiert."))
            }
            // Keep what the first spelling that ran had to say; try the others.
            let text = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if said.isEmpty, rc != -1, !text.isEmpty, !text.lowercased().contains("unknown command") { said = text }
        }
        if !said.isEmpty {
            return Result(ok: false, message: Language.t("amipkg couldn’t install AmiVNC:\n\(said.prefix(400))", "amipkg konnte AmiVNC nicht installieren:\n\(said.prefix(400))"))
        }
        return Result(ok: false,
            message: Language.t("Couldn’t run amipkg to install AmiVNC. Install it on the Amiga: `AMIPKG:amipkg install amivnc`.", "amipkg ließ sich nicht starten. Installiere AmiVNC auf dem Amiga: `AMIPKG:amipkg install amivnc`."))
    }

    /// Set the password and start AmiVNC detached, listening on \(port).
    /// Idempotent: if the server is already up (port in use) the second start
    /// just exits harmlessly.
    @discardableResult
    static func startServer(_ client: AmigaClient, password: String, fast: Bool = false) async -> Result {
        // 1. Write the password file (AmiVNC -p… sets it and exits).
        _ = try? await client.exec("\(exe) -p\(password)", deadline: 20)
        // 2. Start the server detached. The `<NIL:` is load-bearing: without a
        //    redirected input, AmiVNC's inherited console handle closes the moment
        //    the launching shell returns and the server exits with it. With
        //    `<NIL:` it stays up, serving the frontmost screen. `-s` sets the
        //    port; `-a` requests BGR233 (1 byte/pixel) for the low-bandwidth mode.
        //    Full colour and fast use separate ports because AmiVNC can't be
        //    stopped remotely to switch flags on one port.
        let p = activePort(fast: fast)
        //    What it prints goes to a file: if it gives up at once, that is
        //    the only place its reason is to be found.
        _ = try? await client.exec("Delete >NIL: \(log(p)) QUIET", deadline: 10)
        //    The file is named behind the program: before it, it would only
        //    catch Run's own "[CLI 4]".
        _ = try? await client.exec("Run >NIL: <NIL: \(exe) >\(log(p)) <NIL: -s\(p)\(fast ? " -a" : "")", deadline: 10)
        return Result(ok: true, message: Language.t("AmiVNC is serving :\(p).", "AmiVNC läuft auf :\(p)."))
    }
}
