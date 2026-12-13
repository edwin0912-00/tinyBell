import Foundation

// Pure rules for the walkie-talkie relay (`tinybell-relay`, see
// docs/intercom-protocol.md). No sockets, no clocks: the executable only moves
// bytes between Network.framework and these rules, so everything here is
// unit-tested on any host.
//
// Why the WebSocket handshake and framing live here and not in
// NWProtocolWebSocket: its server-side request handler exposes only the
// subprotocols and the non-standard headers (measured 2026-10-31: Host,
// Origin, Cookie, custom ones). It never exposes the request target, so
// `?role=...&token=...` cannot be read through it. The relay therefore reads
// the HTTP Upgrade request itself and frames messages with RFC 6455 code.

public enum RelayRules {
    public static let webSocketPort: UInt16 = 8898
    public static let pagePort: UInt16 = 8897
    /// Close code (RFC 6455 private range) sent to a connection that a newer
    /// connection of the same role has replaced. The phone page does not
    /// reconnect on it, so two open tabs cannot kick each other forever.
    public static let replacedCloseCode: UInt16 = 4001
    public static let maxMessageBytes = 262_144
    public static let maxHeadBytes = 8_192

    // MARK: token

    /// First non-empty token in a token file: trimmed, nil when blank.
    public static func parseTokenFile(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Constant-time compare. An empty expected token denies everything.
    public static func tokenMatches(_ got: String, expected: String) -> Bool {
        let g = Array(got.utf8), w = Array(expected.utf8)
        guard !w.isEmpty, g.count == w.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<w.count { diff |= g[i] ^ w[i] }
        return diff == 0
    }

    // MARK: routing

    public enum Admission: Equatable {
        case accept(Party)
        /// HTTP status for the refusal: 400 bad role or target, 403 bad or
        /// missing token, 404 any other path.
        case reject(status: Int)
    }

    /// Decide on a request target such as `/ws?role=child&token=T`.
    public static func admit(target: String, expectedToken: String) -> Admission {
        guard let comps = URLComponents(string: target) else { return .reject(status: 400) }
        guard comps.path == "/ws" || comps.path == "/ws/" else { return .reject(status: 404) }
        let items = comps.queryItems ?? []
        func value(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }
        guard let role = value("role").flatMap(Party.init(rawValue:)) else { return .reject(status: 400) }
        guard let token = value("token"), tokenMatches(token, expected: expectedToken) else {
            return .reject(status: 403)
        }
        return .accept(role)
    }

    /// The role that receives what `role` sends.
    public static func peer(of role: Party) -> Party { role == .parent ? .child : .parent }

    /// Relay-only status frame, byte for byte as the protocol shows it.
    public static func peerFrame(online: Bool) -> String {
        online ? #"{"peer":{"online":true}}"# : #"{"peer":{"online":false}}"#
    }

    // MARK: phone page files

    public struct StaticFile: Equatable {
        public let name: String
        public let contentType: String
    }

    /// Allow-list for the phone page listener. Anything else is nil, so a
    /// request can never reach another file (no path joining at all).
    public static func staticFile(forTarget target: String) -> StaticFile? {
        switch pathOnly(target) {
        case "/", "/index.html": return StaticFile(name: "index.html", contentType: "text/html; charset=utf-8")
        case "/app.js": return StaticFile(name: "app.js", contentType: "text/javascript; charset=utf-8")
        case "/control.js": return StaticFile(name: "control.js", contentType: "text/javascript; charset=utf-8")
        case "/style.css": return StaticFile(name: "style.css", contentType: "text/css; charset=utf-8")
        case "/manifest.webmanifest":
            return StaticFile(name: "manifest.webmanifest", contentType: "application/manifest+json")
        case "/icon.png": return StaticFile(name: "icon.png", contentType: "image/png")
        case "/apple-touch-icon.png": return StaticFile(name: "apple-touch-icon.png", contentType: "image/png")
        default: return nil
        }
    }

    /// The request target without its query string.
    public static func pathOnly(_ target: String) -> String {
        target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
    }

    // MARK: phone API (Mac control, forwarded to the child Mac's daemon)

    /// Largest POST body most phone API routes forward. A `Command` is a few dozen bytes.
    public static let maxAPIBodyBytes = 16_384
    /// Largest voice note (`POST /api/voice`, audio/mp4): 2 MiB. Only that one route has the larger cap.
    public static let maxVoiceBodyBytes = 2_097_152
    /// Time limit for one call to the daemon. The daemon serves one request at a time, so a quick call
    /// that has waited this long has failed. A voice upload, a history export and a screenshot move
    /// more bytes and get the longer limit.
    public static let quickUpstreamSeconds = 4.0
    public static let slowUpstreamSeconds = 10.0

    public enum APIRoute: Equatable, CaseIterable {
        case state      // GET  /api/state   -> GET  <daemon>/state
        case command    // POST /api/cmd     -> POST <daemon>/cmd
        case family     // GET  /api/family -> GET  <daemon>/family
        case familyCommand // POST /api/family/cmd -> POST <daemon>/family/cmd
        case routine, routineCommand // private parent routine editor
        case study, studyCommand // private parent assignment editor and review
        case voice      // POST /api/voice   -> POST <daemon>/voice     (audio, up to 2 MiB)
        case history    // GET  /api/history -> GET  <daemon>/history   (JSON)
        case shot       // GET  /api/shot    -> GET  <daemon>/shot      (image/jpeg)

        /// The route for an exact request path (no query), nil for any other path.
        public init?(path: String) {
            switch path {
            case "/api/state": self = .state
            case "/api/cmd": self = .command
            case "/api/family": self = .family
            case "/api/family/cmd": self = .familyCommand
            case "/api/routine": self = .routine
            case "/api/routine/cmd": self = .routineCommand
            case "/api/assignment": self = .study
            case "/api/assignment/cmd": self = .studyCommand
            case "/api/voice": self = .voice
            case "/api/history": self = .history
            case "/api/shot": self = .shot
            default: return nil
            }
        }

        /// True for the routes the phone POSTs a body to; the others are GET.
        public var hasBody: Bool { self == .command || self == .familyCommand || self == .routineCommand || self == .studyCommand || self == .voice }
        public var method: String { hasBody ? "POST" : "GET" }
        public var upstreamPath: String {
            switch self {
            case .state: return "/state"
            case .command: return "/cmd"
            case .family: return "/family"
            case .familyCommand: return "/family/cmd"
            case .routine: return "/routine"
            case .routineCommand: return "/routine/cmd"
            case .study: return "/assignment"
            case .studyCommand: return "/assignment/cmd"
            case .voice: return "/voice"
            case .history: return "/history"
            case .shot: return "/shot"
            }
        }
        /// Largest request body the relay forwards on this route (0 for the GET routes).
        public var maxBodyBytes: Int {
            switch self {
            case .command, .familyCommand: return RelayRules.maxAPIBodyBytes
            case .routineCommand, .studyCommand: return 32_768
            case .voice: return RelayRules.maxVoiceBodyBytes
            case .state, .family, .routine, .study, .history, .shot: return 0
            }
        }
        /// How long the relay waits for the daemon on this route.
        public var upstreamSeconds: Double {
            switch self {
            case .state, .command, .family, .familyCommand, .routine, .routineCommand, .study, .studyCommand: return RelayRules.quickUpstreamSeconds
            case .voice, .history, .shot: return RelayRules.slowUpstreamSeconds
            }
        }
    }

    public enum APIDecision: Equatable {
        /// Not under /api: the static file rules apply.
        case notAPI
        /// The relay answers by itself with the JSON body `{"error":"<error>"}`.
        case reject(status: Int, error: String)
        /// Send to the daemon once `bodyLength` body bytes have arrived (0 for GET).
        case forward(APIRoute, bodyLength: Int)
    }

    public enum APIPayloadDecision: Equatable {
        case accept
        case reject(status: Int, error: String)
    }

    /// Decide on a parsed request head. Everything under /api needs the relay token in
    /// `X-TinyBell-Token`, and that check comes first: a caller without the token learns neither
    /// which routes exist nor whether a daemon is configured. Legacy no-key mode may skip the token
    /// only for existing control routes; family routes always require the non-empty real token.
    public static func apiDecision(_ head: HTTPHead, relayToken: String, daemonConfigured: Bool,
                                   noKey: Bool = false) -> APIDecision {
        let path = pathOnly(head.target)
        guard path == "/api" || path.hasPrefix("/api/") else { return .notAPI }
        let privateFamilyPath = path == "/api/family" || path.hasPrefix("/api/family/") || path == "/api/routine" || path.hasPrefix("/api/routine/") || path == "/api/assignment" || path.hasPrefix("/api/assignment/")
        guard (noKey && !privateFamilyPath)
                || tokenMatches(head.headers["x-tinybell-token"] ?? "", expected: relayToken) else {
            return .reject(status: 403, error: "forbidden")
        }
        guard daemonConfigured else { return .reject(status: 503, error: "not-configured") }
        guard let route = APIRoute(path: path) else { return .reject(status: 404, error: "not-found") }
        guard head.method == route.method else { return .reject(status: 405, error: "method-not-allowed") }
        guard route.hasBody else { return .forward(route, bodyLength: 0) }
        // The body is read by its Content-Length; chunked bodies are not supported.
        guard head.headers["transfer-encoding"] == nil, let raw = head.headers["content-length"] else {
            return .reject(status: 411, error: "length-required")
        }
        guard !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            return .reject(status: 400, error: "bad-request")
        }
        guard let length = Int(raw), length <= route.maxBodyBytes else {   // nil: too many digits for an Int
            return .reject(status: 413, error: "too-large")
        }
        return .forward(route, bodyLength: length)
    }

