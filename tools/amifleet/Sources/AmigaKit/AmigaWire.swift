// AmigaWire.swift — the amimcp wire protocol, spoken natively.
//
// One request per connection, exactly like server/amiga.py: connect, AUTH if
// a token is set, send one frame, read one response, close. Blocking BSD
// sockets on purpose — the protocol is strictly request/response and a
// deterministic timeout beats juggling NWConnection state. Callers hop off
// the main actor via the async wrappers at the bottom.

import Foundation

public enum AmigaWireError: LocalizedError {
    case unreachable(String)
    case refused(String)        // agent answered ST_ERR; message is its text
    case authRequired
    case unencodable(Character) // no such character in the Amiga's Latin-1

    public var errorDescription: String? {
        switch self {
        case .unreachable(let why): return why
        case .refused(let msg): return msg
        case .authRequired: return Language.t("agent wants a token (AUTH_REQUIRED)", "Agent verlangt ein Token (AUTH_REQUIRED)")
        case .unencodable(let c): return Language.t("the Amiga's character set has no “\(c)”", "Der Zeichensatz des Amigas kennt kein „\(c)“")
        }
    }
}

public struct AmigaScreenshot: Sendable {
    public let width: Int
    public let height: Int
    /// RGBA8888, width*height*4 — palette already applied.
    public let rgba: [UInt8]
}

public struct AmigaScreenInfo: Equatable, Sendable {
    /// 0 is the frontmost, and the only one that takes input.
    public let index: Int
    public let width: Int
    public let height: Int
    public let depth: Int
    public let title: String

    /// Find this screen again in a newer list: screens have no lasting id, and
    /// the index changes whenever one is opened or moved to the front.
    public func find(in list: [AmigaScreenInfo]) -> AmigaScreenInfo? {
        list.filter { $0.title == title && $0.width == width && $0.height == height && $0.depth == depth }
            .min { abs($0.index - index) < abs($1.index - index) }
    }
}

public struct AmigaDirEntry: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let isDir: Bool
    /// A soft link (LIST type L, agents newer than 0.13.0). Never also isDir,
    /// even when it points at a directory — so nothing walks into it.
    public let isLink: Bool
    public let size: Int
    public let protection: String
    public let date: String
    public let name: String
}

/// Amiga raw key codes for the keys that have no printable character
/// (printable text goes through TEXT, which uses the Amiga's own keymap).
public let amigaRawkeys: [String: UInt8] = [
    "backspace": 0x41, "tab": 0x42, "enter": 0x43, "return": 0x44,
    "esc": 0x45, "delete": 0x46, "help": 0x5F, "space": 0x40,
    "up": 0x4C, "down": 0x4D, "right": 0x4E, "left": 0x4F,
    "f1": 0x50, "f2": 0x51, "f3": 0x52, "f4": 0x53, "f5": 0x54,
    "f6": 0x55, "f7": 0x56, "f8": 0x57, "f9": 0x58, "f10": 0x59,
]

public struct AmigaClient: Sendable {
    public let host: String
    public let port: UInt16
    public let token: String

    public init(host: String, port: UInt16 = 7846, token: String = "") {
        self.host = host; self.port = port; self.token = token
    }

    // ---- commands --------------------------------------------------------

    static let cmdPing: UInt8 = 0x01
    static let cmdExec: UInt8 = 0x02
    static let cmdGet: UInt8 = 0x03
    static let cmdPut: UInt8 = 0x04
    static let cmdList: UInt8 = 0x05
    static let cmdInfo: UInt8 = 0x06
    static let cmdShot: UInt8 = 0x07
    static let cmdInput: UInt8 = 0x08
    static let cmdScreens: UInt8 = 0x0A
    static let cmdPointer: UInt8 = 0x0B
    static let cmdHash: UInt8 = 0x0C
    static let cmdUITree: UInt8 = 0x0D
    static let cmdUIAct: UInt8 = 0x0E
    static let cmdMenus: UInt8 = 0x0F
    static let cmdAuth: UInt8 = 0x10
    static let cmdArexx: UInt8 = 0x12
    static let cmdRexxPorts: UInt8 = 0x13
    static let cmdGetRange: UInt8 = 0x14

