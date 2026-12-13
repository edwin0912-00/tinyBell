import Foundation
import Network
import TinyBellCore

// The walkie-talkie relay of docs/intercom-protocol.md. It forwards messages
// between the one "parent" connection and the one "child" connection and
// nothing else: no recording, no message content in any log, only
// connect/disconnect lines (role and time) on stderr.
//
// All state lives on one serial queue, so there are no locks. The pure rules
// (routing, handshake, framing, seats) are in TinyBellCore/RelayRules.swift
// and are unit-tested there.

enum RelayLimits {
    static let handshakeSeconds = 10.0       // a client must finish its HTTP head in this time
    static let uploadSeconds = 30.0          // a voice note (POST /api/voice, up to 2 MiB) must have arrived in full by then
    static let closeGraceSeconds = 2.0       // wait this long for the peer's FIN after ours
    static let pingSeconds = 25.0            // relay pings each seat this often (keeps NAT and proxies awake)
    static let deadSeconds = 75.0            // no byte for three pings: the link is dead
    static let maxPendingHandshakes = 64
    static let maxBacklogBytes = 32_768      // unsent bytes to one receiver (about 1 s of speech); above this audio frames are dropped
}

/// One accepted TCP connection on the WebSocket port. It starts as an HTTP
/// request and becomes a WebSocket after the handshake.
final class Session {
    let conn: NWConnection
    var role: Party?
    var registered = false          // holds a seat in `slots`
    var ended = false
    var inHandshake = true          // counted in `pendingHandshakes`
    var head: [UInt8] = []
    var upgraded = false
    var reader = WebSocketReader()
    var pendingBytes = 0
    var lastRx = ProcessInfo.processInfo.systemUptime

    init(_ conn: NWConnection) { self.conn = conn }
}

final class Relay {
    private let q: DispatchQueue
    private let token: String
    private let wsPort: UInt16
    private let pagePort: UInt16
    private let page: PageServer
    private var slots = RelaySlots<Session>()
    private var pendingHandshakes = 0
    private var listeners: [NWListener] = []
    private var heartbeat: DispatchSourceTimer?
    private let stamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// No-key mode: a parent connection gets the relay token put in for it. Other roles are untouched.
    static func keyedParent(_ target: String, _ token: String) -> String {
        guard var c = URLComponents(string: target),
              c.queryItems?.contains(where: { $0.name == "role" && $0.value == "parent" }) == true else { return target }
        c.queryItems = (c.queryItems ?? []).filter { $0.name != "token" } + [URLQueryItem(name: "token", value: token)]
        return c.string ?? target
    }

    init(token: String, pageDir: URL, wsPort: UInt16, pagePort: UInt16) {
        let queue = DispatchQueue(label: "tinybell.relay")
        self.q = queue
        self.token = token
        self.wsPort = wsPort
        self.pagePort = pagePort
        self.page = PageServer(dir: pageDir, queue: queue)
    }

