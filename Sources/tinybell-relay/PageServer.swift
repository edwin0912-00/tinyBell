import Foundation
import Network
import TinyBellCore

// Serves the phone page (index.html, app.js, control.js, style.css, manifest.webmanifest, icon.png,
// apple-touch-icon.png) from a folder, and the phone's Mac-control API, which the relay forwards to
// the child Mac's daemon: GET /api/state, POST /api/cmd, GET /api/family, POST /api/family/cmd,
// POST /api/voice (a voice note, up to 2 MiB), GET /api/history (JSON) and GET /api/shot (a JPEG).
// It listens on 127.0.0.1 only: the phone
// reaches it through `tailscale serve` over HTTPS.
//
// Only the allow-listed names are ever read, and each request reads the file again, so a page edit
// shows up without restarting the relay. Legacy control routes honor TINYBELL_NO_KEY; the private
// family routes always need the RELAY token in X-TinyBell-Token. The relay adds the DAEMON token on
// the way out. Neither token is logged or sent back. The decisions
// (routes, token check, body limits, error bodies) are pure code in TinyBellCore/RelayRules.swift.

/// What /api needs. `daemon == nil` means no daemon was configured: /api answers 503.
struct PhoneAPI {
    let relayToken: String
    let daemon: DaemonProxy?
    var tunnel: AgentTunnel? { daemon?.tunnel }
}

/// The daemon's answer, or the reason there was none.
enum DaemonAnswer {
    case reply(status: Int, body: [UInt8])
    case unreachable(code: Int)            // NSURLError code, for the log line only
}

/// Forwards the phone's calls, and the notifier's state poll, to the child Mac's daemon with the daemon's own token.
final class DaemonProxy {
    private let base: URL
    let token: String                   // also what the child's Mac shows on /agent/* (AgentTunnel)
    let tunnel = AgentTunnel()          // used instead of the LAN hop while the Mac polls in
    private let quick: URLSession       // state, command: RelayRules.quickUpstreamSeconds
    private let slow: URLSession        // voice, history, screenshot: RelayRules.slowUpstreamSeconds

    /// Refuses every redirect. URLSession would otherwise repeat the request, token header included,
    /// at whatever address the answer names.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    init(base: URL, token: String) {
        self.base = base
        self.token = token
        self.quick = DaemonProxy.makeSession(seconds: RelayRules.quickUpstreamSeconds)
        self.slow = DaemonProxy.makeSession(seconds: RelayRules.slowUpstreamSeconds)
    }

    private static func makeSession(seconds: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = seconds
        config.timeoutIntervalForResource = seconds                         // hard limit for the whole call
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = [:]                              // a LAN peer: never through a system proxy
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// `contentType` is the Content-Type of a forwarded body (RelayRules.upstreamContentType decides it).
    /// `completion` runs on a URLSession queue, exactly once.
    func send(_ route: RelayRules.APIRoute, body: [UInt8] = [], contentType: String? = nil,
              completion: @escaping (DaemonAnswer) -> Void) {
        if tunnel.isOnline {
            tunnel.enqueue(route, body: body, contentType: route.hasBody ? (contentType ?? "application/json") : nil,
                           completion: completion)
            return
        }
        guard let url = RelayRules.upstreamURL(base: base, route: route) else {
            completion(.unreachable(code: URLError.badURL.rawValue)); return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                                 timeoutInterval: route.upstreamSeconds)
        request.httpMethod = route.method
        request.setValue(token, forHTTPHeaderField: "X-TinyBell-Token")
        request.setValue(route == .shot ? "image/jpeg" : "application/json", forHTTPHeaderField: "Accept")
        if route.hasBody {
            request.setValue(contentType ?? "application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body)
        }
        let session = route.upstreamSeconds > RelayRules.quickUpstreamSeconds ? slow : quick
        session.dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.unreachable(code: (error as NSError).code))
            } else if let http = response as? HTTPURLResponse {
                completion(.reply(status: http.statusCode, body: [UInt8](data ?? Data())))
            } else {
                completion(.unreachable(code: URLError.badServerResponse.rawValue))
            }
        }.resume()
    }
}

final class PageServer {
    /// Set once by main.swift before the relay starts (Relay.swift builds this object and is not
    /// changed), read only on the relay queue afterwards. nil denies every /api call.
    static var noKey = false
    static var phoneAPI: PhoneAPI?

    private let dir: URL
    private let q: DispatchQueue
    private let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    init(dir: URL, queue: DispatchQueue) {
        self.dir = dir
        self.q = queue
    }