    /// `{"error":"<code>"}`. Codes are fixed lowercase words, so nothing needs escaping.
    public static func apiErrorBody(_ code: String) -> [UInt8] {
        Array(#"{"error":"\#(code)"}"#.utf8)
    }

    /// The body the phone gets for the daemon's answer: the daemon's own bytes, or, when it sent none
    /// (its 400, 403 and 404 are empty), a small JSON object so `response.json()` never throws.
    /// 1xx, 204 and 304 never carry a body.
    public static func apiBody(forUpstreamStatus status: Int, body: [UInt8]) -> [UInt8] {
        if !body.isEmpty || status < 200 || status == 204 || status == 304 { return body }
        return status < 400 ? Array("{}".utf8) : apiErrorBody("upstream-\(status)")
    }

    public struct APIAnswer: Equatable {
        public var contentType: String
        public var body: [UInt8]
    }

    /// What the phone gets for the daemon's answer on `route`. Every route answers JSON (see `apiBody`)
    /// except a screenshot: the daemon's bytes go out as `image/jpeg`. The relay states that type itself
    /// and never copies a label from the daemon, and every reply carries `X-Content-Type-Options: nosniff`,
    /// so a browser cannot take the bytes for anything else. A screenshot that failed (any status but 200,
    /// or an empty body) is a JSON error like on the other routes.
    public static func apiAnswer(route: APIRoute, upstreamStatus status: Int, body: [UInt8]) -> APIAnswer {
        if route == .shot, status == 200, !body.isEmpty { return APIAnswer(contentType: "image/jpeg", body: body) }
        let safeBody: [UInt8]
        switch route {
        case .state, .command:
            safeBody = strippingFamilyFields(from: body)
        default:
            safeBody = body
        }
        return APIAnswer(contentType: "application/json", body: apiBody(forUpstreamStatus: status, body: safeBody))
    }

    /// Generic legacy endpoints may return a DeviceState snapshot. Keep private family inbox,
    /// error and draft fields out even if the daemon accidentally includes them.
    public static func strippingFamilyFields(from body: [UInt8]) -> [UInt8] {
        guard let json = try? JSONSerialization.jsonObject(with: Data(body), options: [.fragmentsAllowed]) else {
            return body
        }
        let fields: Set<String> = ["familyMessages", "familyError", "familyDrafts", "familyAcceptedID", "routine", "routineError", "study", "studyError", "assignment", "assignmentError"]
        func containsFamilyField(_ value: Any) -> Bool {
            if let object = value as? [String: Any] {
                return object.contains { fields.contains($0.key) || containsFamilyField($0.value) }
            }
            if let array = value as? [Any] { return array.contains { containsFamilyField($0) } }
            return false
        }
        guard containsFamilyField(json) else { return body }
        func strip(_ value: Any) -> Any {
            if let object = value as? [String: Any] {
                var result: [String: Any] = [:]
                for (key, nested) in object where !fields.contains(key) { result[key] = strip(nested) }
                return result
            }
            if let array = value as? [Any] { return array.map(strip) }
            return value
        }
        let sanitized = strip(json)
        guard let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]) else { return body }
        return Array(data)
    }

    /// Family commands use Swift's synthesized enum Codable shape: one top-level case key.
    /// They are accepted only on `/api/family/cmd`; the generic `/api/cmd` cannot be a bypass.
    public static func isFamilyCommandBody(_ body: [UInt8]) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: Data(body)),
              let object = json as? [String: Any], object.count == 1, let name = object.keys.first else {
            return false
        }
        return familyCommandNames.contains(name)
    }

    /// True if a legacy payload contains any family enum case, including mixed-case objects.
    public static func containsFamilyCommand(_ body: [UInt8]) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: Data(body), options: [.fragmentsAllowed]),
              let object = json as? [String: Any] else { return false }
        return object.keys.contains { familyCommandNames.contains($0) }
    }

    /// Enforce the route boundary for command bodies after Content-Length framing is complete.
    public static func apiPayloadDecision(route: APIRoute, body: [UInt8]) -> APIPayloadDecision {
        switch route {
        case .command where containsFamilyCommand(body) || containsRoutineCommand(body) || containsStudyCommand(body):
            return .reject(status: 403, error: "private-route-required")
        case .routineCommand where !isParentRoutineCommand(body):
            return .reject(status: 400, error: "parent-routine-command-required")
        case .studyCommand where !isParentStudyCommand(body):
            return .reject(status: 400, error: "parent-assignment-command-required")
        case .familyCommand where !isFamilyCommandBody(body):
            return .reject(status: 400, error: "family-command-required")
        default:
            return .accept
        }
    }

    private static func containsRoutineCommand(_ body: [UInt8]) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] else { return false }
        return object.keys.contains { ["routineConfigure", "routineReleaseToday", "routineStart", "routineFinish", "routineScreenStatus"].contains($0) }
    }

    private static func isParentRoutineCommand(_ body: [UInt8]) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any],
              object.count == 1, let name = object.keys.first else { return false }
        return ["routineConfigure", "routineReleaseToday"].contains(name)
    }

    private static let parentStudyCommands: Set<String> = ["studySet", "studyReview", "studyClear"]
    private static func containsStudyCommand(_ body: [UInt8]) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any] else { return false }
        return object.keys.contains { parentStudyCommands.contains($0) || $0 == "studySubmit" }
    }
    private static func isParentStudyCommand(_ body: [UInt8]) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(body))) as? [String: Any],
              object.count == 1, let name = object.keys.first else { return false }
        return parentStudyCommands.contains(name)
    }

    private static let familyCommandNames: Set<String> = [
        "familySend", "familyReceive", "familyRead", "familyDelivered", "familyDraft"
    ]

    /// The Content-Type the relay sends to the daemon with a forwarded body; nil on a GET route.
    /// A command is always JSON. A voice note keeps the phone's own type when that is a plain
    /// `type/subtype` (optional parameters allowed, printable ASCII only, at most 100 bytes, so a stray LF
    /// cannot smuggle a header); a missing or odd value becomes `audio/mp4`, the type the contract names.
    public static func upstreamContentType(route: APIRoute, phoneValue: String?) -> String? {
        switch route {
        case .command, .familyCommand, .routineCommand, .studyCommand: return "application/json"
        case .voice:
            if let value = phoneValue?.trimmingCharacters(in: .whitespaces), isPlainMediaType(value) { return value }
            return "audio/mp4"
        case .state, .family, .routine, .study, .history, .shot: return nil
        }
    }

    static func isPlainMediaType(_ value: String) -> Bool {
        guard value.utf8.count <= 100, value.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return false }
        let essence = (value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            .trimmingCharacters(in: .whitespaces)
        let halves = essence.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$&^_.+-")
        return halves.count == 2 && halves.allSatisfy { !$0.isEmpty && $0.allSatisfy(allowed.contains) }
    }

    /// The daemon's origin, such as `http://family-mac.local:8790`: http or https, a host, an
    /// optional port, and nothing else (no credentials, path, query or fragment). Nil for anything else.
    public static func daemonBase(from text: String) -> URL? {
        guard var parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        parts.scheme = scheme
        parts.path = ""
        return parts.url
    }

    /// `<base><route path>`, for example `http://host:8790/state`.
    public static func upstreamURL(base: URL, route: APIRoute) -> URL? {
        var origin = base.absoluteString
        while origin.hasSuffix("/") { origin.removeLast() }
        return URL(string: origin + route.upstreamPath)
    }

    /// A request field made safe for a one-line log entry: printable ASCII only, cut to `limit` characters.
    public static func printable(_ text: String, limit: Int) -> String {
        String(text.unicodeScalars.prefix(limit).map { $0.value >= 0x21 && $0.value <= 0x7E ? Character($0) : "?" })
    }

    // MARK: HTTP head

    public struct HTTPHead: Equatable {
        public var method: String
        public var target: String
        public var version: String
        /// Names lowercased; repeated headers are joined with ", ".
        public var headers: [String: String]
    }

    /// Index just past the blank line that ends an HTTP head, nil while incomplete.
    public static func headEnd(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4)
        where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i + 4
        }
        return nil
    }

    public static func parseHead(_ bytes: [UInt8]) -> HTTPHead? {
        // Latin-1 never fails, so odd bytes in a User-Agent cannot sink a request.
        guard let text = String(bytes: bytes, encoding: .isoLatin1) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let first = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            headers[name] = headers[name].map { $0 + ", " + value } ?? value
        }
        return HTTPHead(method: String(first[0]), target: String(first[1]),
                        version: String(first[2]), headers: headers)
    }

    // MARK: WebSocket handshake (RFC 6455 section 4)

    /// The client key when `head` is a valid WebSocket Upgrade request, else nil.
    public static func upgradeKey(_ head: HTTPHead) -> String? {
        guard head.method == "GET", head.version == "HTTP/1.1",
              headerHasToken(head.headers["upgrade"], "websocket"),
              headerHasToken(head.headers["connection"], "upgrade"),
              head.headers["sec-websocket-version"] == "13",
              let key = head.headers["sec-websocket-key"],
              let raw = Data(base64Encoded: key), raw.count == 16 else { return nil }
        return key
    }

    static func headerHasToken(_ value: String?, _ token: String) -> Bool {
        guard let value = value else { return false }
        return value.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == token
        }
    }

    public static func acceptKey(forClientKey key: String) -> String {
        let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        return Data(sha1(Array((key + guid).utf8))).base64EncodedString()
    }

    public static func handshakeResponse(forClientKey key: String) -> [UInt8] {
        Array(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(acceptKey(forClientKey: key))\r\n\r\n").utf8)
    }

    public static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "Error"
        }
    }

    /// A bodyless refusal, used for a rejected WebSocket handshake.
    public static func refusal(status: Int) -> [UInt8] {
        Array("HTTP/1.1 \(status) \(reasonPhrase(status))\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }

    // MARK: SHA-1 (RFC 3174), used only for Sec-WebSocket-Accept

    static func sha1(_ message: [UInt8]) -> [UInt8] {
        var h0: UInt32 = 0x6745_2301, h1: UInt32 = 0xEFCD_AB89, h2: UInt32 = 0x98BA_DCFE
        var h3: UInt32 = 0x1032_5476, h4: UInt32 = 0xC3D2_E1F0
        var msg = message
        let bitLength = UInt64(message.count) &* 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { msg.append(UInt8((bitLength >> UInt64(shift)) & 0xFF)) }

        var w = [UInt32](repeating: 0, count: 80)
        for chunk in stride(from: 0, to: msg.count, by: 64) {
            for i in 0..<16 {
                let j = chunk + i * 4
                let b0 = UInt32(msg[j]) << 24, b1 = UInt32(msg[j + 1]) << 16
                let b2 = UInt32(msg[j + 2]) << 8, b3 = UInt32(msg[j + 3])
                w[i] = b0 | b1 | b2 | b3
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (x << 1) | (x >> 31)
            }
            var a = h0, b = h1, c = h2, d = h3, e = h4
            for i in 0..<80 {
                let f: UInt32, k: UInt32
                switch i {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A82_7999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9_EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1B_BCDC
                default: f = b ^ c ^ d; k = 0xCA62_C1D6
                }
                let rotA = (a << 5) | (a >> 27)
                let t = rotA &+ f &+ e &+ k &+ w[i]
                e = d; d = c; c = (b << 30) | (b >> 2); b = a; a = t
            }
            h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d; h4 = h4 &+ e
        }
        var out: [UInt8] = []
        for h in [h0, h1, h2, h3, h4] {
            out.append(UInt8(h >> 24)); out.append(UInt8((h >> 16) & 0xFF))
            out.append(UInt8((h >> 8) & 0xFF)); out.append(UInt8(h & 0xFF))
        }
        return out
    }
}

// MARK: - one connection per role

/// The two seats of the relay. A newer connection takes the seat and the old
/// one is returned so the caller can close it. A late goodbye from a replaced
/// connection must not empty the seat or announce "offline": `detach` says
/// whether the leaver still held the seat.
public struct RelaySlots<Handle: AnyObject> {
    private var parent: Handle?
    private var child: Handle?

    public init() {}

    public func current(_ role: Party) -> Handle? { role == .parent ? parent : child }

    /// Seat `handle` in `role`. Returns the connection it replaced, if any.
    @discardableResult
    public mutating func attach(_ handle: Handle, as role: Party) -> Handle? {
        let old = current(role)
        set(role, handle)
        return old === handle ? nil : old
    }

    /// Free the seat if `handle` still holds it. False when it was replaced.
    @discardableResult
    public mutating func detach(_ handle: Handle, from role: Party) -> Bool {
        guard current(role) === handle else { return false }
        set(role, nil)
        return true
    }

    private mutating func set(_ role: Party, _ handle: Handle?) {
        if role == .parent { parent = handle } else { child = handle }
    }
}

// MARK: - WebSocket framing (RFC 6455 sections 5.2 to 5.5)

public enum WebSocketWire {
    public static let cont: UInt8 = 0x0
    public static let text: UInt8 = 0x1
    public static let binary: UInt8 = 0x2
    public static let close: UInt8 = 0x8
    public static let ping: UInt8 = 0x9
    public static let pong: UInt8 = 0xA

    /// One unmasked, final frame: what a server sends.
    public static func encode(opcode: UInt8, payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [0x80 | (opcode & 0x0F)]
        let n = payload.count
        if n < 126 {
            out.append(UInt8(n))
        } else if n <= 0xFFFF {
            out.append(126); out.append(UInt8(n >> 8)); out.append(UInt8(n & 0xFF))
        } else {
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(n) >> UInt64(shift)) & 0xFF)) }
        }
        out.append(contentsOf: payload)
        return out
    }

    public static func closeFrame(code: UInt16, reason: String = "") -> [UInt8] {
        var payload: [UInt8] = [UInt8(code >> 8), UInt8(code & 0xFF)]
        payload.append(contentsOf: Array(reason.utf8.prefix(123)))
        return encode(opcode: close, payload: payload)
    }
}