    // ---- one transaction -------------------------------------------------

    /// The agent's TLS listener defaults to the plain port + 1.
    private var tlsPort: UInt16 { port &+ 1 }

    /// Which transport a host resolved to: true = TLS, false = plain, nil = not
    /// yet contacted.
    public static func tlsStatus(host: String, port: UInt16 = 7846) -> Bool? {
        TLSAvailability.status(host, port &+ 1)
    }

    /// True once this agent has answered over TLS: from then on the client
    /// refuses to talk to it unencrypted.
    public var hasPinnedCertificate: Bool { TOFUStore.pin(host: host, port: tlsPort) != nil }

    /// Forget the pinned certificate — after the agent was reinstalled, or went
    /// back to a build without TLS. The next contact starts from scratch.
    public func forgetCertificate() {
        TOFUStore.forget(host: host, port: tlsPort)
        TLSAvailability.reset(host, tlsPort)
    }

    public func request(_ code: UInt8, _ payload: Data = Data(),
                 timeout: TimeInterval = 10) throws -> Data {
        do { return try once(code, payload, timeout: timeout) }
        catch let first as AmigaWireError {
            guard case .unreachable = first, Busy.patient.contains(code), isBusy() else { throw first }
            return try waitingOut(code, payload, timeout: timeout)
        }
    }

    /// One request, one connection, no second try.
    func once(_ code: UInt8, _ payload: Data = Data(),
                      timeout: TimeInterval = 10) throws -> Data {
        let auth = try AmigaText.encode(token)
        // Who is asking, while this Mac has reserved the Amiga or waits for it.
        let name = try Leases.name(host, port).map { try AmigaText.encode($0) }
        // Prefer TLS. Plain is used only for an agent that has never answered
        // over TLS, and only when the tunnel could not be opened at all: once a
        // command may have been sent, repeating it could run it twice.
        let pinned = hasPinnedCertificate
        var tlsFailed = false
        if pinned || TLSAvailability.shouldTry(host, tlsPort) {
            let t = TLSTransport(host: host, port: tlsPort, timeout: timeout)
            defer { t.close() }
            do {
                try t.open()
            } catch let e as TLSError {
                switch e {
                case .certificateChanged: throw e
                case .unavailable(let why, let offline):
                    if pinned {
                        throw AmigaWireError.unreachable(
                            offline ? why : Language.t("TLS failed, not going unencrypted: \(why)",
                                                            "TLS fehlgeschlagen, kein Wechsel auf Klartext: \(why)"))
                    }
                }
                tlsFailed = true
            }
            if !tlsFailed { return try exchangeTLS(t, code, payload, auth: auth, name: name) }
        }
        let fd = try connect(timeout: timeout)
        defer { close(fd) }
        applyIOTimeout(fd, timeout)
        // Only now is it "no TLS here" rather than "switched off just now".
        if tlsFailed { TLSAvailability.recordPlain(host, tlsPort) }
        if !auth.isEmpty {
            try sendFrame(fd, Self.cmdAuth, auth)
            _ = try readResponse(fd)     // empty OK, or throws
        }
        if let name {
            try sendFrame(fd, Self.cmdAs, name)
            _ = try readResponse(fd)
        }
        try sendFrame(fd, code, payload)
        return try readResponse(fd)
    }