    private final class Exchange {
        let conn: NWConnection
        var buffer: [UInt8] = []
        var head: RelayRules.HTTPHead?          // set once the request head is parsed; later bytes are body
        var bodyStart = 0                       // index in `buffer` where the body begins
        var call: (route: RelayRules.APIRoute, bodyLength: Int)?   // an API call that waits for its body
        var agentReply: (id: Int, status: Int, bodyLength: Int)?  // the child's Mac posting a result (AgentTunnel)
        var daemon: DaemonProxy?
        var inFlight = false                    // the daemon call runs; its reply comes later
        var replied = false
        var closed = false
        var deadline = DispatchTime.now() + RelayLimits.handshakeSeconds   // the whole request must have arrived by then
        init(_ conn: NWConnection) { self.conn = conn }
        func close() {
            guard !closed else { return }
            closed = true
            conn.cancel()
        }
    }

    func serve(_ conn: NWConnection) {
        let x = Exchange(conn)
        conn.stateUpdateHandler = { [weak x] state in
            switch state {
            case .failed, .cancelled, .waiting: x?.close()
            default: break
            }
        }
        conn.start(queue: q)
        // The client must finish its request in time (a voice upload gets longer, see `advance`). Once
        // the daemon call runs it has its own limit (RelayRules.APIRoute.upstreamSeconds), and a sent
        // reply is closed by the grace timer in reply().
        watchDeadline(x)
        read(x)
    }

    /// Closes the connection when the request is still incomplete at `x.deadline`. The deadline can move
    /// (a voice upload is given `RelayLimits.uploadSeconds`), so the timer looks again when it fires early.
    private func watchDeadline(_ x: Exchange) {
        q.asyncAfter(deadline: x.deadline) { [weak self, weak x] in
            guard let self = self, let x = x, !x.inFlight, !x.replied else { return }
            if DispatchTime.now() < x.deadline { self.watchDeadline(x); return }
            x.close()
        }
    }