public struct WebSocketFrame: Equatable {
    public var fin: Bool
    public var opcode: UInt8
    public var payload: [UInt8]   // already unmasked
}

public enum WebSocketEvent: Equatable {
    case text([UInt8])            // whole message, valid UTF-8
    case binary([UInt8])          // whole message
    case ping([UInt8])
    case pong([UInt8])
    case close
    /// Fail the connection: answer with a close frame carrying this code.
    case failure(code: UInt16)
}

/// Reads the byte stream of one client (so every frame must be masked) and
/// yields whole messages. Fragments are joined; control frames may interleave.
public struct WebSocketReader {
    private let maxMessage: Int
    private var buf: [UInt8] = []
    private var pos = 0
    private var fragKind: UInt8?
    private var frag: [UInt8] = []
    private var dead = false

    public init(maxMessage: Int = RelayRules.maxMessageBytes) { self.maxMessage = maxMessage }

    private enum Parsed {
        case frame(WebSocketFrame)
        case needMore
        case failure(UInt16)
    }

    /// Add bytes from the socket. Returns every event they complete, in order.
    /// After a `.failure` the reader is dead and returns nothing more.
    public mutating func feed(_ bytes: [UInt8]) -> [WebSocketEvent] {
        guard !dead else { return [] }
        buf.append(contentsOf: bytes)
        var events: [WebSocketEvent] = []
        loop: while true {
            switch parseFrame() {
            case .needMore:
                break loop
            case .failure(let code):
                dead = true
                events.append(.failure(code: code))
                break loop
            case .frame(let frame):
                if let event = assemble(frame) {
                    events.append(event)
                    if case .failure = event { dead = true; break loop }
                }
            }
        }
        if pos > 0 { buf.removeFirst(pos); pos = 0 }
        return events
    }

