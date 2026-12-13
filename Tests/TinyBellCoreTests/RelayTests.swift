import XCTest
@testable import TinyBellCore

// A masked client frame, built the way a browser builds it.
private func clientFrame(_ opcode: UInt8, _ payload: [UInt8], fin: Bool = true,
                         key: [UInt8] = [0x37, 0xfa, 0x21, 0x3d]) -> [UInt8] {
    var out: [UInt8] = [(fin ? 0x80 : 0x00) | opcode]
    let n = payload.count
    if n < 126 {
        out.append(0x80 | UInt8(n))
    } else if n <= 0xFFFF {
        out += [0xFE, UInt8(n >> 8), UInt8(n & 0xFF)]
    } else {
        out.append(0xFF)
        for s in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(n) >> UInt64(s)) & 0xFF)) }
    }
    out += key
    for (i, b) in payload.enumerated() { out.append(b ^ key[i & 3]) }
    return out
}

private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

final class RelayAdmissionTests: XCTestCase {
    func testTokenFileIsTrimmedAndBlankIsNil() {
        XCTAssertEqual(RelayRules.parseTokenFile("  ab12cd\n"), "ab12cd")
        XCTAssertNil(RelayRules.parseTokenFile(" \n\t "))
        XCTAssertNil(RelayRules.parseTokenFile(""))
    }

    func testTokenMatchesIsExactAndEmptyDenies() {
        XCTAssertTrue(RelayRules.tokenMatches("abc123", expected: "abc123"))
        XCTAssertFalse(RelayRules.tokenMatches("abc124", expected: "abc123"))
        XCTAssertFalse(RelayRules.tokenMatches("abc12", expected: "abc123"))
        XCTAssertFalse(RelayRules.tokenMatches("abc1234", expected: "abc123"))
        XCTAssertFalse(RelayRules.tokenMatches("", expected: "abc123"))
        XCTAssertFalse(RelayRules.tokenMatches("", expected: ""), "empty expected token must deny everything")
        XCTAssertFalse(RelayRules.tokenMatches("x", expected: ""))
    }

    func testAdmitAcceptsBothRolesInAnyParameterOrder() {
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=child&token=abc123", expectedToken: "abc123"), .accept(.child))
        XCTAssertEqual(RelayRules.admit(target: "/ws?token=abc123&role=parent", expectedToken: "abc123"), .accept(.parent))
        XCTAssertEqual(RelayRules.admit(target: "/ws/?role=parent&token=abc123", expectedToken: "abc123"), .accept(.parent))
    }