    /// One request/response inside an open tunnel.
    private func exchangeTLS(_ t: TLSTransport, _ code: UInt8, _ payload: Data,
                             auth: Data, name: Data?) throws -> Data {
        // Pin on the first well-formed answer, so that some unrelated TLS
        // service met during a LAN scan is not remembered as an agent.
        func read() throws -> Data {
            do {
                let body = try Self.parseResponse { try t.recvExact($0) }
                try t.commitPin()
                return body
            } catch let e as AmigaWireError {
                switch e {
                case .refused, .authRequired: try t.commitPin()
                default: break
                }
                throw e
            }
        }
        if !auth.isEmpty {
            try t.send(Self.buildFrame(Self.cmdAuth, auth))
            _ = try read()
        }
        if let name {
            try t.send(Self.buildFrame(Self.cmdAs, name))
            _ = try read()
        }
        try t.send(Self.buildFrame(code, payload))
        let body = try read()
        TLSAvailability.recordTLS(host, tlsPort)
        return body
    }

    /// Build a wire frame — shared by the plain and TLS paths.
    static func buildFrame(_ code: UInt8, _ payload: Data) -> Data {
        var frame = Data("AMI0".utf8)
        frame.append(contentsOf: [code, 0, 0, 0])
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    /// Parse a response given a byte reader — shared by the plain and TLS paths.
    static func parseResponse(_ recv: (Int) throws -> Data) throws -> Data {
        let header = try recv(12)
        guard header.prefix(4) == Data("AMI0".utf8) else {
            throw AmigaWireError.unreachable("bad magic in response")
        }
        let status = header[header.startIndex + 4]
        let length = header.subdata(in: header.startIndex + 8 ..< header.startIndex + 12)
            .withUnsafeBytes { UInt32(bigEndian: $0.load(as: UInt32.self)) }
        guard length <= 16 * 1024 * 1024 else {
            throw AmigaWireError.unreachable("response claims \(length) bytes")
        }
        let body = try recv(Int(length))
        switch status {
        case 0x00: return body
        case 0x01: throw AmigaWireError.refused(AmigaText.decode(body))
        case 0x02: throw AmigaWireError.authRequired
        default: throw AmigaWireError.unreachable("unknown status \(status)")
        }
    }

    // ---- framing ---------------------------------------------------------

    private func sendFrame(_ fd: Int32, _ code: UInt8, _ payload: Data) throws {
        var frame = Data("AMI0".utf8)
        frame.append(contentsOf: [code, 0, 0, 0])
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try frame.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                guard n > 0 else { throw AmigaWireError.unreachable(Language.t("send failed: \(errnoText())", "Senden fehlgeschlagen: \(errnoText())")) }
                sent += n
            }
        }
    }

    private func readResponse(_ fd: Int32) throws -> Data {
        let header = try recvExact(fd, 12)
        guard header.prefix(4) == Data("AMI0".utf8) else {
            throw AmigaWireError.unreachable("bad magic in response")
        }
        let status = header[4]
        let length = header.subdata(in: 8..<12).withUnsafeBytes {
            UInt32(bigEndian: $0.load(as: UInt32.self))
        }
        guard length <= 16 * 1024 * 1024 else {
            throw AmigaWireError.unreachable("response claims \(length) bytes")
        }
        let body = try recvExact(fd, Int(length))
        switch status {
        case 0x00: return body
        case 0x01: throw AmigaWireError.refused(AmigaText.decode(body))
        case 0x02: throw AmigaWireError.authRequired
        default: throw AmigaWireError.unreachable("unknown status \(status)")
        }
    }

    private func recvExact(_ fd: Int32, _ n: Int) throws -> Data {
        var out = Data(capacity: n)
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count < n {
            let want = min(buf.count, n - out.count)
            let got = recv(fd, &buf, want, 0)
            guard got > 0 else {
                throw AmigaWireError.unreachable(got == 0 ? Language.t("connection closed mid-frame", "Verbindung mitten in der Antwort getrennt")
                                                          : Language.t("recv failed: \(errnoText())", "Empfang fehlgeschlagen: \(errnoText())"))
            }
            out.append(contentsOf: buf[0..<got])
        }
        return out
    }

    // ---- socket plumbing -------------------------------------------------

    private func connect(timeout: TimeInterval) throws -> Int32 {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM,
                             ai_protocol: IPPROTO_TCP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let info = res else {
            throw AmigaWireError.unreachable(Language.t("cannot resolve \(host)", "\(host) nicht gefunden"))
        }
        defer { freeaddrinfo(res) }

        let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
        guard fd >= 0 else { throw AmigaWireError.unreachable("socket: \(errnoText())") }
        // The agent may answer and hang up while a body is still being sent.
        // Writing on then is an error to report; by default it would be a
        // signal that ends the whole app.
        var quiet: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))

        // Non-blocking connect with a real deadline, then back to blocking.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
        if rc != 0 && errno != EINPROGRESS {
            close(fd); throw AmigaWireError.unreachable(Language.t("connect: \(errnoText())", "Verbinden: \(errnoText())"))
        }
        if rc != 0 {
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Int32(timeout * 1000))
            guard ready == 1 else {
                close(fd); throw AmigaWireError.unreachable(Language.t("connect timeout to \(host)", "Keine Verbindung zu \(host) (Zeitüberschreitung)"))
            }
            var err: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
            guard err == 0 else {
                close(fd); throw AmigaWireError.unreachable(Language.t("connect: \(posixText(err))", "Verbinden: \(posixText(err))"))
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    private func applyIOTimeout(_ fd: Int32, _ timeout: TimeInterval) {
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - floor(timeout)) * 1e6))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func errnoText() -> String { posixText(errno) }
}