    private mutating func parseFrame() -> Parsed {
        let avail = buf.count - pos
        guard avail >= 2 else { return .needMore }
        let b0 = buf[pos], b1 = buf[pos + 1]
        let fin = b0 & 0x80 != 0
        let opcode = b0 & 0x0F
        if b0 & 0x70 != 0 { return .failure(1002) }                       // no extensions negotiated
        switch opcode {
        case 0x0, 0x1, 0x2, 0x8, 0x9, 0xA: break
        default: return .failure(1002)
        }
        let masked = b1 & 0x80 != 0
        if !masked { return .failure(1002) }                              // clients must mask
        var length = Int(b1 & 0x7F)
        var offset = 2
        if length == 126 {
            guard avail >= 4 else { return .needMore }
            length = Int(buf[pos + 2]) << 8 | Int(buf[pos + 3])
            offset = 4
        } else if length == 127 {
            guard avail >= 10 else { return .needMore }
            var big: UInt64 = 0
            for i in 2..<10 { big = (big << 8) | UInt64(buf[pos + i]) }
            if big >> 63 != 0 { return .failure(1002) }
            if big > UInt64(maxMessage) { return .failure(1009) }
            length = Int(big)
            offset = 10
        }
        if opcode >= 0x8 && (!fin || length > 125) { return .failure(1002) }
        if length > maxMessage { return .failure(1009) }
        guard avail >= offset + 4 + length else { return .needMore }
        let keyStart = pos + offset
        let dataStart = keyStart + 4
        var payload = Array(buf[dataStart..<(dataStart + length)])
        for i in 0..<payload.count { payload[i] ^= buf[keyStart + (i & 3)] }
        pos += offset + 4 + length
        return .frame(WebSocketFrame(fin: fin, opcode: opcode, payload: payload))
    }