    func testAdmitRefusals() {
        let t = "abc123"
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=child&token=wrong", expectedToken: t), .reject(status: 403))
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=child", expectedToken: t), .reject(status: 403))
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=child&token=", expectedToken: t), .reject(status: 403))
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=admin&token=abc123", expectedToken: t), .reject(status: 400))
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=Child&token=abc123", expectedToken: t), .reject(status: 400))
        XCTAssertEqual(RelayRules.admit(target: "/ws?token=abc123", expectedToken: t), .reject(status: 400))
        XCTAssertEqual(RelayRules.admit(target: "/other?role=child&token=abc123", expectedToken: t), .reject(status: 404))
        XCTAssertEqual(RelayRules.admit(target: "/", expectedToken: t), .reject(status: 404))
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=child&token=abc123", expectedToken: ""), .reject(status: 403),
                       "an empty server token must refuse even a matching empty client token")
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=child&token=", expectedToken: ""), .reject(status: 403))
    }

    func testAdmitDecodesPercentEscapes() {
        XCTAssertEqual(RelayRules.admit(target: "/ws?role=child&token=ab%63", expectedToken: "abc"), .accept(.child))
    }

    func testPeerAndPeerFrame() throws {
        XCTAssertEqual(RelayRules.peer(of: .parent), .child)
        XCTAssertEqual(RelayRules.peer(of: .child), .parent)
        XCTAssertEqual(RelayRules.peerFrame(online: true), #"{"peer":{"online":true}}"#)
        XCTAssertEqual(RelayRules.peerFrame(online: false), #"{"peer":{"online":false}}"#)
        let obj = try JSONSerialization.jsonObject(with: Data(RelayRules.peerFrame(online: true).utf8)) as? [String: Any]
        XCTAssertEqual((obj?["peer"] as? [String: Any])?["online"] as? Bool, true)
    }

    func testStaticFileAllowListNeverLeavesTheSevenFiles() {
        XCTAssertEqual(RelayRules.staticFile(forTarget: "/")?.name, "index.html")
        XCTAssertEqual(RelayRules.staticFile(forTarget: "/index.html")?.name, "index.html")
        XCTAssertEqual(RelayRules.staticFile(forTarget: "/app.js")?.contentType, "text/javascript; charset=utf-8")
        XCTAssertEqual(RelayRules.staticFile(forTarget: "/style.css")?.contentType, "text/css; charset=utf-8")
        XCTAssertEqual(RelayRules.staticFile(forTarget: "/app.js?v=2")?.name, "app.js")
        XCTAssertEqual(RelayRules.staticFile(forTarget: "/?x=1")?.name, "index.html")
        for bad in ["/../Package.swift", "/%2e%2e/etc/passwd", "/app.js/", "/APP.JS", "/ws", "/etc/passwd",
                    "//app.js", "/index.html/../app.js", "", "app.js"] {
            XCTAssertNil(RelayRules.staticFile(forTarget: bad), bad)
        }
    }

    func testStaticFileAllowListHasTheControlPageAndInstallFiles() {
        let expected: [(target: String, name: String, type: String)] = [
            ("/control.js", "control.js", "text/javascript; charset=utf-8"),
            ("/manifest.webmanifest", "manifest.webmanifest", "application/manifest+json"),
            ("/icon.png", "icon.png", "image/png"),
            ("/apple-touch-icon.png", "apple-touch-icon.png", "image/png"),
        ]
        for e in expected {
            XCTAssertEqual(RelayRules.staticFile(forTarget: e.target), RelayRules.StaticFile(name: e.name, contentType: e.type), e.target)
            XCTAssertEqual(RelayRules.staticFile(forTarget: e.target + "?v=3")?.name, e.name, "a query string is ignored")
        }
        // Near misses, files a deploy keeps next to the page, and the API prefix never reach the disk.
        for bad in ["/Control.js", "/control.js/", "/manifest.json", "/manifest.webmanifest/", "/icon.PNG", "/icon.png/",
                    "/apple-touch-icon-precomposed.png", "/apple-touch-icon.png/../token", "/token", "/daemon_token",
                    "/relay.log", "/.env", "/phone/app.js", "/api/state", "/api/cmd", "/api/voice", "/api/history",
                    "/api/shot", "/api"] {
            XCTAssertNil(RelayRules.staticFile(forTarget: bad), bad)
        }
    }
}

final class PhoneAPITests: XCTestCase {
    private let relayToken = "relay-secret-1"

    private func decide(_ method: String, _ target: String, headers: [String: String] = [:],
                        token: String? = "relay-secret-1", configured: Bool = true) -> RelayRules.APIDecision {
        var h = headers
        if let token = token { h["x-tinybell-token"] = token }
        let head = RelayRules.HTTPHead(method: method, target: target, version: "HTTP/1.1", headers: h)
        return RelayRules.apiDecision(head, relayToken: relayToken, daemonConfigured: configured)
    }

    private func reject(_ status: Int, _ error: String) -> RelayRules.APIDecision { .reject(status: status, error: error) }

    func testStateAndCommandForwardWithTheirOwnMethod() {
        XCTAssertEqual(decide("GET", "/api/state"), .forward(.state, bodyLength: 0))
        XCTAssertEqual(decide("GET", "/api/state?t=1"), .forward(.state, bodyLength: 0), "a query string is ignored")
        XCTAssertEqual(decide("POST", "/api/cmd", headers: ["content-length": "17"]), .forward(.command, bodyLength: 17))
        XCTAssertEqual(decide("POST", "/api/cmd", headers: ["content-length": "0"]), .forward(.command, bodyLength: 0))
        XCTAssertEqual(RelayRules.APIRoute.state.upstreamPath, "/state")
        XCTAssertEqual(RelayRules.APIRoute.command.upstreamPath, "/cmd")
        XCTAssertEqual(RelayRules.APIRoute.state.method, "GET")
        XCTAssertEqual(RelayRules.APIRoute.command.method, "POST")
    }

    func testBodyCapAndFraming() {
        func post(_ headers: [String: String]) -> RelayRules.APIDecision { decide("POST", "/api/cmd", headers: headers) }
        XCTAssertEqual(RelayRules.maxAPIBodyBytes, 16_384)
        XCTAssertEqual(post(["content-length": "16384"]), .forward(.command, bodyLength: 16_384), "16 KiB exactly is allowed")
        XCTAssertEqual(post(["content-length": "16385"]), reject(413, "too-large"))
        XCTAssertEqual(post(["content-length": "99999999999999999999"]), reject(413, "too-large"), "too many digits for an Int")
        XCTAssertEqual(post([:]), reject(411, "length-required"))
        XCTAssertEqual(post(["transfer-encoding": "chunked"]), reject(411, "length-required"))
        XCTAssertEqual(post(["transfer-encoding": "chunked", "content-length": "5"]), reject(411, "length-required"),
                       "a request with both framings is refused, not guessed at")
        for junk in ["", "abc", "-1", "+5", "5, 5", "0x10", "1.5", " "] {
            XCTAssertEqual(post(["content-length": junk]), reject(400, "bad-request"), "content-length '\(junk)'")
        }
    }

    func testTheRelayTokenIsCheckedBeforeAnythingElse() {
        // Wrong, missing, near-miss, daemon-style and empty tokens on every route, method and unknown path.
        let cases: [(String, String)] = [("GET", "/api/state"), ("POST", "/api/cmd"), ("GET", "/api/cmd"), ("DELETE", "/api/state"),
                                         ("GET", "/api/nothing"), ("GET", "/api"), ("GET", "/api/"),
                                         ("POST", "/api/voice"), ("GET", "/api/voice"), ("GET", "/api/history"),
                                         ("POST", "/api/history"), ("GET", "/api/shot"), ("POST", "/api/shot")]
        for (method, target) in cases {
            for bad in [nil, "", "wrong", "relay-secret-2", "relay-secret", "relay-secret-1 ", "RELAY-SECRET-1"] as [String?] {
                XCTAssertEqual(decide(method, target, token: bad), reject(403, "forbidden"), "\(method) \(target) token=\(bad ?? "nil")")
            }
            XCTAssertEqual(decide(method, target, token: "wrong", configured: false), reject(403, "forbidden"),
                           "the answer for a stranger does not depend on the daemon setup")
        }
    }

    func testAnEmptyRelayTokenDeniesEverything() {
        let head = RelayRules.HTTPHead(method: "GET", target: "/api/state", version: "HTTP/1.1", headers: ["x-tinybell-token": ""])
        XCTAssertEqual(RelayRules.apiDecision(head, relayToken: "", daemonConfigured: true), reject(403, "forbidden"))
        let none = RelayRules.HTTPHead(method: "GET", target: "/api/state", version: "HTTP/1.1", headers: [:])
        XCTAssertEqual(RelayRules.apiDecision(none, relayToken: "", daemonConfigured: true), reject(403, "forbidden"))
    }

    func testNoDaemonConfiguredAnswers503AfterTheTokenCheck() {
        XCTAssertEqual(decide("GET", "/api/state", configured: false), reject(503, "not-configured"))
        XCTAssertEqual(decide("POST", "/api/cmd", headers: ["content-length": "2"], configured: false), reject(503, "not-configured"))
        XCTAssertEqual(decide("GET", "/api/nothing", configured: false), reject(503, "not-configured"))
        XCTAssertEqual(decide("POST", "/api/voice", headers: ["content-length": "9"], configured: false), reject(503, "not-configured"))
        XCTAssertEqual(decide("GET", "/api/history", configured: false), reject(503, "not-configured"))
        XCTAssertEqual(decide("GET", "/api/shot", configured: false), reject(503, "not-configured"))
    }

    func testUnknownPathsAndWrongMethods() {
        for target in ["/api", "/api/", "/api/other", "/api/state/", "/api/cmd/x", "/api//state", "/api/%73tate"] {
            XCTAssertEqual(decide("GET", target), reject(404, "not-found"), target)
        }
        XCTAssertEqual(decide("POST", "/api/state", headers: ["content-length": "0"]), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("GET", "/api/cmd"), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("HEAD", "/api/state"), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("DELETE", "/api/cmd"), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("OPTIONS", "/api/cmd"), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("get", "/api/state"), reject(405, "method-not-allowed"), "methods are case-sensitive")
        // The three v2 routes: GET /api/voice, POST /api/history and POST /api/shot are the wrong way round.
        XCTAssertEqual(decide("GET", "/api/voice"), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("POST", "/api/history", headers: ["content-length": "0"]), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("POST", "/api/shot", headers: ["content-length": "0"]), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("PUT", "/api/voice", headers: ["content-length": "5"]), reject(405, "method-not-allowed"))
        XCTAssertEqual(decide("HEAD", "/api/shot"), reject(405, "method-not-allowed"))
        for target in ["/api/voice/", "/api/history/", "/api/shot/", "/api/Voice", "/api/shot.jpg", "/api/voice%2Fx"] {
            XCTAssertEqual(decide("GET", target), reject(404, "not-found"), target)
        }
    }

    func testOnlyThePrefixApiSlashBelongsToTheApi() {
        for target in ["/", "/index.html", "/app.js", "/ws", "/apix", "/api.js", "/API/state", "/x/api/state", "", "api/state"] {
            XCTAssertEqual(decide("GET", target, token: nil), .notAPI, target)
        }
    }

    func testErrorBodiesAreJSONObjects() throws {
        XCTAssertEqual(String(decoding: RelayRules.apiErrorBody("mac-offline"), as: UTF8.self), #"{"error":"mac-offline"}"#)
        for code in ["forbidden", "not-configured", "not-found", "method-not-allowed", "length-required", "too-large", "bad-request"] {
            let obj = try JSONSerialization.jsonObject(with: Data(RelayRules.apiErrorBody(code))) as? [String: String]
            XCTAssertEqual(obj?["error"], code)
        }
    }

    func testTheDaemonsAnswerAlwaysReachesThePhoneAsJSON() throws {
        let state = Array(#"{"online":true,"battery":-1,"locked":false,"internetBlocked":false}"#.utf8)
        XCTAssertEqual(RelayRules.apiBody(forUpstreamStatus: 200, body: state), state, "a daemon body goes through unchanged")
        let odd = Array(#"{"note":"Привіт"}"#.utf8) + [0x0A]
        XCTAssertEqual(RelayRules.apiBody(forUpstreamStatus: 200, body: odd), odd)
        // The daemon's 400, 403 and 404 have no body; the phone still gets something `response.json()` accepts.
        for status in [400, 403, 404, 500] {
            let body = RelayRules.apiBody(forUpstreamStatus: status, body: [])
            let obj = try JSONSerialization.jsonObject(with: Data(body)) as? [String: String]
            XCTAssertEqual(obj?["error"], "upstream-\(status)")
        }
        XCTAssertEqual(RelayRules.apiBody(forUpstreamStatus: 200, body: []), Array("{}".utf8))
        XCTAssertEqual(RelayRules.apiBody(forUpstreamStatus: 204, body: []), [], "204 and 304 never carry a body")
        XCTAssertEqual(RelayRules.apiBody(forUpstreamStatus: 304, body: []), [])
        XCTAssertEqual(RelayRules.apiBody(forUpstreamStatus: 302, body: []), Array("{}".utf8))
    }

    func testDaemonBaseAcceptsAnOriginOnly() {
        XCTAssertEqual(RelayRules.daemonBase(from: "http://family-mac.local:8790")?.absoluteString,
                       "http://family-mac.local:8790")
        XCTAssertEqual(RelayRules.daemonBase(from: "  http://192.168.1.50:8790/\n")?.absoluteString, "http://192.168.1.50:8790")
        XCTAssertEqual(RelayRules.daemonBase(from: "HTTP://Host.local")?.absoluteString, "http://Host.local")
        XCTAssertEqual(RelayRules.daemonBase(from: "https://mac.example:8443")?.absoluteString, "https://mac.example:8443")
        for bad in ["", "   ", "family-mac.local:8790", "ftp://host:8790", "file:///tmp/x", "http://", "http:///x",
                    "http://user:pw@host:8790", "http://user@host:8790", "http://host:8790/state", "http://host:8790/x/",
                    "http://host:8790?a=1", "http://host:8790#frag", "ws://host:8790", "javascript:alert(1)"] {
            XCTAssertNil(RelayRules.daemonBase(from: bad), bad)
        }
    }

    func testUpstreamURLJoinsBaseAndRoute() throws {
        let base = try XCTUnwrap(RelayRules.daemonBase(from: "http://family-mac.local:8790/"))
        XCTAssertEqual(RelayRules.upstreamURL(base: base, route: .state)?.absoluteString, "http://family-mac.local:8790/state")
        XCTAssertEqual(RelayRules.upstreamURL(base: base, route: .command)?.absoluteString, "http://family-mac.local:8790/cmd")
        let slash = try XCTUnwrap(URL(string: "http://127.0.0.1:9/"))
        XCTAssertEqual(RelayRules.upstreamURL(base: slash, route: .state)?.absoluteString, "http://127.0.0.1:9/state")
    }

    func testLogFieldsCannotBreakALogLine() {
        XCTAssertEqual(RelayRules.pathOnly("/api/state?token=abc"), "/api/state")
        XCTAssertEqual(RelayRules.printable(RelayRules.pathOnly("/api/state?token=abc"), limit: 64), "/api/state",
                       "the query string, where a token could sit, never reaches the log")
        XCTAssertEqual(RelayRules.printable("/api/\u{1B}[31mx\r\ny z", limit: 64), "/api/?[31mx??y?z")
        XCTAssertEqual(RelayRules.printable("GET", limit: 8), "GET")
        XCTAssertEqual(RelayRules.printable("ABCDEFGHIJKL", limit: 8), "ABCDEFGH")
        XCTAssertEqual(RelayRules.printable(String(repeating: "a", count: 500), limit: 64).count, 64)
        XCTAssertEqual(RelayRules.printable("", limit: 64), "")
    }

    func testReasonPhrasesForTheStatusesTheApiSends() {
        let expected = [200: "OK", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 411: "Length Required",
                        413: "Payload Too Large", 400: "Bad Request", 502: "Bad Gateway", 503: "Service Unavailable"]
        for (status, phrase) in expected { XCTAssertEqual(RelayRules.reasonPhrase(status), phrase, "\(status)") }
        XCTAssertEqual(RelayRules.reasonPhrase(999), "Error")
    }
}

final class RelayHandshakeTests: XCTestCase {
    private func request(_ lines: [String]) -> [UInt8] { Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8) }
    private let goodKey = "dGhlIHNhbXBsZSBub25jZQ=="

    func testHeadEnd() {
        XCTAssertNil(RelayRules.headEnd(in: Array("GET / HTTP/1.1\r\nHost: x\r\n".utf8)))
        XCTAssertNil(RelayRules.headEnd(in: []))
        let bytes = Array("GET / HTTP/1.1\r\n\r\nEXTRA".utf8)
        XCTAssertEqual(RelayRules.headEnd(in: bytes), 18)
    }

    func testParseHeadKeepsQueryAndJoinsRepeatedHeaders() throws {
        let head = try XCTUnwrap(RelayRules.parseHead(request([
            "GET /ws?role=child&token=ab12 HTTP/1.1", "Host: h", "Connection: keep-alive", "connection: Upgrade", "X-Odd:  spaced  ",
        ])))
        XCTAssertEqual(head.method, "GET")
        XCTAssertEqual(head.target, "/ws?role=child&token=ab12")   // the query survives, unlike parseHTTPRequest
        XCTAssertEqual(head.version, "HTTP/1.1")
        XCTAssertEqual(head.headers["connection"], "keep-alive, Upgrade")
        XCTAssertEqual(head.headers["x-odd"], "spaced")
        XCTAssertNil(RelayRules.parseHead(Array("NONSENSE\r\n\r\n".utf8)))
        XCTAssertNil(RelayRules.parseHead(Array("GET / SPDY/3\r\n\r\n".utf8)))
    }

    func testUpgradeKeyAcceptsBrowserAndFirefoxStyleHeaders() throws {
        let safari = try XCTUnwrap(RelayRules.parseHead(request([
            "GET /ws?role=parent&token=t HTTP/1.1", "Host: h", "Upgrade: websocket", "Connection: Upgrade",
            "Sec-WebSocket-Key: \(goodKey)", "Sec-WebSocket-Version: 13",
        ])))
        XCTAssertEqual(RelayRules.upgradeKey(safari), goodKey)
        let firefox = try XCTUnwrap(RelayRules.parseHead(request([
            "GET /ws HTTP/1.1", "Upgrade: WebSocket", "Connection: keep-alive, Upgrade",
            "Sec-WebSocket-Key: \(goodKey)", "Sec-WebSocket-Version: 13",
        ])))
        XCTAssertEqual(RelayRules.upgradeKey(firefox), goodKey)
    }

    func testUpgradeKeyRefusesBrokenRequests() throws {
        func head(_ extra: [String]) throws -> RelayRules.HTTPHead {
            try XCTUnwrap(RelayRules.parseHead(request(["GET /ws HTTP/1.1", "Host: h"] + extra)))
        }
        let ok = ["Upgrade: websocket", "Connection: Upgrade", "Sec-WebSocket-Key: \(goodKey)", "Sec-WebSocket-Version: 13"]
        XCTAssertNotNil(RelayRules.upgradeKey(try head(ok)))
        XCTAssertNil(RelayRules.upgradeKey(try head(Array(ok.dropFirst()))))                    // no Upgrade
        XCTAssertNil(RelayRules.upgradeKey(try head([ok[0], ok[2], ok[3]])))                    // no Connection
        XCTAssertNil(RelayRules.upgradeKey(try head([ok[0], ok[1], ok[2], "Sec-WebSocket-Version: 8"])))
        XCTAssertNil(RelayRules.upgradeKey(try head([ok[0], ok[1], "Sec-WebSocket-Key: c2hvcnQ=", ok[3]])))  // key is not 16 bytes
        XCTAssertNil(RelayRules.upgradeKey(try head([ok[0], ok[1], ok[3]])))                    // no key
        let post = try XCTUnwrap(RelayRules.parseHead(request(["POST /ws HTTP/1.1"] + ok)))
        XCTAssertNil(RelayRules.upgradeKey(post))
        let old = try XCTUnwrap(RelayRules.parseHead(request(["GET /ws HTTP/1.0"] + ok)))
        XCTAssertNil(RelayRules.upgradeKey(old))
    }

    func testAcceptKeyMatchesRFC6455Example() {
        XCTAssertEqual(RelayRules.acceptKey(forClientKey: goodKey), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testSHA1KnownVectors() {
        XCTAssertEqual(hex(RelayRules.sha1([])), "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        XCTAssertEqual(hex(RelayRules.sha1(Array("abc".utf8))), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(hex(RelayRules.sha1(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))),
                       "84983e441c3bd26ebaae4aa1f95129e5e54670f1")
        // 55, 56 and 64 bytes straddle the padding boundary.
        XCTAssertEqual(hex(RelayRules.sha1([UInt8](repeating: 0x61, count: 55))), "c1c8bbdc22796e28c0e15163d20899b65621d65a")
        XCTAssertEqual(hex(RelayRules.sha1([UInt8](repeating: 0x61, count: 56))), "c2db330f6083854c99d4b5bfb6e8f29f201be699")
        XCTAssertEqual(hex(RelayRules.sha1([UInt8](repeating: 0x61, count: 64))), "0098ba824b5c16427bd7a1122a5a442a25ec644d")
    }

    func testResponses() {
        let ok = String(decoding: RelayRules.handshakeResponse(forClientKey: goodKey), as: UTF8.self)
        XCTAssertEqual(ok, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n\r\n")
        let no = String(decoding: RelayRules.refusal(status: 403), as: UTF8.self)
        XCTAssertEqual(no, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        XCTAssertFalse(no.contains("101"), "a refusal must never look like a switch")
    }
}

private final class Conn {}

final class RelaySlotsTests: XCTestCase {
    func testNewConnectionReplacesOldAndStaleDetachChangesNothing() {
        var slots = RelaySlots<Conn>()
        let a = Conn(), b = Conn(), p = Conn()
        XCTAssertNil(slots.attach(a, as: .child))
        XCTAssertNil(slots.attach(p, as: .parent))
        XCTAssertTrue(slots.current(.child) === a)
        XCTAssertTrue(slots.attach(b, as: .child) === a, "the replaced connection is handed back for closing")
        XCTAssertTrue(slots.current(.child) === b)
        XCTAssertFalse(slots.detach(a, from: .child), "a late goodbye from the replaced connection is not an offline event")
        XCTAssertTrue(slots.current(.child) === b)
        XCTAssertTrue(slots.current(.parent) === p, "the other seat is untouched")
        XCTAssertTrue(slots.detach(b, from: .child))
        XCTAssertNil(slots.current(.child))
        XCTAssertFalse(slots.detach(b, from: .child), "second detach is a no-op")
    }

    func testAttachingTheSameConnectionTwiceReplacesNothing() {
        var slots = RelaySlots<Conn>()
        let a = Conn()
        slots.attach(a, as: .parent)
        XCTAssertNil(slots.attach(a, as: .parent))
        XCTAssertTrue(slots.current(.parent) === a)
    }
}

final class WebSocketFramingTests: XCTestCase {
    func testEncodeLengthForms() {
        XCTAssertEqual(WebSocketWire.encode(opcode: WebSocketWire.text, payload: Array("Hello".utf8)),
                       [0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f])                       // RFC 6455 section 5.7
        let b256 = WebSocketWire.encode(opcode: WebSocketWire.binary, payload: [UInt8](repeating: 7, count: 256))
        XCTAssertEqual(Array(b256.prefix(4)), [0x82, 0x7E, 0x01, 0x00])
        XCTAssertEqual(b256.count, 4 + 256)
        let b64k = WebSocketWire.encode(opcode: WebSocketWire.binary, payload: [UInt8](repeating: 7, count: 65_536))
        XCTAssertEqual(Array(b64k.prefix(10)), [0x82, 0x7F, 0, 0, 0, 0, 0, 1, 0, 0])
        XCTAssertEqual(WebSocketWire.encode(opcode: WebSocketWire.ping, payload: []), [0x89, 0x00])
        XCTAssertEqual(WebSocketWire.closeFrame(code: 1000), [0x88, 0x02, 0x03, 0xE8])
        XCTAssertEqual(WebSocketWire.closeFrame(code: 4001, reason: "replaced"),
                       [0x88, 0x0A, 0x0F, 0xA1] + Array("replaced".utf8))
    }

    func testDecodesTheRFCMaskedHello() {
        var r = WebSocketReader()
        let events = r.feed([0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58])
        XCTAssertEqual(events, [.text(Array("Hello".utf8))])
    }

    func testByteByByteDeliveryYieldsOneEventAtTheEnd() {
        let frame = clientFrame(WebSocketWire.binary, (0..<200).map { UInt8($0) })
        var r = WebSocketReader()
        var events: [WebSocketEvent] = []
        for (i, byte) in frame.enumerated() {
            let got = r.feed([byte])
            if i < frame.count - 1 { XCTAssertTrue(got.isEmpty, "early event at byte \(i)") }
            events += got
        }
        XCTAssertEqual(events, [.binary((0..<200).map { UInt8($0) })])
    }

    func testTwoFramesInOneReadAndLeftoverStaysBuffered() {
        var r = WebSocketReader()
        let a = clientFrame(WebSocketWire.text, Array("{\"accept\":{}}".utf8))
        let b = clientFrame(WebSocketWire.binary, [1, 2, 3])
        let c = clientFrame(WebSocketWire.binary, [9, 9])
        XCTAssertEqual(r.feed(a + b + Array(c.prefix(3))), [.text(Array("{\"accept\":{}}".utf8)), .binary([1, 2, 3])])
        XCTAssertEqual(r.feed(Array(c.dropFirst(3))), [.binary([9, 9])])
    }

    func testBinaryPayloadSurvivesEveryLengthForm() {
        for n in [0, 1, 125, 126, 127, 960, 65_535, 65_536, 70_000] {
            let payload = (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 5) }
            var r = WebSocketReader()
            XCTAssertEqual(r.feed(clientFrame(WebSocketWire.binary, payload, key: [1, 2, 3, 4])), [.binary(payload)], "n=\(n)")
        }
    }

    func testFragmentsAreJoinedAndControlFramesMayInterleave() {
        var r = WebSocketReader()
        let events = r.feed(
            clientFrame(WebSocketWire.text, Array("Hel".utf8), fin: false)
            + clientFrame(WebSocketWire.ping, [1])
            + clientFrame(WebSocketWire.cont, Array("lo".utf8), fin: true))
        XCTAssertEqual(events, [.ping([1]), .text(Array("Hello".utf8))])
    }

    func testPingPongAndClose() {
        var r = WebSocketReader()
        XCTAssertEqual(r.feed(clientFrame(WebSocketWire.ping, [])), [.ping([])])
        XCTAssertEqual(r.feed(clientFrame(WebSocketWire.pong, [5])), [.pong([5])])
        XCTAssertEqual(r.feed(clientFrame(WebSocketWire.close, [0x03, 0xE8])), [.close])
        XCTAssertEqual(r.feed(clientFrame(WebSocketWire.close, [])), [.close])
    }

    func testProtocolViolations() {
        func firstEvent(_ bytes: [UInt8], max: Int = 1024) -> WebSocketEvent? {
            var r = WebSocketReader(maxMessage: max)
            return r.feed(bytes).first
        }
        XCTAssertEqual(firstEvent([0x81, 0x01, 0x41]), .failure(code: 1002), "unmasked client frame")
        XCTAssertEqual(firstEvent([0xC1, 0x80, 0, 0, 0, 0]), .failure(code: 1002), "RSV1 set")
        XCTAssertEqual(firstEvent([0x83, 0x80, 0, 0, 0, 0]), .failure(code: 1002), "reserved data opcode")
        XCTAssertEqual(firstEvent([0x8B, 0x80, 0, 0, 0, 0]), .failure(code: 1002), "reserved control opcode")
        XCTAssertEqual(firstEvent(clientFrame(WebSocketWire.ping, [], fin: false)), .failure(code: 1002), "fragmented control")
        XCTAssertEqual(firstEvent(clientFrame(WebSocketWire.ping, [UInt8](repeating: 0, count: 126))), .failure(code: 1002), "long control")
        XCTAssertEqual(firstEvent(clientFrame(WebSocketWire.close, [0x03])), .failure(code: 1002), "one-byte close")
        XCTAssertEqual(firstEvent(clientFrame(WebSocketWire.cont, [1])), .failure(code: 1002), "continuation with nothing to continue")
        XCTAssertEqual(firstEvent(clientFrame(WebSocketWire.binary, [UInt8](repeating: 0, count: 2000))), .failure(code: 1009))
        // The size is rejected from the header alone; the payload need not arrive.
        XCTAssertEqual(firstEvent([0x82, 0xFF, 0x00, 0x00, 0x00, 0x00, 0x7F, 0xFF, 0xFF, 0xFF]), .failure(code: 1009))
        XCTAssertEqual(firstEvent([0x82, 0xFF, 0x80, 0, 0, 0, 0, 0, 0, 0]), .failure(code: 1002), "top bit of 64-bit length")
        XCTAssertEqual(firstEvent(clientFrame(WebSocketWire.text, [0xFF, 0xFE, 0xFD])), .failure(code: 1007), "invalid UTF-8")
    }

    func testNewMessageInsideAFragmentedOneFailsAndReaderStaysDead() {
        var r = WebSocketReader()
        let events = r.feed(clientFrame(WebSocketWire.binary, [1], fin: false) + clientFrame(WebSocketWire.binary, [2]))
        XCTAssertEqual(events, [.failure(code: 1002)])
        XCTAssertEqual(r.feed(clientFrame(WebSocketWire.text, Array("x".utf8))), [], "nothing is read after a failure")
    }

    func testFragmentedMessageOverTheLimitFails() {
        var r = WebSocketReader(maxMessage: 10)
        let events = r.feed(clientFrame(WebSocketWire.binary, [UInt8](repeating: 1, count: 6), fin: false)
            + clientFrame(WebSocketWire.cont, [UInt8](repeating: 1, count: 6), fin: true))
        XCTAssertEqual(events, [.failure(code: 1009)])
    }

    func testRelayedFrameRoundTrip() {
        // What the relay does: decode a client frame, re-encode the payload unchanged for the other side.
        let audio = (0..<960).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        var r = WebSocketReader()
        guard case .binary(let got)? = r.feed(clientFrame(WebSocketWire.binary, audio)).first else { return XCTFail("no binary event") }
        let out = WebSocketWire.encode(opcode: WebSocketWire.binary, payload: got)
        XCTAssertEqual(Array(out.prefix(4)), [0x82, 0x7E, 0x03, 0xC0])
        XCTAssertEqual(Array(out.dropFirst(4)), audio)
    }
}

// MARK: - v2 routes: voice note, history, screenshot

final class PhoneAPIV2Tests: XCTestCase {
    private func decide(_ method: String, _ target: String, headers: [String: String] = [:],
                        token: String? = "relay-secret-1", configured: Bool = true) -> RelayRules.APIDecision {
        var h = headers
        if let token = token { h["x-tinybell-token"] = token }
        let head = RelayRules.HTTPHead(method: method, target: target, version: "HTTP/1.1", headers: h)
        return RelayRules.apiDecision(head, relayToken: "relay-secret-1", daemonConfigured: configured)
    }

    private func reject(_ status: Int, _ error: String) -> RelayRules.APIDecision { .reject(status: status, error: error) }

    func testAllRoutesHaveTheirMethodAndUpstreamPath() {
        let table: [(RelayRules.APIRoute, String, String, String)] = [
            (.state, "/api/state", "GET", "/state"),
            (.command, "/api/cmd", "POST", "/cmd"),
            (.voice, "/api/voice", "POST", "/voice"),
            (.history, "/api/history", "GET", "/history"),
            (.shot, "/api/shot", "GET", "/shot"),
            (.family, "/api/family", "GET", "/family"),
            (.familyCommand, "/api/family/cmd", "POST", "/family/cmd"),
            (.routine, "/api/routine", "GET", "/routine"),
            (.routineCommand, "/api/routine/cmd", "POST", "/routine/cmd"),
            (.study, "/api/assignment", "GET", "/assignment"),
            (.studyCommand, "/api/assignment/cmd", "POST", "/assignment/cmd"),
        ]
        XCTAssertEqual(RelayRules.APIRoute.allCases.count, table.count, "a new route needs a row here and its tests")
        for (route, path, method, upstream) in table {
            XCTAssertEqual(RelayRules.APIRoute(path: path), route, path)
            XCTAssertEqual(route.method, method, path)
            XCTAssertEqual(route.upstreamPath, upstream, path)
            XCTAssertEqual(route.hasBody, method == "POST", path)
        }
        for bad in ["", "/api", "/api/", "/api/other", "/api/voice/", "/api/Voice", "/api/shot?x=1", "/state", "api/shot"] {
            XCTAssertNil(RelayRules.APIRoute(path: bad), bad)
        }
    }

    func testVoiceForwardsWithItsLengthUpToTwoMiB() {
        XCTAssertEqual(RelayRules.maxVoiceBodyBytes, 2 * 1024 * 1024)
        func post(_ length: String, _ extra: [String: String] = [:]) -> RelayRules.APIDecision {
            decide("POST", "/api/voice", headers: ["content-length": length].merging(extra) { $1 })
        }
        XCTAssertEqual(post("52113"), .forward(.voice, bodyLength: 52_113))
        XCTAssertEqual(post("0"), .forward(.voice, bodyLength: 0), "an empty note is the daemon's to refuse")
        XCTAssertEqual(post("2097152"), .forward(.voice, bodyLength: 2_097_152), "2 MiB exactly is allowed")
        XCTAssertEqual(post("2097153"), reject(413, "too-large"))
        XCTAssertEqual(post("99999999999999999999"), reject(413, "too-large"), "too many digits for an Int")
        // The same framing rules as a command: the length is mandatory, plain digits, and no chunking.
        XCTAssertEqual(decide("POST", "/api/voice"), reject(411, "length-required"))
        XCTAssertEqual(post("1000", ["transfer-encoding": "chunked"]), reject(411, "length-required"))
        for junk in ["", "abc", "-1", "+5", "5, 5", "0x10", "1.5", " "] {
            XCTAssertEqual(post(junk), reject(400, "bad-request"), "content-length '\(junk)'")
        }
        XCTAssertEqual(post("52113", ["content-type": "audio/mp4"]), .forward(.voice, bodyLength: 52_113),
                       "the content type does not change the decision; the relay passes it on")
    }

    func testOnlyVoiceHasTheLargeCap() {
        // A command keeps 16 KiB, and a body of voice size is refused on /api/cmd.
        XCTAssertEqual(RelayRules.maxAPIBodyBytes, 16_384)
        XCTAssertEqual(decide("POST", "/api/cmd", headers: ["content-length": "16384"]), .forward(.command, bodyLength: 16_384))
        for length in ["16385", "20000", "52113", "2097152"] {
            XCTAssertEqual(decide("POST", "/api/cmd", headers: ["content-length": length]), reject(413, "too-large"), length)
        }
        XCTAssertEqual(RelayRules.APIRoute.command.maxBodyBytes, 16_384)
        XCTAssertEqual(RelayRules.APIRoute.voice.maxBodyBytes, 2_097_152)
        for route in [RelayRules.APIRoute.state, .history, .shot] { XCTAssertEqual(route.maxBodyBytes, 0, "\(route)") }
    }

    func testHistoryAndShotAreBodylessGetsEvenIfTheClientSendsALength() {
        XCTAssertEqual(decide("GET", "/api/history"), .forward(.history, bodyLength: 0))
        XCTAssertEqual(decide("GET", "/api/history?days=3"), .forward(.history, bodyLength: 0), "a query string is ignored")
        XCTAssertEqual(decide("GET", "/api/shot"), .forward(.shot, bodyLength: 0))
        XCTAssertEqual(decide("GET", "/api/shot?t=17000"), .forward(.shot, bodyLength: 0), "the phone may add ?t= to dodge its cache")
        XCTAssertEqual(decide("GET", "/api/shot", headers: ["content-length": "999999"]), .forward(.shot, bodyLength: 0))
    }

    func testTheNewRoutesNeedTheRelayTokenBeforeAnythingElse() {
        let cases: [(String, String, [String: String])] = [
            ("POST", "/api/voice", ["content-length": "99999999"]), ("POST", "/api/voice", [:]),
            ("GET", "/api/history", [:]), ("GET", "/api/shot", [:]),
        ]
        for (method, target, headers) in cases {
            for bad in [nil, "", "wrong", "relay-secret-2", "relay-secret-1 ", "RELAY-SECRET-1"] as [String?] {
                XCTAssertEqual(decide(method, target, headers: headers, token: bad), reject(403, "forbidden"),
                               "\(method) \(target) token=\(bad ?? "nil"): a stranger learns neither the cap nor the framing")
            }
        }
    }

    func testTimeLimitsFollowTheWeightOfTheCall() {
        XCTAssertEqual(RelayRules.quickUpstreamSeconds, 4)
        XCTAssertEqual(RelayRules.slowUpstreamSeconds, 10)
        XCTAssertEqual(RelayRules.APIRoute.state.upstreamSeconds, 4)
        XCTAssertEqual(RelayRules.APIRoute.command.upstreamSeconds, 4)
        for route in [RelayRules.APIRoute.voice, .history, .shot] { XCTAssertEqual(route.upstreamSeconds, 10, "\(route)") }
    }

    func testAScreenshotLeavesAsJPEGAndEverythingElseAsJSON() {
        let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0xFF, 0xD9]
        let shot = RelayRules.apiAnswer(route: .shot, upstreamStatus: 200, body: jpeg)
        XCTAssertEqual(shot.contentType, "image/jpeg")
        XCTAssertEqual(shot.body, jpeg, "the bytes pass through untouched")
        // A failed screenshot is a JSON error, so the phone never shows an error text as a picture.
        for status in [403, 404, 500] {
            let failed = RelayRules.apiAnswer(route: .shot, upstreamStatus: status, body: [])
            XCTAssertEqual(failed.contentType, "application/json")
            XCTAssertEqual(String(decoding: failed.body, as: UTF8.self), #"{"error":"upstream-\#(status)"}"#)
        }
        XCTAssertEqual(RelayRules.apiAnswer(route: .shot, upstreamStatus: 404, body: Array("no shot".utf8)).contentType, "application/json")
        XCTAssertEqual(RelayRules.apiAnswer(route: .shot, upstreamStatus: 200, body: []).contentType, "application/json",
                       "a 200 with no bytes is not a picture")
        // Only the screenshot route is ever sent out as an image.
        for route in [RelayRules.APIRoute.state, .command, .voice, .history] {
            XCTAssertEqual(RelayRules.apiAnswer(route: route, upstreamStatus: 200, body: jpeg).contentType, "application/json", "\(route)")
        }
        let history = Array(#"[{"url":"https://example.com","title":"Привіт","visitedAt":1761940000.5,"browser":"chrome"}]"#.utf8)
        let answer = RelayRules.apiAnswer(route: .history, upstreamStatus: 200, body: history)
        XCTAssertEqual(answer, RelayRules.APIAnswer(contentType: "application/json", body: history))
        XCTAssertEqual(RelayRules.apiAnswer(route: .voice, upstreamStatus: 200, body: []).body, Array("{}".utf8))
    }

    func testTheVoiceNoteKeepsAPlainContentTypeAndNothingElseDoes() {
        func type(_ value: String?) -> String? { RelayRules.upstreamContentType(route: .voice, phoneValue: value) }
        XCTAssertEqual(type("audio/mp4"), "audio/mp4")
        XCTAssertEqual(type("audio/webm;codecs=opus"), "audio/webm;codecs=opus")
        XCTAssertEqual(type("audio/mp4; codecs=\"mp4a.40.2\""), "audio/mp4; codecs=\"mp4a.40.2\"")
        XCTAssertEqual(type("  audio/x-m4a  "), "audio/x-m4a")
        // Missing or odd values (no slash, two slashes, a stray LF or CR, non-ASCII, too long) become the contract's type.
        for odd in [nil, "", "audio", "audio/", "/mp4", "audio/mp4/extra", "audio mp4/x", "text/html\nX-Evil: 1",
                    "audio/mp4\r\nX-Evil: 1", "аудіо/mp4", "audio/mp4\u{0}", String(repeating: "a", count: 200) + "/x"] as [String?] {
            XCTAssertEqual(type(odd), "audio/mp4", odd.map { RelayRules.printable($0, limit: 30) } ?? "nil")
        }
        XCTAssertEqual(RelayRules.upstreamContentType(route: .command, phoneValue: "text/plain"), "application/json")
        XCTAssertEqual(RelayRules.upstreamContentType(route: .command, phoneValue: nil), "application/json")
        for route in [RelayRules.APIRoute.state, .history, .shot] {
            XCTAssertNil(RelayRules.upstreamContentType(route: route, phoneValue: "audio/mp4"), "\(route)")
        }
    }
}

// MARK: - Telegram notifier rules

private typealias Glimpse = RelayRules.StateGlimpse

private func glimpse(ask: (Int, Double)? = nil, reply: (String, Double)? = nil, shutdown: Double? = nil) -> Glimpse {
    Glimpse(ask: ask.map { Glimpse.AskSnap(minutes: $0.0, at: $0.1) },
            reply: reply.map { Glimpse.ReplySnap(text: $0.0, at: $0.1) },
            shutdownAt: shutdown)
}

private func lines(_ notices: [RelayRules.Notice]) -> [String] { notices.map { $0.line } }
private func kinds(_ notices: [RelayRules.Notice]) -> [RelayRules.Notice.Kind] { notices.map { $0.kind } }

final class StateGlimpseTests: XCTestCase {
    private func parse(_ json: String) -> Glimpse? { Glimpse.parse(Array(json.utf8)) }

    func testItReadsWhatTheDaemonReallyEncodes() throws {
        var state = DeviceState(online: true, battery: 80)
        state.ask = TimeAsk(minutes: 15, at: 1_761_940_000.5)
        state.lastReply = Reply(text: "Іду", at: 1_761_940_100.25)
        state.shutdownAt = 1_761_941_000
        state.tasks = [TaskItem(text: "Вода"), TaskItem(text: "Зарядка", done: true)]
        state.usage = ["Safari": 120]
        let body = [UInt8](try JSONEncoder().encode(state))
        XCTAssertEqual(Glimpse.parse(body), glimpse(ask: (15, 1_761_940_000.5), reply: ("Іду", 1_761_940_100.25), shutdown: 1_761_941_000))
        // A state with none of the three fields (the daemon of v1, or a quiet moment) is a valid, empty glimpse.
        let quiet = [UInt8](try JSONEncoder().encode(DeviceState(online: true, battery: -1)))
        XCTAssertEqual(Glimpse.parse(quiet), Glimpse())
    }

    func testMissingNullAndMistypedFieldsReadAsAbsent() {
        XCTAssertEqual(parse("{}"), Glimpse())
        XCTAssertEqual(parse(#"{"ask":null,"lastReply":null,"shutdownAt":null}"#), Glimpse())
        XCTAssertEqual(parse(#"{"ask":{"minutes":"15","at":1}}"#), Glimpse(), "minutes must be a number")
        XCTAssertEqual(parse(#"{"ask":{"minutes":15}}"#), Glimpse(), "an ask without its time stamp cannot be told from the last one")
        XCTAssertEqual(parse(#"{"ask":{"minutes":15.5,"at":1}}"#), Glimpse(), "minutes must be a whole number")
        XCTAssertEqual(parse(#"{"ask":[1,2],"lastReply":"Ок","shutdownAt":"soon"}"#), Glimpse())
        XCTAssertEqual(parse(#"{"lastReply":{"text":5,"at":1}}"#), Glimpse())
        XCTAssertEqual(parse(#"{"shutdownAt":true}"#), Glimpse(), "a boolean is not a time")
        // One bad field does not hide the good ones.
        XCTAssertEqual(parse(#"{"ask":"junk","lastReply":{"text":"Ок","at":7},"shutdownAt":9}"#),
                       glimpse(reply: ("Ок", 7), shutdown: 9))
        // Unknown keys, nesting and Unicode are ignored or read as they are.
        XCTAssertEqual(parse(#"{"future":{"a":[1,2,3]},"lastReply":{"text":"Привіт 👋","at":2.5,"extra":1}}"#),
                       glimpse(reply: ("Привіт 👋", 2.5)))
    }

    func testAnythingButAJSONObjectIsNotAState() {
        for junk in ["", "   ", "null", "[]", "[{}]", "\"state\"", "5", "true", "{", "{\"ask\":", "<html></html>", "not json"] {
            XCTAssertNil(parse(junk), junk)
        }
        XCTAssertNil(Glimpse.parse([0xFF, 0xFE, 0x00]))
        XCTAssertNil(Glimpse.parse([]))
    }
}

final class NoticeTests: XCTestCase {
    func testTheOwnerSeesTheseExactLines() {
        XCTAssertEqual(RelayRules.askLine(minutes: 15), "Дитина просить ще 15 хв")
        XCTAssertEqual(RelayRules.replyLine(text: "Ок"), "Відповідь дитини: Ок")
        XCTAssertEqual(RelayRules.offlineLine, "Mac дитини офлайн")
        XCTAssertEqual(RelayRules.onlineLine, "Mac дитини знову онлайн")
        XCTAssertEqual(RelayRules.shutdownLine, "Mac дитини: заплановано вимкнення")
    }

    func testAReplyIsOneLineAndAtMostFortyCharacters() {
        XCTAssertEqual(RelayRules.maxReplyCharacters, 40)
        func text(_ reply: String) -> String? { RelayRules.shortReply(reply) }
        XCTAssertEqual(text("Ще 5 хв"), "Ще 5 хв")
        XCTAssertEqual(text(String(repeating: "я", count: 40)), String(repeating: "я", count: 40), "40 characters stay whole")
        let cut = text(String(repeating: "я", count: 41))
        XCTAssertEqual(cut, String(repeating: "я", count: 39) + "…", "41 characters become 39 plus an ellipsis: 40 in all")
        XCTAssertEqual(cut?.count, 40)
        XCTAssertEqual(text(String(repeating: "x", count: 5000))?.count, 40)
        // A family emoji is one character made of several scalars; it is never cut in half.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let long = text(String(repeating: family, count: 45))
        XCTAssertEqual(long, String(repeating: family, count: 39) + "…")
        XCTAssertEqual(long?.count, 40)
        // Line breaks, tabs, controls and runs of spaces become single spaces.
        XCTAssertEqual(text("Ок\nІду\t\tзараз"), "Ок Іду зараз")
        XCTAssertEqual(text("a\r\nb\u{2028}c\u{0085}d\u{07}e\u{1B}[31mf"), "a b c d e [31mf")
        XCTAssertEqual(text("   Ок   "), "Ок")
        XCTAssertEqual(text("\u{00A0}\u{3000}Ок\u{00A0}"), "Ок", "no-break and ideographic spaces are spaces")
        // Nothing to say is nil, so no empty message goes out.
        for blank in ["", " ", "\n", "\t \r\n", "\u{00A0}", "\u{1B}\u{07}"] { XCTAssertNil(text(blank), blank.debugDescription) }
        XCTAssertNil(RelayRules.replyLine(text: "  \n "))
        XCTAssertEqual(RelayRules.replyLine(text: "Ок\nІду"), "Відповідь дитини: Ок Іду")
        XCTAssertFalse(RelayRules.replyLine(text: "line one\nline two\r\nline three")!.contains("\n"))
    }

    func testNewAskReplyAndShutdownAreEachOneLine() {
        let before = glimpse()
        let after = glimpse(ask: (15, 100), reply: ("Іду", 200), shutdown: 300)
        let notices = Glimpse.notices(from: before, to: after)
        XCTAssertEqual(lines(notices), ["Дитина просить ще 15 хв", "Відповідь дитини: Іду", "Mac дитини: заплановано вимкнення"],
                       "order: ask, reply, shutdown")
        XCTAssertEqual(kinds(notices), [.ask, .reply, .shutdown])
        XCTAssertEqual(lines(Glimpse.notices(from: before, to: glimpse(ask: (30, 100)))), ["Дитина просить ще 30 хв"])
        XCTAssertEqual(lines(Glimpse.notices(from: before, to: glimpse(reply: ("Ок", 5)))), ["Відповідь дитини: Ок"])
        XCTAssertEqual(lines(Glimpse.notices(from: before, to: glimpse(shutdown: 5))), ["Mac дитини: заплановано вимкнення"])
    }

    func testNothingNewMeansNoLines() {
        let same = glimpse(ask: (15, 100), reply: ("Ок", 200), shutdown: 300)
        XCTAssertEqual(Glimpse.notices(from: same, to: same), [])
        XCTAssertEqual(Glimpse.notices(from: glimpse(), to: glimpse()), [])
        // A value that goes away says nothing: the parent answered the ask, the shutdown was cancelled or done.
        XCTAssertEqual(Glimpse.notices(from: same, to: glimpse()), [])
        XCTAssertEqual(Glimpse.notices(from: same, to: glimpse(reply: ("Ок", 200), shutdown: 300)), [])
        // The text or the minutes alone do not make a value new; its time stamp does.
        XCTAssertEqual(Glimpse.notices(from: glimpse(ask: (15, 100)), to: glimpse(ask: (60, 100))), [])
        XCTAssertEqual(Glimpse.notices(from: glimpse(reply: ("Ок", 200)), to: glimpse(reply: ("Іду", 200))), [])
    }

    func testANewTimeStampIsANewValueEvenWithTheSameWords() {
        XCTAssertEqual(lines(Glimpse.notices(from: glimpse(ask: (15, 100)), to: glimpse(ask: (15, 160)))),
                       ["Дитина просить ще 15 хв"], "the child asked again")
        XCTAssertEqual(lines(Glimpse.notices(from: glimpse(reply: ("Ок", 200)), to: glimpse(reply: ("Ок", 260)))),
                       ["Відповідь дитини: Ок"])
        XCTAssertEqual(lines(Glimpse.notices(from: glimpse(shutdown: 300), to: glimpse(shutdown: 900))),
                       ["Mac дитини: заплановано вимкнення"], "a second shutdown was scheduled")
        // A blank reply moves the baseline but has nothing to tell.
        XCTAssertEqual(Glimpse.notices(from: glimpse(), to: glimpse(reply: ("  ", 1))), [])
    }
}

final class DaemonWatchTests: XCTestCase {
    private typealias Watch = RelayRules.DaemonWatch

    func testTheFirstAnswerIsASilentBaseline() {
        var w = Watch()
        XCTAssertEqual(w.observe(.state(glimpse(ask: (15, 100), reply: ("Ок", 200), shutdown: 300))), [],
                       "an ask, a reply and a shutdown that were already there are old news after a relay restart")
        XCTAssertEqual(w.observe(.state(glimpse(ask: (15, 100), reply: ("Ок", 200), shutdown: 300))), [])
        XCTAssertFalse(w.isOffline)
    }

    func testEventsAfterTheBaselineAreSentOnceEach() {
        var w = Watch()
        _ = w.observe(.state(glimpse()))
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (15, 100))))), ["Дитина просить ще 15 хв"])
        XCTAssertEqual(w.observe(.state(glimpse(ask: (15, 100)))), [], "the same ask on the next poll is not said again")
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (15, 100), reply: ("Іду", 200))))), ["Відповідь дитини: Іду"])
        XCTAssertEqual(lines(w.observe(.state(glimpse(reply: ("Іду", 200), shutdown: 400)))), ["Mac дитини: заплановано вимкнення"],
                       "the ask went away (answered): no line for that")
        XCTAssertEqual(w.observe(.state(glimpse(reply: ("Іду", 200), shutdown: 400))), [])
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (30, 500), reply: ("Іду", 200), shutdown: 400)))), ["Дитина просить ще 30 хв"])
    }

    func testOfflineNeedsThreeFailuresInARowAndIsSaidOnce() {
        XCTAssertEqual(Watch.failuresBeforeOffline, 3)
        var w = Watch()
        _ = w.observe(.state(glimpse()))
        XCTAssertEqual(w.observe(.unreachable), [], "one failure")
        XCTAssertEqual(w.observe(.unreachable), [], "two failures")
        XCTAssertFalse(w.isOffline)
        XCTAssertEqual(lines(w.observe(.unreachable)), ["Mac дитини офлайн"], "the third failure in a row")
        XCTAssertTrue(w.isOffline)
        for _ in 0..<20 { XCTAssertEqual(w.observe(.unreachable), [], "a long outage is said once") }
    }

    func testAnAnswerBreaksTheRunOfFailures() {
        var w = Watch()
        _ = w.observe(.state(glimpse()))
        for _ in 0..<5 {                               // two failures, then an answer, again and again: never offline
            XCTAssertEqual(w.observe(.unreachable), [])
            XCTAssertEqual(w.observe(.unreachable), [])
            XCTAssertEqual(w.observe(.state(glimpse())), [])
        }
        XCTAssertFalse(w.isOffline)
        // A daemon that answers without a usable state (an error status, other content) is not offline either.
        XCTAssertEqual(w.observe(.unreachable), [])
        XCTAssertEqual(w.observe(.unreachable), [])
        XCTAssertEqual(w.observe(.noState), [])
        XCTAssertEqual(w.observe(.unreachable), [])
        XCTAssertEqual(w.observe(.unreachable), [])
        XCTAssertFalse(w.isOffline)
    }

    func testComingBackIsSaidOnceAndIsFollowedByWhatIsNew() {
        var w = Watch()
        _ = w.observe(.state(glimpse(ask: (15, 100))))
        for _ in 0..<3 { _ = w.observe(.unreachable) }
        XCTAssertTrue(w.isOffline)
        // Back with the same state as before: only the "online" line.
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (15, 100))))), ["Mac дитини знову онлайн"])
        XCTAssertFalse(w.isOffline)
        XCTAssertEqual(w.observe(.state(glimpse(ask: (15, 100)))), [], "and not again")
        // A second outage ends with a new ask and a reply: "online" first, then the news in the usual order.
        for _ in 0..<3 { _ = w.observe(.unreachable) }
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (15, 900), reply: ("Ок", 950))))),
                       ["Mac дитини знову онлайн", "Дитина просить ще 15 хв", "Відповідь дитини: Ок"])
    }

    func testADaemonThatOnlyAnswersWithAnErrorStillCountsAsBack() {
        var w = Watch()
        _ = w.observe(.state(glimpse()))
        for _ in 0..<3 { _ = w.observe(.unreachable) }
        XCTAssertEqual(lines(w.observe(.noState)), ["Mac дитини знову онлайн"])
        XCTAssertEqual(w.observe(.noState), [])
        XCTAssertEqual(w.observe(.state(glimpse())), [])
    }

    func testAnOutageThatStartedBeforeTheRelayIsNotAnnouncedButItsEndIs() {
        var w = Watch()
        for _ in 0..<10 { XCTAssertEqual(w.observe(.unreachable), [], "the relay never saw the Mac up: nothing to report") }
        XCTAssertTrue(w.isOffline)
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (15, 100))))), ["Mac дитини знову онлайн"],
                       "the Mac is on now, and an ask from before the first answer is only a baseline")
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (15, 100), reply: ("Ок", 200))))), ["Відповідь дитини: Ок"])
    }

    func testTheFirstPollOnlyReachingADaemonWithoutStateIsAlsoSilent() {
        var w = Watch()
        XCTAssertEqual(w.observe(.noState), [])
        XCTAssertEqual(w.observe(.state(glimpse(ask: (15, 100)))), [], "the first real state is still the baseline")
        XCTAssertEqual(lines(w.observe(.state(glimpse(ask: (15, 200))))), ["Дитина просить ще 15 хв"])
    }

    func testTheWholeStoryOfAnEvening() {
        var w = Watch()
        var said: [String] = []
        func poll(_ p: Watch.Poll) { said += lines(w.observe(p)) }
        poll(.state(glimpse()))                                              // relay starts, Mac is up
        poll(.state(glimpse(ask: (15, 1_000))))                              // the child asks for more time
        poll(.state(glimpse(ask: (15, 1_000))))
        poll(.state(glimpse(reply: ("Іду", 1_100))))                         // the ask was answered, the child replies
        poll(.unreachable); poll(.unreachable)                               // Wi-Fi blip
        poll(.state(glimpse(reply: ("Іду", 1_100))))
        poll(.unreachable); poll(.unreachable); poll(.unreachable)           // Mac off
        poll(.unreachable)
        poll(.state(glimpse()))                                              // Mac on again with a fresh daemon
        poll(.state(glimpse(shutdown: 2_000)))                               // the parent shuts it down
        XCTAssertEqual(said, ["Дитина просить ще 15 хв",
                              "Відповідь дитини: Іду",
                              "Mac дитини офлайн",
                              "Mac дитини знову онлайн",
                              "Mac дитини: заплановано вимкнення"])
    }
}