// ---- async high-level API -----------------------------------------------

extension AmigaClient {
    private func detached<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try body() }.value
    }

    public func ping(timeout: TimeInterval = 10) async throws -> String {
        let body = try await detached { try request(Self.cmdPing, timeout: timeout) }
        return AmigaText.decode(body).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func info() async throws -> [String: String] {
        let body = try await detached { try request(Self.cmdInfo) }
        var out: [String: String] = [:]
        for line in AmigaText.decode(body).split(separator: "\n") {
            if let eq = line.firstIndex(of: "=") {
                out[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
        }
        return out
    }

    /// Returns (rc, output). Deadline is the agent-side limit in seconds.
    public func exec(_ command: String, deadline: UInt16 = 60) async throws -> (Int32, String) {
        var built = Data()
        var d = deadline.bigEndian
        withUnsafeBytes(of: &d) { built.append(contentsOf: $0) }
        try built.append(AmigaText.encode(command))
        let payload = built
        let body = try await detached {
            try request(Self.cmdExec, payload, timeout: TimeInterval(deadline) + 15)
        }
        guard body.count >= 4 else { throw AmigaWireError.unreachable("short EXEC reply") }
        let rc = body.prefix(4).withUnsafeBytes { Int32(bigEndian: $0.load(as: Int32.self)) }
        return (rc, AmigaText.decode(body.dropFirst(4)))
    }

    /// Run an ARexx program string on the Amiga; returns (rc, RESULT). The
    /// source IS the program (not a filename), so `address 'DOPUS.1'; 'cmd'`
    /// drives any ARexx-aware app. Needs ARexx (RexxMast) running.
    public func arexx(_ source: String, timeout: TimeInterval = 60) async throws -> (Int32, String) {
        let payload = try AmigaText.encode(source)
        let body = try await detached { try request(Self.cmdArexx, payload, timeout: timeout) }
        guard body.count >= 4 else { throw AmigaWireError.unreachable("short AREXX reply") }
        let rc = body.prefix(4).withUnsafeBytes { Int32(bigEndian: $0.load(as: Int32.self)) }
        return (rc, AmigaText.decode(body.dropFirst(4)))
    }

    public func screens() async throws -> [AmigaScreenInfo] {
        let body = try await detached { try request(Self.cmdScreens) }
        var out: [AmigaScreenInfo] = []
        var i = body.startIndex
        func u8() -> Int { defer { i = body.index(after: i) }; return Int(body[i]) }
        func u16() -> Int { let hi = u8(); return hi << 8 | u8() }
        guard body.count >= 1 else { return out }
        let count = u8()
        for _ in 0..<count {
            guard body.distance(from: i, to: body.endIndex) >= 11 else { break }
            let idx = u8(); let w = u16(); let h = u16(); let depth = u8()
            i = body.index(i, offsetBy: 4)          // modeid, unused here
            let tlen = u8()
            let title = AmigaText.decode(body[i..<body.index(i, offsetBy: tlen)])
            i = body.index(i, offsetBy: tlen)
            out.append(AmigaScreenInfo(index: idx, width: w, height: h, depth: depth, title: title))
        }
        return out
    }

    /// Payload for a screen by index, or full-width rows of it; empty (the whole
    /// front one) also suits agents that know no index.
    private static func region(_ screen: Int, _ rows: Range<Int>?) -> Data {
        guard screen != 0 || rows != nil else { return Data() }
        let y = rows?.lowerBound ?? 0, h = rows?.count ?? 0
        return Data([0, 0, UInt8(y >> 8), UInt8(y & 0xFF), 0, 0, UInt8(h >> 8), UInt8(h & 0xFF), UInt8(clamping: screen)])
    }

    public func regionHash(screen: Int = 0, rows: Range<Int>? = nil) async throws -> UInt32 {
        let body = try await detached { try request(Self.cmdHash, Self.region(screen, rows)) }
        guard body.count >= 4 else { throw AmigaWireError.unreachable("short HASH reply") }
        return body.prefix(4).withUnsafeBytes { UInt32(bigEndian: $0.load(as: UInt32.self)) }
    }

    // ---- file transfer (GET / PUT / LIST) --------------------------------

    /// A directory listing. `path` is an AmigaDOS dir like `Work:` or `SYS:Tools`.
    public func listDir(_ path: String) async throws -> [AmigaDirEntry] {
        let body = try await detached { try request(Self.cmdList, AmigaText.encode(path)) }
        var out: [AmigaDirEntry] = []
        for line in AmigaText.decode(body).split(separator: "\n") {
            // type <TAB> size <TAB> protection <TAB> date <TAB> name  (name last:
            // AmigaDOS names may contain spaces but never tabs).
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count == 5 else { continue }
            out.append(AmigaDirEntry(isDir: parts[0] == "D",
                                     isLink: parts[0] == "L",
                                     size: Int(parts[1]) ?? 0,
                                     protection: String(parts[2]),
                                     date: String(parts[3]),
                                     name: String(parts[4])))
        }
        out.sort { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
        return out
    }

    /// The mounted volumes as directory entries, named without the colon.
    public func volumes() async throws -> [AmigaDirEntry] {
        (try await info()["volumes"] ?? "").split(separator: ",").map {
            AmigaDirEntry(isDir: true, isLink: false, size: 0, protection: "", date: "", name: String($0))
        }
        .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// List the Amiga's public message ports — what ARexx can `address`.
    public func rexxPorts() async throws -> [String] {
        let body = try await detached { try request(Self.cmdRexxPorts) }
        return AmigaText.decode(body).split(separator: "\n").map(String.init)
    }

    /// Download a file's raw bytes (single frame; ≤ 16 MB). Use `download` for
    /// arbitrary sizes.
    public func getFile(_ path: String, timeout: TimeInterval = 120) async throws -> Data {
        try await detached {
            try request(Self.cmdGet, AmigaText.encode(path), timeout: timeout)
        }
    }

    /// Read `length` bytes of a file at `offset` (GETRANGE).
    public func getRange(_ path: String, offset: Int, length: Int, timeout: TimeInterval = 120) async throws -> Data {
        var payload = Data()
        var o = UInt32(offset).bigEndian; withUnsafeBytes(of: &o) { payload.append(contentsOf: $0) }
        var l = UInt32(length).bigEndian; withUnsafeBytes(of: &l) { payload.append(contentsOf: $0) }
        try payload.append(AmigaText.encode(path))
        let built = payload
        return try await detached { try request(Self.cmdGetRange, built, timeout: timeout) }
    }

    /// The piece of a download: small enough that the progress moves and a
    /// cancel takes hold soon, large enough to cost little.
    public static let downloadChunk = 512 * 1024

    /// Download a file of any size: one GET when it is small, else in
    /// `chunk` GETRANGE pieces, with `progress` after each and a way out
    /// between them when the task is cancelled. `size` is the file's byte
    /// length. Reads are kept ≥ 32 KB (a PiStorm SD-read quirk corrupts smaller
    /// ones), so a small final piece is read as a 32 KB window and trimmed.
    /// Nothing is kept of a download that does not finish.
    public func download(_ path: String, size: Int, chunk: Int = AmigaClient.downloadChunk,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        if size <= chunk {
            let d = try await getFile(path, timeout: 300)
            progress?(1); return d
        }
        let minRead = 32 * 1024
        var out = Data(); out.reserveCapacity(size)
        var off = 0
        while off < size {
            try Task.checkCancellation()
            let remaining = size - off
            if remaining >= chunk || remaining >= minRead {
                let n = min(chunk, remaining)
                do {
                    out.append(try await getRange(path, offset: off, length: n, timeout: 300))
                } catch AmigaWireError.refused(let msg) where off == 0 && msg.contains("unknown command") && size <= Self.maxFrame {
                    // An agent too old for pieces: all at once, as before.
                    let d = try await getFile(path, timeout: 300)
                    progress?(1); return d
                }
                off += n
            } else {
                // final sliver < 32 KB: read a 32 KB window ending at EOF, keep the tail
                let winOff = max(0, size - minRead)
                let win = try await getRange(path, offset: winOff, length: size - winOff, timeout: 300)
                out.append(win.suffix(remaining))
                off = size
            }
            progress?(Double(off) / Double(size))
        }
        return out
    }

    /// The agent's per-frame ceiling (AMI_MAXFRAME). GET/PUT can't exceed it in
    /// one shot, so larger files are chunked.
    public static let maxFrame = 16 * 1024 * 1024

    /// Upload of any size: a small file goes in one PUT, a larger one in checked
    /// PUTRANGE pieces. For an agent before 0.16 it is instead split into
    /// ≤ `chunk` parts, each PUT, then reassembled on the Amiga with `Join`.
    /// `progress` is called with 0…1 as parts land.
    public func sendFile(_ path: String, _ data: Data, chunk: Int = 8 * 1024 * 1024,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws {
        // A live view of this Amiga takes its turns between the pieces.
        let lane = await Lane.of(self)
        await lane.began()
        do {
            try await sendPieces(path, data, chunk: chunk, progress: progress)
            await lane.ended()
        } catch {
            await lane.ended()
            throw error
        }
    }

    private func sendPieces(_ path: String, _ data: Data, chunk: Int,
                            progress: (@Sendable (Double) -> Void)?) async throws {
        if data.count > Self.uploadChunk,
           try await uploadRanges(path, data, progress: progress) { return }
        if data.count <= chunk {
            try await putFile(path, data, timeout: 300)
            progress?(1)
            return
        }
        let n = (data.count + chunk - 1) / chunk
        var parts: [String] = []
        do {
            for i in 0..<n {
                try Task.checkCancellation()
                let lo = i * chunk, hi = min(lo + chunk, data.count)
                let part = "\(path).ap\(i)"
                parts.append(part)
                try await putFile(part, data.subdata(in: lo..<hi), timeout: 300)
                progress?(Double(i + 1) / Double(n + 1))       // leave a slice for Join
                await Lane.of(self).breathe()
            }
        } catch {
            // Given up or failed: the parts that arrived are of no use.
            let me = self, left = parts.map { "\"\($0)\"" }.joined(separator: " ")
            Task.detached { _ = try? await me.exec("Delete \(left) QUIET", deadline: 120) }
            throw error
        }
        let quoted = parts.map { "\"\($0)\"" }.joined(separator: " ")
        let (rc, out) = try await exec("Join \(quoted) AS \"\(path)\"", deadline: 180)
        _ = try? await exec("Delete \(quoted) QUIET", deadline: 120)
        guard rc == 0 else { throw AmigaWireError.refused("Join failed (rc \(rc)): \(out)") }
        progress?(1)
    }

    /// Upload raw bytes to `path` (creating/overwriting the file).
    public func putFile(_ path: String, _ data: Data, timeout: TimeInterval = 120) async throws {
        let pathBytes = try AmigaText.encode(path)
        var built = Data()
        var len = UInt16(pathBytes.count).bigEndian
        withUnsafeBytes(of: &len) { built.append(contentsOf: $0) }
        built.append(pathBytes)
        built.append(data)
        let payload = built
        _ = try await detached { try request(Self.cmdPut, payload, timeout: timeout) }
    }

    // ---- semantic GUI layer (UITREE / UIACT / MENUS) ---------------------

    /// The frontmost screen's Intuition window/gadget tree, as text (see
    /// PROTOCOL.md UITREE). Parse with `FleetUINode.parse`.
    public func uiTree() async throws -> String {
        let body = try await detached { try request(Self.cmdUITree) }
        return AmigaText.decode(body)
    }

    /// Click a gadget by identity: `gadget` is a GadgetID or a label/role
    /// substring, `window` optionally scopes by title/index. Returns the
    /// agent's short summary; throws `.refused` if nothing matched.
    @discardableResult
    public func uiClick(gadget: String, window: String = "", double: Bool = false) async throws -> String {
        let payload = "\(double ? "dclick" : "click")\t\(window)\t\(gadget)"
        let body = try await detached { try request(Self.cmdUIAct, AmigaText.encode(payload)) }
        return AmigaText.decode(body)
    }

    /// A window's menu strip as text (default: the active window). See
    /// PROTOCOL.md MENUS.
    public func menus(window: String = "") async throws -> String {
        let body = try await detached { try request(Self.cmdMenus, AmigaText.encode(window)) }
        return AmigaText.decode(body)
    }

    /// Invoke a menu item by its shortcut character (right-Amiga+char).
    @discardableResult
    public func menuShortcut(_ char: Character) async throws -> String {
        let payload = "menushort\t\t\(char)"
        let body = try await detached { try request(Self.cmdUIAct, AmigaText.encode(payload)) }
        return AmigaText.decode(body)
    }

    public func screenshot(screen: Int = 0, timeout: TimeInterval = 60) async throws -> AmigaScreenshot {
        try await rawShot(screen: screen, timeout: timeout).decoded()
    }

    public func rawShot(screen: Int = 0, rows: Range<Int>? = nil, timeout: TimeInterval = 60) async throws -> RawShot {
        try RawShot(reply: try await detached { try request(Self.cmdShot, Self.region(screen, rows), timeout: timeout) })
    }

    // ---- input injection -------------------------------------------------

    public func click(x: Int, y: Int, button: UInt8 = 0, count: UInt8 = 1) async throws {
        let p = Data([5,                                 // IN_CLICK
                      UInt8(x >> 8), UInt8(x & 0xFF), UInt8(y >> 8), UInt8(y & 0xFF),
                      button, count])
        _ = try await detached { try request(Self.cmdInput, p) }
    }

    public func type(_ text: String) async throws {
        // Latin-1, mapped through the Amiga's own keymap on the far side.
        let bytes = AmigaText.encodeDropping(text)
        guard !bytes.isEmpty else { return }
        let p = Data([4] + bytes)                        // IN_TEXT
        _ = try await detached { try request(Self.cmdInput, p) }
    }

    public func pressKey(rawcode: UInt8, qualifier: UInt16 = 0) async throws {
        // One connection per frame, press then release — a press without a
        // release reads as a finger resting on the key (README, 0.4.0 notes).
        for down: UInt8 in [1, 0] {
            let p = Data([3,                             // IN_KEY
                          rawcode, down, UInt8(qualifier >> 8), UInt8(qualifier & 0xFF)])
            _ = try await detached { try request(Self.cmdInput, p) }
        }
    }
}