    private mutating func assemble(_ f: WebSocketFrame) -> WebSocketEvent? {
        switch f.opcode {
        case WebSocketWire.ping: return .ping(f.payload)
        case WebSocketWire.pong: return .pong(f.payload)
        case WebSocketWire.close: return f.payload.count == 1 ? .failure(code: 1002) : .close
        case WebSocketWire.text, WebSocketWire.binary:
            if fragKind != nil { return .failure(code: 1002) }            // previous message unfinished
            if f.fin { return finish(kind: f.opcode, f.payload) }
            fragKind = f.opcode
            frag = f.payload
            return nil
        default:                                                          // continuation
            guard let kind = fragKind else { return .failure(code: 1002) }
            if frag.count + f.payload.count > maxMessage { return .failure(code: 1009) }
            frag.append(contentsOf: f.payload)
            if !f.fin { return nil }
            let whole = frag
            frag = []
            fragKind = nil
            return finish(kind: kind, whole)
        }
    }

    private func finish(kind: UInt8, _ data: [UInt8]) -> WebSocketEvent {
        if kind == WebSocketWire.text {
            return String(bytes: data, encoding: .utf8) == nil ? .failure(code: 1007) : .text(data)
        }
        return .binary(data)
    }
}

// MARK: - Telegram notifier rules (docs/features-v2.md, "Telegram")

