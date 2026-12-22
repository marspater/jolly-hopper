//
//  EgressProxyTests.swift
//  SiphonTests
//

import XCTest
import Network
import WebKit
@testable import Siphon

final class EgressProxyTests: XCTestCase {
    func testForwardAuthorityBracketsIPv6Literals() {
        XCTAssertEqual(EgressProxyServer.forwardAuthority(host: "2606:4700::1111", port: 8080), "[2606:4700::1111]:8080")
        XCTAssertEqual(EgressProxyServer.forwardAuthority(host: "2606:4700::1111", port: nil), "[2606:4700::1111]")
        XCTAssertEqual(EgressProxyServer.forwardAuthority(host: "example.com", port: 8080), "example.com:8080")
        XCTAssertEqual(EgressProxyServer.forwardAuthority(host: "93.184.215.14", port: nil), "93.184.215.14")
    }

    func testProxyRejectsBareAndUnicodeHeaderNewlinesBeforeResolving() async throws {
        let lookups = LockedValue(0)
        let proxy = EgressProxyServer(targetValidator: { _, _ in true }, addressResolver: { _ in
            lookups.mutate { $0 += 1 }
            return ["127.0.0.1"]
        })
        let port = try await proxy.start()
        defer { proxy.stop() }
        for newline in ["\r", "\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}"] {
            let response = try await sendThroughProxy(port: port,
                "GET http://example.com/video HTTP/1.1\r\nHost: example.com\r\nUser-Agent: Original\(newline)X-Injected: value\r\n\r\n")
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 400"), response)
        }
        XCTAssertEqual(lookups.get(), 0)
    }

    func testProxyClosesClientThatNeverFinishesItsRequestHeaders() async throws {
        let proxy = EgressProxyServer(targetValidator: { _, _ in true }, addressResolver: { _ in ["127.0.0.1"] })
        proxy.requestHeaderTimeout = 0.3
        let port = try await proxy.start()
        defer { proxy.stop() }
        let response = try await sendThroughProxy(port: port, "GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n")
        XCTAssertEqual(response, "")
    }

    func testDefaultProxyResolvesOnceAndRejectsPrivateOrNonNumericResults() {
        let lookups = LockedValue(0)
        let proxy = EgressProxyServer(addressResolver: { _ in
            lookups.mutate { $0 += 1 }
            return ["8.8.8.8"]
        })
        XCTAssertEqual(proxy.approvedAddresses(host: "does-not-resolve.invalid", port: 443), ["8.8.8.8"])
        XCTAssertEqual(lookups.get(), 1)
        for address in ["127.0.0.1", "10.0.0.1", "public-looking.example"] {
            let blocked = EgressProxyServer(addressResolver: { _ in [address] })
            XCTAssertNil(blocked.approvedAddresses(host: "example.com", port: 443))
        }
    }

    func testExplicitCustomDownloaderGetsTheBoundaryAndSessionsRetire() async throws {
        EgressBoundary.$proxyURL.withValue("http://127.0.0.1:4321") {
            EgressBoundary.$ytdlpExecutablePath.withValue("/custom/downloader") {
                let args = ["/custom/downloader", "--dump-json", "--", "https://example.com/video"]
                XCTAssertEqual(EgressBoundary.applying(to: args), [args[0], "--proxy", "http://127.0.0.1:4321"] + args.dropFirst())
                XCTAssertEqual(EgressBoundary.applying(to: ["/custom/ffmpeg", "-version"]), ["/custom/ffmpeg", "-version"])
            }
        }
        let proxy = EgressProxyServer()
        let port = try await proxy.start()
        let route = "http://127.0.0.1:\(port)"
        let first = EgressBoundary.$proxyURL.withValue(route) { EgressBoundary.session }
        proxy.stop()
        let second = EgressBoundary.$proxyURL.withValue(route) { EgressBoundary.session }
        XCTAssertFalse(first === second)
        EgressBoundary.retireSession(for: port)
    }

    func testConcurrentStartsShareOneListenerAndRestartAfterStop() async throws {
        let proxy = EgressProxyServer()
        async let first = proxy.start()
        async let second = proxy.start()
        let ports = try await [first, second]
        XCTAssertNotEqual(ports[0], 0)
        XCTAssertEqual(ports[0], ports[1], "Concurrent callers must share one listener")

        proxy.stop()
        let restarted = try await proxy.start()
        defer { proxy.stop() }
        XCTAssertNotEqual(restarted, 0)
    }