final class TelegramBridgeTests: XCTestCase {
    func testTheCommandLineIsTheOneTheRealBridgeTakes() {
        // Read from the real bridge on home server (2026-10-31): `bridge.py send --instance <name> --text <text>`.
        XCTAssertEqual(RelayRules.pythonPath, "/usr/bin/python3")
        XCTAssertEqual(RelayRules.telegramInstance, "exampleBot")
        XCTAssertEqual(RelayRules.bridgeArguments(bridge: "/Users/example/claude-tg-bridge/bridge.py", line: "Дитина просить ще 15 хв"),
                       ["/Users/example/claude-tg-bridge/bridge.py", "send", "--instance", "exampleBot",
                        "--text", "Дитина просить ще 15 хв"])
        // The line is one argument whatever it holds: no shell sees it.
        let odd = "a b \"c\" $(d) `e` ; f | g"
        XCTAssertEqual(RelayRules.bridgeArguments(bridge: "b.py", line: odd).last, odd)
        XCTAssertEqual(RelayRules.bridgeArguments(bridge: "b.py", line: odd).count, 6)
    }

    func testDeliveryIsTheOkInTheLastJSONLine() {
        func delivered(_ text: String) -> Bool { RelayRules.bridgeDelivered(stdout: Array(text.utf8)) }
        XCTAssertTrue(delivered("{\"ok\": true, \"description\": null}\n"))
        XCTAssertTrue(delivered("{\"ok\": true, \"description\": null}"))
        XCTAssertTrue(delivered("a warning line\n{\"ok\": true, \"description\": null}\n"), "the last line decides")
        XCTAssertFalse(delivered("{\"ok\": false, \"description\": \"Bad Request: chat not found\"}\n"),
                       "the bridge exits 0 here; only the JSON tells it failed")
        XCTAssertFalse(delivered("{\"ok\": null, \"description\": null}\n"))
        XCTAssertFalse(delivered("{\"ok\": \"true\"}\n"))
        XCTAssertFalse(delivered("{\"ok\": true}\nTraceback (most recent call last):\n"))
        XCTAssertFalse(delivered(""))
        XCTAssertFalse(delivered("\n\n"))
        XCTAssertFalse(delivered("ok"))
        XCTAssertFalse(RelayRules.bridgeDelivered(stdout: [0xFF, 0xFE]))
    }