// The relay polls the daemon's /state and tells the owner what changed. Every decision is here
// and pure: `DaemonWatch` turns each poll into the lines to send. The executable
// (tinybell-relay/Notifier.swift) only runs the timer, the HTTP call and the bridge command.
// What is sent is limited to the five lines below: no chat, no history, no screen content.

extension RelayRules {
    /// The Telegram bot instance of the owner's bridge: `bridge.py send --instance exampleBot`.
    public static let telegramInstance = "exampleBot"
    /// The bridge is a Python script; the relay runs it with the system Python.
    public static let pythonPath = "/usr/bin/python3"
    /// Longest quick-reply text in a line, ellipsis included.
    public static let maxReplyCharacters = 40

    public static let offlineLine = "Mac дитини офлайн"
    public static let onlineLine = "Mac дитини знову онлайн"
    public static let shutdownLine = "Mac дитини: заплановано вимкнення"
    public static func askLine(minutes: Int) -> String { "Дитина просить ще \(minutes) хв" }

    /// "Відповідь дитини: <text>" with the text on one line and cut to `maxReplyCharacters`. Nil for a blank reply.
    public static func replyLine(text: String) -> String? {
        guard let short = shortReply(text) else { return nil }
        return "Відповідь дитини: \(short)"
    }

    /// Control characters and every kind of white space (a new line included) become single spaces, so the
    /// reply cannot break the one-line message. A text over the limit keeps its first characters and ends
    /// with "…", so the whole text is never longer than `maxReplyCharacters` characters.
    static func shortReply(_ text: String) -> String? {
        var spaced = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let blank = scalar.value < 0x20 || (scalar.value >= 0x7F && scalar.value <= 0x9F)
                || CharacterSet.whitespacesAndNewlines.contains(scalar)
            spaced.append(blank ? Unicode.Scalar(0x20) : scalar)
        }
        let clean = String(spaced).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard !clean.isEmpty else { return nil }
        return clean.count <= maxReplyCharacters ? clean : String(clean.prefix(maxReplyCharacters - 1)) + "…"
    }

    /// One thing worth a line: what happened (for the log) and the line itself (for Telegram).
    public struct Notice: Equatable {
        public enum Kind: String { case offline, online, ask, reply, shutdown, studyReview }
        public var kind: Kind
        public var line: String
    }

    /// The established tinyBell Telegram topic gets only a review reminder,
    /// never the child's answer, quiz questions or answer key. It is polled
    /// via the private parent route, independently of the legacy state.
    public struct StudyReviewWatch {
        private var last: String?
        private struct Wire: Decodable {
            struct View: Decodable {
                struct Identity: Decodable { let id: String }
                let revision: Int
                let assignment: Identity?
                let phase: StudyPhase?
            }
            let assignment: View?
        }
        public init() {}
        public mutating func observe(_ body: [UInt8]) -> Notice? {
            guard let value = try? JSONDecoder().decode(Wire.self, from: Data(body)),
                  let view = value.assignment, view.phase == .awaitingReview,
                  let id = view.assignment?.id else { return nil }
            let key = id + ":" + String(view.revision)
            guard last != key else { return nil }
            last = key
            return Notice(kind: .studyReview, line: "📚 Є відповідь на навчальне завдання. Відкрийте приватний пульт «Завдання і тест» або попросіть Hector перевірити завдання.")
        }
    }

    /// The part of the daemon's /state the owner is told about. Every other key is ignored, and a field of
    /// the wrong type reads as absent, so a daemon newer or older than the relay still gives a usable snapshot.
    public struct StateGlimpse: Equatable {
        public struct AskSnap: Equatable {
            public var minutes: Int
            public var at: Double
            public init(minutes: Int, at: Double) { self.minutes = minutes; self.at = at }
        }
        public struct ReplySnap: Equatable {
            public var text: String
            public var at: Double
            public init(text: String, at: Double) { self.text = text; self.at = at }
        }

        public var ask: AskSnap?
        public var reply: ReplySnap?
        public var shutdownAt: Double?

        public init(ask: AskSnap? = nil, reply: ReplySnap? = nil, shutdownAt: Double? = nil) {
            self.ask = ask; self.reply = reply; self.shutdownAt = shutdownAt
        }

        private struct Wire: Decodable {
            struct Ask: Decodable { var minutes: Int; var at: Double }
            struct Reply: Decodable { var text: String; var at: Double }
            enum Keys: String, CodingKey { case ask, lastReply, shutdownAt }
            var ask: Ask?
            var lastReply: Reply?
            var shutdownAt: Double?

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Keys.self)     // not a JSON object: throws
                ask = try? c.decodeIfPresent(Ask.self, forKey: .ask)
                lastReply = try? c.decodeIfPresent(Reply.self, forKey: .lastReply)
                shutdownAt = try? c.decodeIfPresent(Double.self, forKey: .shutdownAt)
            }
        }

        /// Nil unless `body` is a JSON object. `{}` is a valid snapshot with nothing in it (an older daemon).
        public static func parse(_ body: [UInt8]) -> StateGlimpse? {
            guard let wire = try? JSONDecoder().decode(Wire.self, from: Data(body)) else { return nil }
            return StateGlimpse(ask: wire.ask.map { AskSnap(minutes: $0.minutes, at: $0.at) },
                                reply: wire.lastReply.map { ReplySnap(text: $0.text, at: $0.at) },
                                shutdownAt: wire.shutdownAt)
        }

        /// The notices for a move from `before` to `after`, in this order: ask, reply, shutdown. A value is new
        /// when it is present and differs from the one before: by its time stamp `at` for an ask and a reply
        /// (an answer to the child clears `ask`, and the next ask has a new `at`), by its own value for
        /// `shutdownAt`. A value that disappears says nothing. A blank reply has nothing to tell.
        public static func notices(from before: StateGlimpse, to after: StateGlimpse) -> [Notice] {
            var out: [Notice] = []
            if let ask = after.ask, ask.at != before.ask?.at {
                out.append(Notice(kind: .ask, line: RelayRules.askLine(minutes: ask.minutes)))
            }
            if let reply = after.reply, reply.at != before.reply?.at,
               let line = RelayRules.replyLine(text: reply.text) {
                out.append(Notice(kind: .reply, line: line))
            }
            if let shutdownAt = after.shutdownAt, shutdownAt != before.shutdownAt {
                out.append(Notice(kind: .shutdown, line: RelayRules.shutdownLine))
            }
            return out
        }
    }

    /// What the owner hears over time. Feed it one `Poll` per daemon call; it returns the notices to send.
    ///
    /// - The first answer after the relay starts is a silent baseline: an ask, a reply or a shutdown that
    ///   was already in the state is old news (the relay may have restarted at any time).
    /// - "Offline" needs `failuresBeforeOffline` unreachable polls in a row, and is said once. Any answer
    ///   at all, even an error status, ends the run: a daemon that answers is not offline.
    /// - "Online" is said once, on the first answer after an outage the relay announced or saw. An outage
    ///   that was already running when the relay started is not announced, but its end is.
    /// - The ask, reply and shutdown that appeared during an outage are compared with the last snapshot
    ///   from before it, and follow the "online" line.
    public struct DaemonWatch {
        public static let failuresBeforeOffline = 3

        public enum Poll: Equatable {
            case state(StateGlimpse)    // 200 with a JSON object
            case noState                // the daemon answered, but with no usable state (an error status, other content)
            case unreachable            // no answer at all: refused, reset, timed out
        }

        private enum Link { case unknown, online, offline }
        private var link = Link.unknown
        private var failures = 0
        private var last: StateGlimpse?

        public init() {}

        public var isOffline: Bool { link == .offline }

        public mutating func observe(_ poll: Poll) -> [Notice] {
            switch poll {
            case .unreachable:
                failures += 1
                guard failures >= DaemonWatch.failuresBeforeOffline, link != .offline else { return [] }
                let announce = link == .online
                link = .offline
                return announce ? [Notice(kind: .offline, line: RelayRules.offlineLine)] : []
            case .noState:
                failures = 0
                return answered()
            case .state(let now):
                failures = 0
                var out = answered()
                if let before = last { out += StateGlimpse.notices(from: before, to: now) }
                last = now
                return out
            }
        }

        private mutating func answered() -> [Notice] {
            let back = link == .offline
            link = .online
            return back ? [Notice(kind: .online, line: RelayRules.onlineLine)] : []
        }
    }

    /// A cap on lines sent per time window. The bot also carries the owner's other messages, and a
    /// runaway loop must not get it throttled by Telegram. `now` is seconds on a steady clock.
    public struct SendBudget {
        public let limit: Int
        public let window: Double
        private var stamps: [Double] = []

        public init(limit: Int = 30, window: Double = 3600) { self.limit = limit; self.window = window }

        /// True, and counted, when one more line may go out at `now`.
        public mutating func take(at now: Double) -> Bool {
            stamps.removeAll { now - $0 >= window || now < $0 }
            guard stamps.count < limit else { return false }
            stamps.append(now)
            return true
        }
    }

    /// The command line (after the interpreter) that sends `line` to the owner:
    /// `bridge.py send --instance exampleBot --text <line>`. One argument per element, no shell.
    public static func bridgeArguments(bridge: String, line: String) -> [String] {
        [bridge, "send", "--instance", telegramInstance, "--text", line]
    }

    /// True when the bridge's last output line is JSON with `"ok": true`. `bridge.py send` prints one such
    /// line and exits 0 even when Telegram refuses the message, so the exit code alone proves nothing.
    public static func bridgeDelivered(stdout: [UInt8]) -> Bool {
        struct Answer: Decodable { var ok: Bool? }
        guard let text = String(bytes: stdout, encoding: .utf8),
              let last = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).last,
              let answer = try? JSONDecoder().decode(Answer.self, from: Data(last.utf8)) else { return false }
        return answer.ok == true
    }
}