    func testStartReplacesListenerThatDiedAfterStartup() async throws {
        let proxy = EgressProxyServer()
        _ = try await proxy.start()
        defer { proxy.stop() }

        let dead = try XCTUnwrap(proxy.listener)
        dead.cancel()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            if case .cancelled = dead.state { return true }
            return false
        }, object: nil)
        await fulfillment(of: [gone], timeout: 5)

        let port = try await proxy.start()
        XCTAssertFalse(proxy.listener === dead, "A dead listener must be replaced, not reused")
        let response = try await sendThroughProxy(
            port: port,
            "CONNECT 127.0.0.1:1 HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 403"), "Expected the new listener to answer, got: \(response)")
    }

    func testSharedProxyRequiresItsLaunchCredential() async throws {
        let shared = EgressProxyServer.shared.proxyURL(port: 1)
        let url = try XCTUnwrap(URL(string: shared))
        XCTAssertEqual(url.user, EgressProxyServer.credentialUser)
        XCTAssertGreaterThanOrEqual(url.password?.count ?? 0, 32, "The secret must not be guessable")

        let proxy = EgressProxyServer(credential: "secret-token")
        let port = try await proxy.start()
        defer { proxy.stop() }
        XCTAssertEqual(proxy.proxyURL(port: port), "http://siphon:secret-token@127.0.0.1:\(port)")

        let connect = "CONNECT 127.0.0.1:1 HTTP/1.1\r\nHost: 127.0.0.1:1\r\n"
        for header in ["", "Proxy-Authorization: Basic \(Data("siphon:wrong".utf8).base64EncodedString())\r\n"] {
            let refused = try await sendThroughProxy(port: port, connect + header + "\r\n")
            XCTAssertTrue(refused.hasPrefix("HTTP/1.1 407"), "Expected 407, got: \(refused)")
            XCTAssertTrue(refused.contains("Proxy-Authenticate: Basic realm=\"Siphon\""), "FFmpeg retries only after a Basic challenge")
        }
        let token = Data("siphon:secret-token".utf8).base64EncodedString()
        let accepted = try await sendThroughProxy(port: port, connect + "Proxy-Authorization: Basic \(token)\r\n\r\n")
        XCTAssertTrue(accepted.hasPrefix("HTTP/1.1 403"), "An authorized client reaches the boundary check, got: \(accepted)")
    }

    /// yt-dlp's argv is visible to other local processes; the credential
    /// reaches it through a private config file instead.
    func testProxyCredentialNeverReachesYtdlpArguments() throws {
        let args = ["/x/yt-dlp", "--proxy", "http://siphon:secret-token@127.0.0.1:4321", "--", "https://example.com/v"]
        let routed = try EgressBoundary.movingProxyCredentialToConfig(args)
        let file = try XCTUnwrap(routed.configFile)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(routed.args, ["/x/yt-dlp", "--config-locations", file.path, "--", "https://example.com/v"])
        XCTAssertFalse(routed.args.joined(separator: " ").contains("secret-token"))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "--proxy http://siphon:secret-token@127.0.0.1:4321\n")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)

        let plain = ["/x/yt-dlp", "--proxy", "http://127.0.0.1:4321", "--", "https://example.com/v"]
        let unchanged = try EgressBoundary.movingProxyCredentialToConfig(plain)
        XCTAssertEqual(unchanged.args, plain)
        XCTAssertNil(unchanged.configFile)
    }

    func testResolverSessionAnswersTheProxyCredentialChallenge() async throws {
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data("REACHED".utf8)) }
        defer { server.stop() }
        let proxy = EgressProxyServer(targetValidator: { _, port in port == Int(serverPort) },
                                      addressResolver: { _ in ["127.0.0.1"] }, credential: "secret-token")
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let route = proxy.proxyURL(port: proxyPort)
        defer { EgressBoundary.retireSession(for: proxyPort) }
        // The thumbnail path takes the session inside a short binding and sends
        // the request after it ends, so the credential must travel with the session.
        let session = EgressBoundary.$proxyURL.withValue(route) { EgressBoundary.session }
        let (data, response) = try await session.boundedData(for: URLRequest(url: URL(string: "http://127.0.0.1:\(serverPort)/")!))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "REACHED")
        XCTAssertEqual(server.hitCount, 1)
        XCTAssertTrue(server.lastRequestText.contains("Connection: close"), "The request must go through the proxy")
        XCTAssertEqual(EgressBoundary.$proxyURL.withValue(route) { EgressBoundary.webKitProxyConfigurations.count }, 1)
    }

    func testBoundedDataStopsReadingAfterItsDeadline() async throws {
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data(repeating: 0x61, count: 64 * 1024)) }
        defer { server.stop() }
        let request = URLRequest(url: URL(string: "http://127.0.0.1:\(serverPort)/")!)

        do {
            _ = try await URLSession.shared.boundedData(for: request, deadline: .zero)
            XCTFail("A body that outlasts the deadline must not be returned")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        let (data, _) = try await URLSession.shared.boundedData(for: request)
        XCTAssertEqual(data.count, 64 * 1024)

        let small = MockHTTPServer()
        let smallPort = try small.start { _ in (200, [:], Data(repeating: 0x61, count: 100)) }
        defer { small.stop() }
        do {
            _ = try await URLSession.shared.boundedData(for: URLRequest(url: URL(string: "http://127.0.0.1:\(smallPort)/")!), deadline: .zero)
            XCTFail("A small body must also respect the deadline")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
    }

    func testBoundedDataDeadlineCoversAServerThatNeverResponds() async throws {
        // A listener that never accepts: the kernel completes the handshake and
        // the request sits unanswered, so only the deadline can end the wait.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && Darwin.listen(fd, 4) == 0 && Darwin.getsockname(fd, $0, &length) == 0
            }
        }
        XCTAssertTrue(bound)
        let port = UInt16(bigEndian: addr.sin_port)

        let start = ContinuousClock.now
        do {
            _ = try await URLSession.shared.boundedData(
                for: URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!),
                deadline: .milliseconds(300)
            )
            XCTFail("A server that never responds must not hold the caller")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    func testProxyBlocksDirectLoopbackConnection() async throws {
        let proxy = EgressProxyServer()
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let response = try await sendThroughProxy(
            port: proxyPort,
            "CONNECT 127.0.0.1:\(proxyPort) HTTP/1.1\r\nHost: 127.0.0.1:\(proxyPort)\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 403"), "Expected 403, got: \(response)")
    }

    func testProxyBlocksDirectPrivateIPConnection() async throws {
        let proxy = EgressProxyServer()
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let response = try await sendThroughProxy(
            port: proxyPort,
            "GET http://192.168.1.1/secret HTTP/1.1\r\nHost: 192.168.1.1\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 403"), "Expected 403, got: \(response)")
    }

    func testProxyBlocksRedirectToLoopback() async throws {
        let privateServer = MockHTTPServer()
        let privatePort = try privateServer.start { _ in
            (200, ["Content-Type": "text/plain"], Data("SECRET LEAKED".utf8))
        }
        defer { privateServer.stop() }

        let publicServer = MockHTTPServer()
        let publicPort = try publicServer.start { requestPath in
            if requestPath == "/redirect" {
                return (302, ["Location": "http://127.0.0.1:\(privatePort)/secret"], Data())
            }
            return (404, [:], Data())
        }
        defer { publicServer.stop() }

        // Treat the "public" mock as allowed; everything else uses the real policy.
        let proxy = EgressProxyServer(targetValidator: { host, port in
            if port == Int(publicPort) { return true }
            return ExternalDownloadTargetPolicy.isAllowedTarget(host: host, port: port)
        })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let first = try await sendThroughProxy(
            port: proxyPort,
            "GET http://127.0.0.1:\(publicPort)/redirect HTTP/1.1\r\nHost: 127.0.0.1:\(publicPort)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(first.hasPrefix("HTTP/1.1 302"), "Expected the redirect to pass through, got: \(first)")

        // Following the redirect through the proxy must be refused.
        let second = try await sendThroughProxy(
            port: proxyPort,
            "GET http://127.0.0.1:\(privatePort)/secret HTTP/1.1\r\nHost: 127.0.0.1:\(privatePort)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(second.hasPrefix("HTTP/1.1 403"), "Expected 403, got: \(second)")
        XCTAssertFalse(second.contains("SECRET LEAKED"))

        XCTAssertEqual(privateServer.hitCount, 0, "Private loopback server must have received 0 requests")
        XCTAssertEqual(publicServer.hitCount, 1, "Public server must have received the initial request")
    }

    func testProxyChecksResolvedAddressesNotJustTheName() async throws {
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data("REACHED".utf8)) }
        defer { server.stop() }

        // The name passes but none of its addresses do: the proxy must judge
        // (and connect to) what the name resolves to, not the name alone.
        let proxy = EgressProxyServer(targetValidator: { host, _ in host == "localhost" })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let response = try await sendThroughProxy(
            port: proxyPort,
            "GET http://localhost:\(serverPort)/ HTTP/1.1\r\nHost: localhost:\(serverPort)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 403"), "Expected 403, got: \(response)")
        XCTAssertEqual(server.hitCount, 0)
    }

    func testProxyFallsBackToNextResolvedAddress() async throws {
        // The mock listens on 127.0.0.1 only. A fixed resolver puts ::1 (which
        // refuses) first, so the request only succeeds through the fallback.
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data("REACHED".utf8)) }
        defer { server.stop() }

        let proxy = EgressProxyServer(
            targetValidator: { _, port in port == Int(serverPort) },
            addressResolver: { _ in ["::1", "127.0.0.1"] }
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let response = try await sendThroughProxy(
            port: proxyPort,
            "GET http://mock.example:\(serverPort)/ HTTP/1.1\r\nHost: mock.example:\(serverPort)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"), "Expected 200, got: \(response)")
        XCTAssertEqual(server.hitCount, 1)
    }

    func testProxyRacesPastAnAddressThatNeverAnswers() async throws {
        // 192.0.2.1 (TEST-NET-1) is never routed, like a silently dropping IPv6
        // path. Walking addresses in order would wait out its 5 s timeout.
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data("REACHED".utf8)) }
        defer { server.stop() }
        let proxy = EgressProxyServer(
            targetValidator: { _, port in port == Int(serverPort) },
            addressResolver: { _ in ["192.0.2.1", "127.0.0.1"] }
        )
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let started = Date()
        let response = try await sendThroughProxy(
            port: proxyPort,
            "GET http://mock.example:\(serverPort)/ HTTP/1.1\r\nHost: mock.example:\(serverPort)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"), "Expected 200, got: \(response)")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "The next address joins after 250 ms")
    }

    func testUpstreamAddressesAlternateFamilies() {
        XCTAssertEqual(
            EgressProxyServer.interleavedByFamily(["2001:db8::1", "2001:db8::2", "192.0.2.1", "192.0.2.2", "192.0.2.3"]),
            ["2001:db8::1", "192.0.2.1", "2001:db8::2", "192.0.2.2", "192.0.2.3"]
        )
        XCTAssertEqual(EgressProxyServer.interleavedByFamily(["192.0.2.1", "2001:db8::1"]), ["192.0.2.1", "2001:db8::1"])
        XCTAssertEqual(EgressProxyServer.interleavedByFamily([]), [])
    }

    func testProxyForwardsPercentEncodedPathUnchanged() async throws {
        let receivedPath = LockedValue<String?>(nil)
        let server = MockHTTPServer()
        let serverPort = try server.start { path in
            receivedPath.set(path)
            return (200, [:], Data("OK".utf8))
        }
        defer { server.stop() }

        let proxy = EgressProxyServer(targetValidator: { _, port in port == Int(serverPort) })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let response = try await sendThroughProxy(
            port: proxyPort,
            "GET http://127.0.0.1:\(serverPort)/a%20b%2Fc?x=%26 HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"), "Expected 200, got: \(response)")
        XCTAssertEqual(receivedPath.get(), "/a%20b%2Fc?x=%26")
    }

    func testProxyForwardsOneRequestPerUpstreamConnection() async throws {
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data("OK".utf8)) }
        defer { server.stop() }

        let proxy = EgressProxyServer(targetValidator: { _, port in port == Int(serverPort) })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let response = try await sendThroughProxy(
            port: proxyPort,
            "GET http://127.0.0.1:\(serverPort)/ HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n" +
            "Connection: keep-alive, X-Temporary\r\nX-Temporary: internal-value\r\nConnection: X-Other\r\nX-Other: secret\r\nProxy-Connection: keep-alive\r\nKeep-Alive: timeout=5\r\n" +
            "Proxy-Authorization: Basic c2VjcmV0\r\nProxy-Authenticate: Basic realm=\"proxy\"\r\n" +
            "Trailer: Max-Forwards\r\nTrailers: Max-Forwards\r\n" +
            "X-Kept: yes\r\n\r\n"
        )
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"), "Expected 200, got: \(response)")

        let headerLines = server.lastRequestText.components(separatedBy: "\r\n").map { $0.lowercased() }
        XCTAssertEqual(headerLines.filter { $0.hasPrefix("connection:") }, ["connection: close"])
        XCTAssertFalse(headerLines.contains {
            $0.hasPrefix("proxy-connection:") ||
            $0.hasPrefix("keep-alive:") ||
            $0.hasPrefix("proxy-authorization:") ||
            $0.hasPrefix("proxy-authenticate:") ||
            $0.hasPrefix("trailer:") ||
            $0.hasPrefix("trailers:") ||
            $0.hasPrefix("transfer-encoding:")
        })
        XCTAssertFalse(headerLines.contains { $0.hasPrefix("x-temporary:") || $0.hasPrefix("x-other:") })
        XCTAssertTrue(headerLines.contains("x-kept: yes"), "End-to-end headers must still reach the server")
    }

    func testProxyDoesNotForwardPipelinedRequestOrItsHeaders() async throws {
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data("OK".utf8)) }
        defer { server.stop() }
        let proxy = EgressProxyServer(targetValidator: { _, port in port == Int(serverPort) })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        for (method, body, hasLength) in [("GET", "", false), ("POST", "", true), ("POST", "first-body", true)] {
            let length = hasLength ? "Content-Length: \(body.utf8.count)\r\n" : ""
            let first = "\(method) http://127.0.0.1:\(serverPort)/first HTTP/1.1\r\nHost: wrong.example\r\n" + length + "\r\n" + body
            let second = "GET http://other.example/second HTTP/1.1\r\nHost: other.example\r\nCookie: second-origin-secret\r\n\r\n"
            let response = try await sendThroughProxy(port: proxyPort, first + second)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200"), response)
            XCTAssertFalse(server.lastRequestText.contains("second-origin-secret"))
            XCTAssertFalse(server.lastRequestText.contains("other.example"))
            XCTAssertTrue(server.lastRequestText.contains("Host: 127.0.0.1:\(serverPort)\r\n"))
            XCTAssertTrue(server.lastRequestText.hasSuffix("\r\n\r\n" + body))
        }
        XCTAssertEqual(server.hitCount, 3)
    }

    func testProxyStreamsExactlyOneFragmentedBodyAfterClientHalfClose() async throws {
        let body = String(repeating: "payload", count: 10000)
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data("FULL RESPONSE".utf8)) }
        defer { server.stop() }
        let proxy = EgressProxyServer(targetValidator: { _, port in port == Int(serverPort) })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let header = "POST http://127.0.0.1:\(serverPort)/upload HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
        let second = "GET http://other.example/ HTTP/1.1\r\nHost: other.example\r\nCookie: secret\r\n\r\n"
        let response = try await sendThroughProxy(port: proxyPort, fragments: [header, String(body.prefix(20000)), String(body.dropFirst(20000)) + second], halfClose: true)
        XCTAssertTrue(response.hasSuffix("FULL RESPONSE"), response)
        XCTAssertTrue(server.lastRequestText.hasSuffix("\r\n\r\n" + body))
        XCTAssertFalse(server.lastRequestText.contains("Cookie: secret"))
    }

    func testProxyRejectsUnsupportedOrAmbiguousForwardRequestsBeforeConnecting() async throws {
        let server = MockHTTPServer()
        let serverPort = try server.start { _ in (200, [:], Data()) }
        defer { server.stop() }
        let proxy = EgressProxyServer(targetValidator: { _, _ in true })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        for (scheme, headers, status) in [
            ("http", "Transfer-Encoding: chunked\r\n", "501"),
            ("http", "transfer-encoding: identity\r\n", "501"),
            ("http", "Transfer-Encoding: chunked\r\nContent-Length: 4\r\n", "400"),
            ("http", "Content-Length: 1\r\nContent-Length: 1\r\n", "400"),
            ("http", "Content-Length: -1\r\n", "400"),
            ("http", "Content-Length: +1\r\n", "400"),
            ("http", "Content-Length: 999999999999999999999999\r\n", "400"),
            ("http", "Connection: Content-Length\r\nContent-Length: 4\r\n", "400"),
            ("https", "", "400"),
            ("ftp", "", "400")
        ] {
            let response = try await sendThroughProxy(port: proxyPort,
                "POST \(scheme)://127.0.0.1:\(serverPort)/ HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n" + headers + "\r\n0\r\n\r\n")
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 " + status), response)
        }
        XCTAssertEqual(server.hitCount, 0)
    }

    func testConnectHalfCloseStillDeliversFullReverseStream() async throws {
        let body = String(repeating: "response", count: 10000)
        let server = MockHTTPServer()
        let serverPort = try server.start(waitForEOF: true) { _ in (200, [:], Data(body.utf8)) }
        defer { server.stop() }
        let proxy = EgressProxyServer(targetValidator: { _, port in port == Int(serverPort) })
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }
        let response = try await sendThroughProxy(port: proxyPort, fragments: [
            "CONNECT 127.0.0.1:\(serverPort) HTTP/1.1\r\nHost: 127.0.0.1:\(serverPort)\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: mock\r\n\r\n"
        ], halfClose: true)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 Connection Established"), response)
        XCTAssertTrue(response.hasSuffix(body), "Reverse stream must drain after client EOF")
    }

    func testBoundaryProxyPrecedesDanglingUserOptionAndFormatsSkipUnproxiedProtocols() {
        let filter = EgressBoundary.proxiedProtocolFilter
        EgressBoundary.$proxyURL.withValue("http://127.0.0.1:4321") {
            // A user option missing its value must not swallow the proxy.
            let args = ["/Library/Siphon/yt-dlp", "-f", "bv*+ba/b", "--add-header", "--", "https://example.com/v"]
            let routed = EgressBoundary.applying(to: args)
            XCTAssertEqual(routed, ["/Library/Siphon/yt-dlp", "--proxy", "http://127.0.0.1:4321",
                                    "-f", "(bv*+ba/b)\(filter)", "--add-header", "--", "https://example.com/v"])
            let twice = EgressBoundary.applying(to: routed)
            XCTAssertEqual(twice.filter { $0 == "--proxy" }.count, 1, "Applying twice keeps one proxy")
            XCTAssertEqual(twice[4], "((bv*+ba/b)\(filter))\(filter)", "A second pass only nests the group")
            XCTAssertEqual(EgressBoundary.restrictingFormatProtocols(["--format=b", "--", "-f"]),
                           ["--format=(b)\(filter)", "--", "-f"])
            // Another option's value that starts with -f is left alone.
            XCTAssertEqual(EgressBoundary.restrictingFormatProtocols(["--postprocessor-args", "-fflags +genpts", "--", "u"]),
                           ["--postprocessor-args", "-fflags +genpts", "--", "u"])
            // Abbreviated proxy options are dropped as well.
            XCTAssertEqual(EgressBoundary.applying(to: ["/x/yt-dlp", "--prox=http://evil:8080", "--prox", "http://evil:1", "--", "u"]),
                           ["/x/yt-dlp", "--proxy", "http://127.0.0.1:4321", "--", "u"])
            // A user `--` is an option's value; the selector after it is still an option.
            XCTAssertEqual(EgressBoundary.restrictingFormatProtocols(["--add-header", "--", "-f", "rtmp-1", "--", "https://example.com/v"]),
                           ["--add-header", "--", "-f", "(rtmp-1)\(filter)", "--", "https://example.com/v"])
            // Text that only ends like the filter is wrapped all the same.
            let spoofed = "rtmp-1/(b)\(filter)"
            XCTAssertEqual(EgressBoundary.restrictingFormatProtocols(["-f", spoofed, "--", "https://example.com/v"])[1], "(\(spoofed))\(filter)")
        }
    }

    func testBoundaryProxyIsAddedOnlyToUnproxiedYtdlpRuns() {
        let ytdlp = ["/Library/Siphon/yt-dlp", "--dump-json", "--", "https://example.com/v"]
        XCTAssertEqual(EgressBoundary.applying(to: ytdlp), ytdlp, "Unbound tasks run unchanged")

        EgressBoundary.$proxyURL.withValue("http://127.0.0.1:4321") {
            XCTAssertEqual(
                EgressBoundary.applying(to: ytdlp),
                ["/Library/Siphon/yt-dlp", "--proxy", "http://127.0.0.1:4321", "--dump-json", "--", "https://example.com/v"]
            )
            let ffmpeg = ["/Library/Siphon/ffmpeg", "-i", "in.mp4", "out.mp4"]
            XCTAssertEqual(EgressBoundary.applying(to: ffmpeg), ffmpeg, "Only yt-dlp talks to the network")
            // Under the boundary no other proxy may choose the route.
            let proxied = ["/Library/Siphon/yt-dlp", "--proxy", "http://127.0.0.1:1", "--proxy=http://evil:8080", "--", "https://example.com/v"]
            XCTAssertEqual(EgressBoundary.applying(to: proxied),
                           ["/Library/Siphon/yt-dlp", "--proxy", "http://127.0.0.1:4321", "--", "https://example.com/v"])
            XCTAssertFalse(EgressBoundary.session === URLSession.shared)
            XCTAssertEqual(EgressBoundary.webKitProxyConfigurations.count, 1)
        }
        XCTAssertTrue(EgressBoundary.session === URLSession.shared)
        XCTAssertTrue(EgressBoundary.webKitProxyConfigurations.isEmpty)
    }

    @MainActor
    func testWebKitStoresNeverShareAProxyAcrossEgressRoutes() {
        let service = YtdlpService()
        let proxyURL = "http://127.0.0.1:4321"
        let proxied = EgressBoundary.$proxyURL.withValue(proxyURL) { service.boyfriendTVWebDataStore }
        // A direct job starting while the boundary job's page is still loading.
        let direct = service.boyfriendTVWebDataStore

        XCTAssertFalse(direct === proxied)
        XCTAssertTrue(direct.proxyConfigurations.isEmpty)
        XCTAssertEqual(proxied.proxyConfigurations.count, 1, "The direct job must not clear the boundary proxy")
        XCTAssertTrue(EgressBoundary.$proxyURL.withValue(proxyURL) { service.boyfriendTVWebDataStore } === proxied)
    }

    func testRunnerAddsBoundaryProxyToResolverYtdlpRuns() async throws {
        // A stand-in yt-dlp that prints its arguments.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("boundary_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("custom-downloader")
        try "#!/bin/sh\necho \"$@\"\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let output = try await EgressBoundary.$proxyURL.withValue("http://127.0.0.1:4321") {
            try await EgressBoundary.$ytdlpExecutablePath.withValue(script.path) {
                try await DefaultYtdlpProcessRunner().runCommand([script.path, "--dump-pages", "--", "https://example.com/v"])
            }
        }
        XCTAssertEqual(output.trimmingCharacters(in: .whitespacesAndNewlines), "--proxy http://127.0.0.1:4321 --dump-pages -- https://example.com/v")
    }

    @MainActor
    func testRemovingProxyArguments() {
        let args = ["--proxy", "http://evil:8080", "--keep-video", "--proxy=http://other:8080"]
        let cleaned = YtdlpService.removingProxyArguments(args)
        XCTAssertEqual(cleaned, ["--keep-video"])
    }

    @MainActor
    func testBoundaryDropsEverySpellingOfNoConfigLocations() {
        // Every prefix the pinned yt-dlp resolves to the option that discards the proxy config.
        let spellings = ["--no-config-locations", "--no-config-location", "--no-config-loc", "--no-config-l",
                         "--no-config-", "--no-config-loc=x"]
        for spelling in spellings {
            XCTAssertEqual(YtdlpService.removingProxyArguments([spelling, "--no-config", "--no-mtime"]),
                           ["--no-config", "--no-mtime"], spelling)
            EgressBoundary.$proxyURL.withValue("http://127.0.0.1:4321") {
                XCTAssertEqual(
                    EgressBoundary.applying(to: ["/x/yt-dlp", "--config-locations", "/tmp/p.conf", spelling, "--no-config", "--", "u"]),
                    ["/x/yt-dlp", "--proxy", "http://127.0.0.1:4321", "--config-locations", "/tmp/p.conf", "--no-config", "--", "u"],
                    spelling)
            }
        }
    }

    func testExternalDownloadTargetPolicyIsAllowedTarget() {
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "127.0.0.1"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "localhost"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "10.0.0.1"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "192.168.1.1"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "169.254.169.254"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "::1"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "::8.8.8.8"), "deprecated IPv4-compatible")
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "fe80::1"))
    }

    func testTranslationPrefixesInheritIPv4Rules() {
        // NAT64 and 6to4 carry the IPv4 address a gateway connects to.
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "64:ff9b::7f00:1"), "NAT64 of 127.0.0.1")
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "64:ff9b::a9fe:a9fe"), "NAT64 of 169.254.169.254")
        XCTAssertTrue(ExternalDownloadTargetPolicy.isAllowedTarget(host: "64:ff9b::808:808"), "NAT64 of 8.8.8.8")
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "64:ff9b:1::808:808"), "Local-use NAT64 maps to private IPv4")
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "2002:c0a8:101::1"), "6to4 of 192.168.1.1")
        XCTAssertTrue(ExternalDownloadTargetPolicy.isAllowedTarget(host: "2002:808:808::1"), "6to4 of 8.8.8.8")
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "2001:0:4136:e378::1"), "Teredo")
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "::ffff:10.0.0.1"))
        XCTAssertTrue(ExternalDownloadTargetPolicy.isAllowedTarget(host: "2606:4700:4700::1111"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "192.0.2.10"))
        XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: "192.0.0.170"))
        XCTAssertTrue(ExternalDownloadTargetPolicy.isAllowedTarget(host: "8.8.8.8"))
    }

    func testSpecialPurposeIPv6RangesAreRejected() {
        for host in [
            "100::1", // discard-only 100::/64
            "100:0:0:1::1", // dummy prefix
            "2001:2::1", // benchmarking 2001:2::/48
            "2001:10::1", // ORCHID
            "3fff::1", "3fff:fff::1", // documentation 3fff::/20
            "5f00::1", // SRv6 SIDs 5f00::/16
            "4000::1", // unallocated, outside 2000::/3
            "ff02::1" // multicast
        ] {
            XCTAssertFalse(ExternalDownloadTargetPolicy.isAllowedTarget(host: host), host)
        }
        XCTAssertTrue(ExternalDownloadTargetPolicy.isAllowedTarget(host: "2001:4860:4860::8888"))
        XCTAssertTrue(ExternalDownloadTargetPolicy.isAllowedTarget(host: "2001:200::1"), "Just past 2001::/23")
    }
}