    private func read(_ x: Exchange) {
        x.conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [self] data, _, isComplete, error in
            if !x.replied, !x.inFlight, let data = data {
                x.buffer.append(contentsOf: data)
                advance(x)
            }
            if error != nil { x.close(); return }
            if isComplete {
                if !x.inFlight || x.replied { x.close() }       // a running daemon call still owns the reply
                return
            }
            read(x)                                  // keep reading so the client's FIN is seen
        }
    }

    /// Runs on every chunk of request bytes until the request is answered or handed to the daemon.
    private func advance(_ x: Exchange) {
        if x.head == nil {
            guard let end = RelayRules.headEnd(in: x.buffer) else {
                if x.buffer.count > RelayRules.maxHeadBytes { reply(x, status: 431) }
                return
            }
            guard let head = RelayRules.parseHead(Array(x.buffer[0..<end])) else { reply(x, status: 400); return }
            x.head = head
            x.bodyStart = end
            let api = PageServer.phoneAPI
            if RelayRules.pathOnly(head.target).hasPrefix("/agent/") {
                agentHead(x, head, api)
                guard x.agentReply != nil else { return }   // a reply body may already be in the buffer
            } else {
            switch RelayRules.apiDecision(head, relayToken: api?.relayToken ?? "",
                                          daemonConfigured: api?.daemon != nil, noKey: PageServer.noKey) {
            case .notAPI:
                serveFile(x, head)
                return
            case .reject(let status, let error):
                // A wrong token waits a second: guessing over the public address gets slow.
                let wait: Double = status == 403 ? 1 : 0
                x.inFlight = true
                q.asyncAfter(deadline: .now() + wait) { [self] in
                    replyAPI(x, head, status: status, body: RelayRules.apiErrorBody(error), source: "relay")
                }
                return
            case .forward(let route, let bodyLength):
                x.call = (route, bodyLength)
                x.daemon = api?.daemon
                // Up to 2 MiB from a phone on a mobile link: more time than a 30-byte command needs.
                if route == .voice { x.deadline = DispatchTime.now() + RelayLimits.uploadSeconds }
            }
            }
        }
        if let r = x.agentReply, !x.inFlight, x.buffer.count - x.bodyStart >= r.bodyLength {
            x.inFlight = true
            PageServer.phoneAPI?.tunnel?.complete(id: r.id, status: r.status,
                                                  body: Array(x.buffer[x.bodyStart..<(x.bodyStart + r.bodyLength)]))
            x.buffer = []
            reply(x, status: 204)
            return
        }
        guard let call = x.call, let head = x.head, !x.inFlight,
              x.buffer.count - x.bodyStart >= call.bodyLength else { return }
        guard let daemon = x.daemon else {
            replyAPI(x, head, status: 503, body: RelayRules.apiErrorBody("not-configured"), source: "relay")
            return
        }
        x.inFlight = true
        let body = Array(x.buffer[x.bodyStart..<(x.bodyStart + call.bodyLength)])
        x.buffer = []                                // a 2 MiB voice note is held once, not twice, while the daemon works
        if case .reject(let status, let error) = RelayRules.apiPayloadDecision(route: call.route, body: body) {
            replyAPI(x, head, status: status, body: RelayRules.apiErrorBody(error), source: "relay")
            return
        }
        let type = RelayRules.upstreamContentType(route: call.route, phoneValue: head.headers["content-type"])
        daemon.send(call.route, body: body, contentType: type) { [self] answer in
            q.async { [self] in
                switch answer {
                case .reply(let status, let upstream):
                    let typed = RelayRules.apiAnswer(route: call.route, upstreamStatus: status, body: upstream)
                    replyAPI(x, head, status: status, contentType: typed.contentType, body: typed.body, source: "daemon")
                case .unreachable(let code):
                    replyAPI(x, head, status: 502, body: RelayRules.apiErrorBody("mac-offline"),
                             source: "net", errorCode: code)
                }
            }
        }
    }

    /// /agent/poll and /agent/reply from the child's Mac (AgentTunnel), with the daemon token.
    private func agentHead(_ x: Exchange, _ head: RelayRules.HTTPHead, _ api: PhoneAPI?) {
        guard let daemon = api?.daemon, head.method == "POST",
              RelayRules.tokenMatches(head.headers["x-tinybell-token"] ?? "", expected: daemon.token) else {
            x.inFlight = true
            q.asyncAfter(deadline: .now() + 1) { [self] in reply(x, status: 403) }
            return
        }
        switch RelayRules.pathOnly(head.target) {
        case "/agent/poll":
            x.inFlight = true
            daemon.tunnel.poll { [self] job in
                q.async { [self] in
                    guard let job = job else { reply(x, status: 204); return }
                    var extra = "X-Job-Id: \(job.id)\r\nX-Job-Method: \(job.route.method)\r\n"
                        + "X-Job-Path: \(job.route.upstreamPath)\r\n"
                    if let type = job.contentType { extra += "X-Job-Type: \(type)\r\n" }
                    reply(x, status: 200, contentType: "application/octet-stream", body: job.body, extraHeaders: extra)
                }
            }
        case "/agent/reply":
            guard let id = head.headers["x-job-id"].flatMap({ Int($0) }),
                  let status = head.headers["x-job-status"].flatMap({ Int($0) }),
                  let length = head.headers["content-length"].flatMap({ Int($0) }),
                  length >= 0, length <= AgentTunnel.maxReplyBytes else { reply(x, status: 400); return }
            x.agentReply = (id, status, length)
            x.deadline = DispatchTime.now() + RelayLimits.uploadSeconds
        default:
            reply(x, status: 404)
        }
    }

    private func serveFile(_ x: Exchange, _ head: RelayRules.HTTPHead) {
        guard head.method == "GET" || head.method == "HEAD" else { reply(x, status: 405); return }
        guard let file = RelayRules.staticFile(forTarget: head.target),
              let body = try? Data(contentsOf: dir.appendingPathComponent(file.name)) else {
            reply(x, status: 404); return
        }
        reply(x, status: 200, contentType: file.contentType, body: [UInt8](body), headOnly: head.method == "HEAD")
    }

    /// One JSON reply for an /api request and one log line: method, path (no query), status, who decided it
    /// (relay = refused here, daemon = the daemon's own status, net = the daemon was not reachable). No bodies, no tokens.
    private func replyAPI(_ x: Exchange, _ head: RelayRules.HTTPHead, status: Int, contentType: String = "application/json",
                          body: [UInt8], source: String, errorCode: Int? = nil) {
        guard !x.replied else { return }
        let method = RelayRules.printable(head.method, limit: 8)
        let path = RelayRules.printable(RelayRules.pathOnly(head.target), limit: 64)
        let failure = errorCode.map { " err=\($0)" } ?? ""
        let line = "\(stamp.string(from: Date())) api method=\(method) path=\(path) status=\(status) src=\(source)\(failure)\n"
        FileHandle.standardError.write(Data(line.utf8))
        reply(x, status: status, contentType: contentType, body: body, headOnly: head.method == "HEAD")
    }

    private func reply(_ x: Exchange, status: Int, contentType: String = "text/plain; charset=utf-8",
                       body: [UInt8]? = nil, headOnly: Bool = false, extraHeaders: String = "") {
        guard !x.replied else { return }
        x.replied = true
        // 204 carries no body: through Funnel (HTTP/2) a body there breaks the stream.
        let payload = status == 204 ? [] : body ?? Array((status == 200 ? "" : RelayRules.reasonPhrase(status) + "\n").utf8)
        var out = Array(("HTTP/1.1 \(status) \(RelayRules.reasonPhrase(status))\r\n"
            + "Content-Type: \(contentType)\r\nContent-Length: \(payload.count)\r\n"
            + "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
            + extraHeaders + "Connection: close\r\n\r\n").utf8)
        if !headOnly { out += payload }
        x.conn.send(content: Data(out), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
        q.asyncAfter(deadline: .now() + RelayLimits.closeGraceSeconds) { x.close() }
    }
}
