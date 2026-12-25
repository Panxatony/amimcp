import XCTest
@testable import AmigaKit

/// AmigaClient against tls_agent.py on localhost.
final class TransportTests: XCTestCase {
    private var port: UInt16 = 0
    private var agent: TestAgent?
    private var client: AmigaClient { AmigaClient(host: "127.0.0.1", port: port, token: "geheim") }

    override func setUp() { port = UInt16.random(in: 20000...48000) }
    override func tearDown() { agent?.stop(); client.forgetCertificate() }

    private func start(_ mode: String) throws {
        agent?.stop(); agent = nil
        agent = try TestAgent("tls_agent.py", port: port, mode: mode)
    }

    func testUmlautsOnTheWire() async throws {
        try start("plain")
        let names = try await client.listDir("Work:Bücher").map(\.name)
        XCTAssertEqual(names, ["Bücher", "Grüße.txt"])
        XCTAssertEqual(agent!.frames("plain").last, "plain 5 576f726b3a42fc63686572")
        let (_, out) = try await client.exec("Echo Größe")
        XCTAssertEqual(out, "Echo Größe")
    }

    func testPlainOnlyAgentStillWorks() async throws {
        try start("plain")
        _ = try await client.ping()
        XCTAssertEqual(AmigaClient.tlsStatus(host: "127.0.0.1", port: port), false)
        XCTAssertFalse(client.hasPinnedCertificate)
    }

    func testTLSIsUsedAndPinned() async throws {
        try start("tls")
        _ = try await client.ping()
        XCTAssertEqual(AmigaClient.tlsStatus(host: "127.0.0.1", port: port), true)
        XCTAssertTrue(client.hasPinnedCertificate)
        XCTAssertEqual(agent!.frames("plain"), [])
    }

    func testChangedCertificateIsRefusedWithoutFallback() async throws {
        try start("tls")
        _ = try await client.ping()
        try start("tls")                                // same port, new certificate
        do { _ = try await client.ping(); XCTFail("accepted a changed certificate") }
        catch TLSError.certificateChanged {}
        XCTAssertEqual(agent!.frames("plain") + agent!.frames("tls"), [])
        client.forgetCertificate()
        _ = try await client.ping()
        XCTAssertEqual(agent!.frames("plain"), [])
    }

    func testPinnedAgentIsNeverSpokenToInClear() async throws {
        try start("tls")
        _ = try await client.ping()
        try start("plain")                              // TLS port gone
        do { _ = try await client.ping(); XCTFail("fell back to plain") } catch {}
        XCTAssertEqual(agent!.frames("plain"), [])
        client.forgetCertificate()
        _ = try await client.ping()
        XCTAssertEqual(agent!.frames("plain").count, 2)
    }

    func testOfflineAtFirstContactDoesNotDisableTLS() async throws {
        do { _ = try await client.ping(); XCTFail("nobody is listening") } catch {}
        try start("tls")
        _ = try await client.ping()
        XCTAssertEqual(agent!.frames("plain"), [])
    }

    func testCommandIsNotRepeatedAfterDrop() async throws {
        try start("drop")
        do { _ = try await client.exec("Delete x"); XCTFail("no answer was sent") } catch {}
        XCTAssertEqual(agent!.frames("tls").filter { $0.hasPrefix("tls 2 ") }.count, 1)
        XCTAssertEqual(agent!.frames("plain"), [])
    }

    func testSilentAgentTimesOut() async throws {
        try start("hang")
        let t0 = Date()
        do { _ = try await client.ping(timeout: 1); XCTFail("no answer was sent") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(t0), 4)
    }

    func testMuteTLSPortFallsBackWhenUnpinned() async throws {
        try start("mute")
        _ = try await client.ping(timeout: 1)
        XCTAssertEqual(agent!.frames("plain").count, 2)
    }
}

/// An agent may answer and hang up at once, as it does when it refuses. What
/// the client still sends then must fail as an error; unguarded, the write
/// raises SIGPIPE and the whole app is gone.
final class HangUpTests: XCTestCase {
    func testWritingToAnAgentThatHungUpIsAnErrorNotTheEnd() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p -> Int32 in
                guard Darwin.bind(listener, p, len) == 0, Darwin.listen(listener, 8) == 0 else { return -1 }
                return getsockname(listener, p, &len)
            }
        }
        XCTAssertEqual(bound, 0)
        let port = UInt16(bigEndian: addr.sin_port)

        let rounds = 40
        let server = Thread {
            for _ in 0..<rounds {
                let c = accept(listener, nil, nil)
                guard c >= 0 else { return }
                var scrap = [UInt8](repeating: 0, count: 64)
                _ = recv(c, &scrap, scrap.count, 0)                 // the AUTH frame
                let ok: [UInt8] = Array("AMI0".utf8) + [0, 0, 0, 0, 0, 0, 0, 0]
                _ = send(c, ok, ok.count, 0)
                usleep(20_000)                                      // let the command start to arrive
                var hard = linger(l_onoff: 1, l_linger: 0)          // close with a reset, unread data and all
                setsockopt(c, SOL_SOCKET, SO_LINGER, &hard, socklen_t(MemoryLayout<linger>.size))
                close(c)
            }
        }
        server.start()

        let client = AmigaClient(host: "127.0.0.1", port: port, token: "geheim")
        let big = Data(count: 8 * 1024 * 1024)
        var failed = 0
        for _ in 0..<rounds {
            do { _ = try client.request(0x06, big, timeout: 5) } catch { failed += 1 }
        }
        XCTAssertEqual(failed, rounds)
    }
}