    func start() {
        q.async { [self] in
            // Small audio frames: no Nagle delay. Keepalive drops a vanished client within about a minute.
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 30
            tcp.keepaliveInterval = 10
            tcp.keepaliveCount = 3
            let wsParams = NWParameters(tls: nil, tcp: tcp)
            wsParams.allowLocalEndpointReuse = true
            listen(wsParams, port: wsPort, name: "websocket") { [self] in accept($0) }

            // The phone page is reached only through `tailscale serve`, so it binds to loopback.
            let pageParams = NWParameters.tcp
            pageParams.allowLocalEndpointReuse = true
            pageParams.requiredLocalEndpoint = NWEndpoint.hostPort(
                host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: pagePort)!)
            listen(pageParams, port: nil, name: "page") { [self] in page.serve($0) }

            let timer = DispatchSource.makeTimerSource(queue: q)
            timer.schedule(deadline: .now() + RelayLimits.pingSeconds, repeating: RelayLimits.pingSeconds)
            timer.setEventHandler { [self] in beat() }
            timer.resume()
            heartbeat = timer
        }
    }

    private func listen(_ parameters: NWParameters, port: UInt16?, name: String,
                        onConnection: @escaping (NWConnection) -> Void) {
        do {
            let listener: NWListener
            if let port = port {
                listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            } else {
                listener = try NWListener(using: parameters)
            }
            listener.newConnectionHandler = onConnection
            // A failed bind (address in use) arrives as .failed: exit so launchd restarts us. .waiting
            // only means "no network path yet" and clears by itself, so it is reported and not fatal.
            listener.stateUpdateHandler = { state in
                switch state {
                case .failed(let error):
                    fatal("\(name) listener failed: \(error)")
                case .waiting(let error):
                    FileHandle.standardError.write(Data("tinybell-relay: \(name) listener waiting: \(error)\n".utf8))
                default: break
                }
            }
            listener.start(queue: q)
            listeners.append(listener)
        } catch {
            fatal("cannot listen (\(name)): \(error)")
        }
    }

    // MARK: connections

    private func accept(_ conn: NWConnection) {
        guard pendingHandshakes < RelayLimits.maxPendingHandshakes else { conn.cancel(); return }
        pendingHandshakes += 1
        let s = Session(conn)
        conn.stateUpdateHandler = { [weak self, weak s] state in
            guard let self = self, let s = s else { return }
            switch state {
            case .failed, .cancelled, .waiting: self.end(s)
            default: break
            }
        }
        conn.start(queue: q)
        q.asyncAfter(deadline: .now() + RelayLimits.handshakeSeconds) { [weak self, weak s] in
            guard let self = self, let s = s, !s.upgraded else { return }
            self.end(s)
        }
        receive(s)
    }

    private func receive(_ s: Session) {
        s.conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data = data, !data.isEmpty {
                s.lastRx = ProcessInfo.processInfo.systemUptime
                if !s.ended { ingest(s, [UInt8](data)) }
            }
            if error != nil || isComplete {      // the peer closed, or the socket died
                end(s)
                s.conn.cancel()
                return
            }
            receive(s)
        }
    }

    private func ingest(_ s: Session, _ bytes: [UInt8]) {
        if s.upgraded {
            handle(s, s.reader.feed(bytes))
            return
        }
        s.head.append(contentsOf: bytes)
        guard let end = RelayRules.headEnd(in: s.head) else {
            if s.head.count > RelayRules.maxHeadBytes { self.end(s, sending: RelayRules.refusal(status: 431)) }
            return
        }
        let headBytes = Array(s.head[0..<end])
        let rest = Array(s.head[end...])
        s.head = []
        guard let head = RelayRules.parseHead(headBytes) else {
            self.end(s, sending: RelayRules.refusal(status: 400)); return
        }
        switch RelayRules.admit(target: PageServer.noKey ? Relay.keyedParent(head.target, token) : head.target,
                                expectedToken: token) {
        case .reject(let status):
            self.end(s, sending: RelayRules.refusal(status: status))
        case .accept(let role):
            guard let key = RelayRules.upgradeKey(head) else {
                self.end(s, sending: RelayRules.refusal(status: 400)); return
            }
            upgrade(s, role: role, key: key)
            if !rest.isEmpty { handle(s, s.reader.feed(rest)) }
        }
    }

    private func upgrade(_ s: Session, role: Party, key: String) {
        s.upgraded = true
        s.role = role
        leaveHandshake(s)
        rawSend(s, RelayRules.handshakeResponse(forClientKey: key))       // the 101 goes before any frame
        let old = slots.attach(s, as: role)
        s.registered = true
        log("connect", role)
        // The newcomer learns whether its peer is here; the peer learns the newcomer arrived.
        let other = RelayRules.peer(of: role)
        sendText(s, RelayRules.peerFrame(online: slots.current(other) != nil))
        if let peer = slots.current(other) { sendText(peer, RelayRules.peerFrame(online: true)) }
        if let old = old {
            end(old, sending: WebSocketWire.closeFrame(code: RelayRules.replacedCloseCode, reason: "replaced"))
        }
    }

    // MARK: messages

    private func handle(_ s: Session, _ events: [WebSocketEvent]) {
        for event in events {
            if s.ended { return }
            switch event {
            case .text(let payload): forward(from: s, opcode: WebSocketWire.text, payload)
            case .binary(let payload): forward(from: s, opcode: WebSocketWire.binary, payload)
            case .ping(let payload): rawSend(s, WebSocketWire.encode(opcode: WebSocketWire.pong, payload: payload))
            case .pong: break
            case .close: end(s, sending: WebSocketWire.closeFrame(code: 1000))
            case .failure(let code): end(s, sending: WebSocketWire.closeFrame(code: code))
            }
        }
    }

    /// Unchanged, text as text and binary as binary, to the other role. Never inspected, never logged.
    private func forward(from s: Session, opcode: UInt8, _ payload: [UInt8]) {
        guard let role = s.role, slots.current(role) === s,                 // a replaced connection is silent
              let dest = slots.current(RelayRules.peer(of: role)) else { return }
        if opcode == WebSocketWire.binary && dest.pendingBytes > RelayLimits.maxBacklogBytes {
            return                                                         // live audio: drop, never queue
        }
        rawSend(dest, WebSocketWire.encode(opcode: opcode, payload: payload))
    }

    private func sendText(_ s: Session, _ text: String) {
        rawSend(s, WebSocketWire.encode(opcode: WebSocketWire.text, payload: Array(text.utf8)))
    }

    private func rawSend(_ s: Session, _ bytes: [UInt8], fin: Bool = false) {
        s.pendingBytes += bytes.count
        s.conn.send(content: Data(bytes), contentContext: fin ? .finalMessage : .defaultMessage,
                    isComplete: true, completion: .contentProcessed { [self] error in
            s.pendingBytes -= bytes.count
            if error != nil { end(s) }
        })
    }

    // MARK: leaving

    private func leaveHandshake(_ s: Session) {
        if s.inHandshake { s.inHandshake = false; pendingHandshakes -= 1 }
    }

    /// Finish a connection once. A registered one frees its seat (only if it still holds it) and,
    /// if so, tells the other role. With `closing` bytes the socket is shut down politely first.
    private func end(_ s: Session, sending closing: [UInt8]? = nil) {
        guard !s.ended else { return }
        s.ended = true
        leaveHandshake(s)
        if s.registered, let role = s.role {
            log("disconnect", role)
            if slots.detach(s, from: role), let peer = slots.current(RelayRules.peer(of: role)) {
                sendText(peer, RelayRules.peerFrame(online: false))
            }
        }
        if let closing = closing, case .ready = s.conn.state {
            rawSend(s, closing, fin: true)
            q.asyncAfter(deadline: .now() + RelayLimits.closeGraceSeconds) { s.conn.cancel() }
        } else {
            s.conn.cancel()
        }
    }

    /// Ping both seats; drop a seat that has been silent for three pings.
    private func beat() {
        let now = ProcessInfo.processInfo.systemUptime
        for role in [Party.parent, Party.child] {
            guard let s = slots.current(role) else { continue }
            if now - s.lastRx > RelayLimits.deadSeconds {
                end(s, sending: WebSocketWire.closeFrame(code: 1001, reason: "timeout"))
            } else {
                rawSend(s, WebSocketWire.encode(opcode: WebSocketWire.ping, payload: []))
            }
        }
    }

    private func log(_ event: String, _ role: Party) {
        FileHandle.standardError.write(Data("\(stamp.string(from: Date())) \(event) role=\(role.rawValue)\n".utf8))
    }
}

func fatal(_ message: String) -> Never {
    FileHandle.standardError.write(Data("tinybell-relay: \(message)\n".utf8))
    exit(1)
}