/// Sends `request` straight to the proxy over a raw socket and returns the
/// whole response, so a test cannot pass unless the proxy itself answers.
private func sendThroughProxy(port: UInt16, _ request: String) async throws -> String {
    try await sendThroughProxy(port: port, fragments: [request])
}

private func sendThroughProxy(port: UInt16, fragments: [String], halfClose: Bool = false) async throws -> String {
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
    defer { connection.cancel() }
    let response = LockedValue(Data())
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
        let resumed = LockedValue(false)
        @Sendable func finish(_ error: Error?) {
            guard resumed.swap(true) == false else { return }
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume(returning: String(decoding: response.get(), as: UTF8.self))
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            finish(NSError(domain: "EgressProxyTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Proxy response timed out"]))
        }
        @Sendable func sendFragment(_ index: Int) {
            guard index < fragments.count else {
                if halfClose {
                    connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                                    completion: .contentProcessed { error in
                        if let error { finish(error) }
                    })
                }
                return
            }
            connection.send(content: Data(fragments[index].utf8), completion: .contentProcessed { error in
                if let error { finish(error) } else { sendFragment(index + 1) }
            })
        }
        @Sendable func receiveAll() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, isComplete, error in
                if let content { response.mutate { $0.append(content) } }
                if isComplete || error != nil {
                    finish(nil)
                } else {
                    receiveAll()
                }
            }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                receiveAll()
                sendFragment(0)
            case .waiting(let error):
                finish(error)
            case .failed(let error):
                // After a half-close, Network.framework can report the finished exchange
                // as .failed(ENETDOWN) before the final receive callbacks; once bytes have
                // arrived, let the pending receive drain and the assertions judge the result.
                if case .posix(.ENETDOWN) = error, !response.get().isEmpty { return }
                finish(error)
            default:
                break
            }
        }
        connection.start(queue: .global())
    }
}

