import Foundation
import CryptoKit

/// What an agent said when asked who is there (agent 0.22, PROTOCOL.md
/// "Discovery").
public struct AgentAnswer: Sendable, Equatable {
    /// Where the answer came from.
    public var host: String
    public var port: UInt16
    public var tlsPort: UInt16?
    public var version: String
    /// What the Amiga's TCP/IP stack calls the machine; may be empty.
    public var name: String
    /// False for an agent that runs without a token.
    public var hasToken: Bool

    /// The part the agent signed, and its signature.
    var signed: Data
    var mac: Data

    /// True when the agent holds `token`: it signed this answer, for the
    /// question that was asked, with it. An agent without a token proves
    /// nothing, whatever it signed.
    public func proves(token: String) -> Bool {
        guard hasToken, !token.isEmpty else { return false }
        let key = SymmetricKey(data: Data(token.utf8))
        return HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: signed, using: key)
    }
}

/// Finding agents without knowing their address: one UDP packet to everybody,
/// and each agent answers with its ports and a proof that it holds its token.
public enum Discovery {
    public static let port: UInt16 = 7846
    /// A question has to be as long as the longest answer, so that an agent
    /// is of no use for flooding somebody else.
    public static let askLength = 128
    /// 2: the answer names the agent's own address, signed with the rest.
    static let format: UInt8 = 2
    static let label = Data("amiagent-discovery-2".utf8)

    /// 16 bytes nobody can guess, new for every question.
    public static func nonce() -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<16).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    public static func question(nonce: Data) -> Data {
        var q = Data("AMIQ".utf8)
        q.append(contentsOf: [format, 0, 0, 0])
        q.append(nonce.prefix(16))
        q.append(Data(count: askLength - q.count))
        return q
    }

    /// Read an answer that came from `host`. Nil for anything that is not one,
    /// that answers another question than the one with `nonce`, or that names
    /// another address than the one it came from: somebody may have passed the
    /// question on to the agent and handed its answer back, to be taken for it
    /// and be sent the token.
    public static func answer(_ data: Data, nonce: Data, host: String) -> AgentAnswer? {
        let d = [UInt8](data)
        guard d.count >= 64, d.count <= askLength, Array(d[0..<4]) == Array("AMIA".utf8), d[4] == format else { return nil }
        let vlen = Int(d[10]), nlen = Int(d[11])
        guard d.count == 64 + vlen + nlen, Array(d[12..<28]) == [UInt8](nonce) else { return nil }
        var from = in_addr()
        guard inet_pton(AF_INET, host, &from) == 1,
              withUnsafeBytes(of: from, { Array($0) }) == Array(d[28..<32]) else { return nil }
        let port = UInt16(d[6]) << 8 | UInt16(d[7]), tls = UInt16(d[8]) << 8 | UInt16(d[9])
        guard port != 0 else { return nil }
        let text = d[64...]
        return AgentAnswer(
            host: host, port: port, tlsPort: d[5] & 2 != 0 && tls != 0 ? tls : nil,
            version: AmigaText.decode(Data(text.prefix(vlen))),
            name: AmigaText.decode(Data(text.dropFirst(vlen))),
            hasToken: d[5] & 1 != 0,
            signed: label + Data(d[0..<32]) + Data(text), mac: Data(d[32..<64]))
    }

    /// The agent an entry with this token and port has become, if exactly one
    /// of `answers` proves the token on that port. With none, or with several
    /// (two Amigas sharing a token), there is nothing to go by.
    public static func successor(token: String, port: UInt16, in answers: [AgentAnswer]) -> AgentAnswer? {
        let hosts = Set(answers.filter { $0.port == port && $0.proves(token: token) }.map(\.host))
        guard hosts.count == 1, let host = hosts.first else { return nil }
        return answers.first { $0.host == host && $0.port == port }
    }

    /// The broadcast address of every network this Mac is on.
    public static func broadcastAddresses() -> [String] {
        var out: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return [] }
        defer { freeifaddrs(ifap) }
        var p = ifap
        while let cur = p {
            let flags = Int32(cur.pointee.ifa_flags)
            if flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_BROADCAST != 0,
               let a = cur.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
               let b = cur.pointee.ifa_dstaddr, b.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(b, socklen_t(b.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let s = String(cString: host)
                    if !out.contains(s) { out.append(s) }
                }
            }
            p = cur.pointee.ifa_next
        }
        return out
    }

    /// Ask and collect the answers that arrive within `wait` seconds. With no
    /// `targets` the question goes to every network this Mac is on; a target
    /// may also be a single address, which works across routers. Blocks:
    /// call it off the main thread. One answer per agent.
    public static func ask(targets: [String]? = nil, port: UInt16 = Discovery.port, wait: TimeInterval = 1.0) -> [AgentAnswer] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout<Int32>.size))

        let nonce = nonce(), q = question(nonce: nonce)
        let to: [sockaddr_in] = (targets ?? broadcastAddresses()).compactMap { t in
            var sa = sockaddr_in()
            sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sa.sin_family = sa_family_t(AF_INET)
            sa.sin_port = port.bigEndian
            return inet_pton(AF_INET, t, &sa.sin_addr) == 1 ? sa : nil
        }
        guard !to.isEmpty else { return [] }
        func send() {
            for var sa in to {
                q.withUnsafeBytes { raw in
                    withUnsafePointer(to: &sa) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            _ = sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        var found: [AgentAnswer] = []
        let end = Date().addingTimeInterval(wait)
        var again: Date? = Date().addingTimeInterval(min(0.35, wait / 2))   // UDP may lose one
        send()
        while true {
            let now = Date()
            if let a = again, now >= a { send(); again = nil }
            let left = min(end, again ?? end).timeIntervalSince(now)
            if now >= end { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, Int32(max(1, left * 1000))) > 0 else { continue }
            var buf = [UInt8](repeating: 0, count: 512)
            var from = sockaddr_in()
            var flen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let got = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &flen) }
            }
            guard got > 0 else { continue }
            var name = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &from.sin_addr, &name, socklen_t(name.count)) != nil,
                  let a = answer(Data(buf.prefix(got)), nonce: nonce, host: String(cString: name)) else { continue }
            if !found.contains(where: { $0.host == a.host && $0.port == a.port }) { found.append(a) }
        }
        return found.sorted { $0.host.compare($1.host, options: .numeric) == .orderedAscending }
    }
}