    func testTheSendBudgetCapsLinesPerWindow() {
        XCTAssertEqual(RelayRules.SendBudget().limit, 30)
        XCTAssertEqual(RelayRules.SendBudget().window, 3600)
        var b = RelayRules.SendBudget(limit: 3, window: 60)
        XCTAssertTrue(b.take(at: 0))
        XCTAssertTrue(b.take(at: 10))
        XCTAssertTrue(b.take(at: 20))
        XCTAssertFalse(b.take(at: 30), "a fourth line inside the window")
        XCTAssertFalse(b.take(at: 59.9))
        XCTAssertTrue(b.take(at: 60), "the first line is a full window old")
        XCTAssertFalse(b.take(at: 61))
        XCTAssertTrue(b.take(at: 70), "the second line is a full window old")
        // A clock that jumps back forgets the stamps from its future instead of locking the budget for good.
        var c = RelayRules.SendBudget(limit: 1, window: 60)
        XCTAssertTrue(c.take(at: 100))
        XCTAssertFalse(c.take(at: 100))
        XCTAssertTrue(c.take(at: 50))
        // Thirty a day-hour is far above real use, and the thirty-first is held back.
        var day = RelayRules.SendBudget()
        for i in 0..<30 { XCTAssertTrue(day.take(at: Double(i)), "line \(i + 1)") }
        XCTAssertFalse(day.take(at: 31))
        XCTAssertTrue(day.take(at: 3600), "an hour after the first line there is room again")
    }
}