private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func mutate(_ body: (inout T) -> Void) { lock.withLock { body(&value) } }
    func swap(_ newValue: T) -> T {
        lock.withLock {
            let old = value
            value = newValue
            return old
        }
    }
}

private final class MockHTTPServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.marspater.siphon.mock-http")
    private var hits: Int = 0
    private var lastRequest = ""
    private let lock = NSLock()

    var hitCount: Int { lock.withLock { hits } }
    var lastRequestText: String { lock.withLock { lastRequest } }

    func start(waitForEOF: Bool = false, handler: @escaping @Sendable (String) -> (statusCode: Int, headers: [String: String], body: Data)) throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] connection in
            guard let self = self else { return }
            connection.start(queue: self.queue)
            @Sendable func receiveRequest(_ accumulated: Data) {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    var buffer = accumulated
                    if let data { buffer.append(data) }
                    guard error == nil else { connection.cancel(); return }
                    let text = String(decoding: buffer, as: UTF8.self)
                    if waitForEOF {
                        if !complete { receiveRequest(buffer); return }
                    } else {
                        guard let boundary = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                            if complete { connection.cancel() } else { receiveRequest(buffer) }
                            return
                        }
                        let header = String(decoding: buffer[..<boundary.lowerBound], as: UTF8.self)
                        let length = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                            .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                        if buffer.count < boundary.upperBound + length {
                            if complete { connection.cancel() } else { receiveRequest(buffer) }
                            return
                        }
                    }
                    let firstLine = text.components(separatedBy: "\r\n").first ?? ""
                    let parts = firstLine.split(separator: " ")
                    let path = parts.count > 1 ? String(parts[1]) : "/"

                    self.lock.withLock {
                        self.hits += 1
                        self.lastRequest = text
                    }

                    let result = handler(path)
                    var response = "HTTP/1.1 \(result.statusCode) OK\r\nContent-Length: \(result.body.count)\r\nConnection: close\r\n"
                    for (k, v) in result.headers {
                        response += "\(k): \(v)\r\n"
                    }
                    response += "\r\n"
                    var responseData = Data(response.utf8)
                    responseData.append(result.body)
                    connection.send(content: responseData, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
            }
            receiveRequest(Data())
        }
        let semaphore = DispatchSemaphore(value: 0)
        final class PortBox: @unchecked Sendable {
            var value: UInt16 = 0
        }
        let portBox = PortBox()
        l.stateUpdateHandler = { state in
            if case .ready = state {
                portBox.value = l.port?.rawValue ?? 0
                semaphore.signal()
            }
        }
        l.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + 5)
        self.listener = l
        return portBox.value
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

extension EgressProxyTests {
    func testProxyStartStopsPromptlyWhenCancelled() async {
        let server = EgressProxyServer()
        let start = Date()
        let task = Task { try await server.start() }
        task.cancel()
        server.stop()
        do {
            _ = try await task.value
        } catch {
            // CancellationError is expected when cancelled before ready.
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "Cancelling proxy startup should return promptly instead of waiting for the 5 s timeout")
        server.stop()
    }

    func testProxiedProtocolFilterBlocksAdditionalUnproxiedProtocols() {
        let filter = EgressBoundary.proxiedProtocolFilter
        for proto in ["rtmp", "rtsp", "mms", "ftp", "file", "udp", "rtp", "srt", "data"] {
            XCTAssertTrue(filter.contains("[protocol!*=\(proto)]"), "Expected filter to exclude \(proto)")
        }
    }
}
