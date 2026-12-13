#if canImport(AppKit)
import AppKit
import AVFoundation
import Foundation
import TinyBellCore

// Real audio for the walkie-talkie: one WebSocket to the the home server relay
// (docs/intercom-protocol.md). Control signals travel as text (IntercomSignal
// JSON); audio travels as binary frames of raw 16 kHz mono signed 16-bit
// little-endian PCM.
//
// The consent boundary holds here as well as in IntercomSession:
//   - The microphone is touched in exactly one place, IntercomCapture.start,
//     reached only from startCapture(). The screen agent wires startCapture()
//     to IntercomOverlay.micDidOpen (call accepted AND the child holding
//     push-to-talk), and startCapture() refuses unless `micPermit` agrees.
//   - No message from the relay can call startCapture().
//   - The capture gate closes BEFORE the microphone is torn down, and every
//     frame is re-checked against the gate right before the network, so not
//     one frame leaves after release.
//   - Inbound audio plays only while the call is live and is dropped otherwise.
//   - Audio exists only in memory, in 40 ms frames. No file, no recording.
//
// Video pictures (docs/intercom-protocol.md, "Video") ride the same link as
// `frame` text messages, next to the `video` on/off signal. This file never
// touches the camera (that is Camera.swift, started only by the overlay on the
// child's own tap): it carries what the overlay hands it and shows what arrives.
// At most two pictures wait on the socket at a time; a slow link drops the
// newest, it never builds a queue. A picture is never written to a log.

// MARK: - Wire format

/// Signed 16-bit little-endian PCM, mono, 16 kHz.
enum PCM16 {
    static let sampleRate: Double = 16_000

    /// Decode wire bytes into `out` as floats in -1...1. Writes at most
    /// `count` samples and never past the end of `data` (an odd trailing byte
    /// is ignored). Returns the number of samples written.
    @discardableResult
    static func fill(_ out: UnsafeMutablePointer<Float>, from data: Data, count: Int) -> Int {
        let n = min(count, data.count / 2)
        guard n > 0 else { return 0 }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<n {
                let v = UInt16(raw[2 * i]) | (UInt16(raw[2 * i + 1]) << 8)
                out[i] = Float(Int16(bitPattern: v)) / 32768
            }
        }
        return n
    }

    /// Encode samples as little-endian wire bytes, whatever the host order.
    static func bytes(_ samples: ArraySlice<Int16>) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            var o = 0
            for s in samples {
                let v = UInt16(bitPattern: s)
                raw[o] = UInt8(v & 0xff)
                raw[o + 1] = UInt8(v >> 8)
                o += 2
            }
        }
        return data
    }
}

// MARK: - Config

/// `/Library/Application Support/tinybell/intercom.json`:
/// {"url":"ws://home-hub.local:8898/ws","token":"..."}
struct IntercomConfig: Decodable {
    let url: String
    let token: String

    static let path = "/Library/Application Support/tinybell/intercom.json"

    enum Load {
        case missing
        case invalid(String)
        case ok(IntercomConfig)
    }

    static func load(path: String = IntercomConfig.path) -> Load {
        guard FileManager.default.fileExists(atPath: path) else { return .missing }
        guard let data = FileManager.default.contents(atPath: path) else {
            return .invalid("cannot read the file")
        }
        guard let cfg = try? JSONDecoder().decode(IntercomConfig.self, from: data) else {
            return .invalid("not JSON with \"url\" and \"token\"")
        }
        guard !cfg.token.isEmpty else { return .invalid("empty token") }
        guard cfg.connectURL != nil else { return .invalid("url must be ws:// or wss:// with a host") }
        return .ok(cfg)
    }

    /// The URL to dial: the configured one plus `role=child&token=...`. It
    /// carries the secret, so it must never be logged. Use `target` for logs.
    var connectURL: URL? {
        guard var parts = URLComponents(string: url),
              let scheme = parts.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              let host = parts.host, !host.isEmpty else { return nil }
        var items = (parts.queryItems ?? []).filter { $0.name != "role" && $0.name != "token" }
        items.append(URLQueryItem(name: "role", value: "child"))
        items.append(URLQueryItem(name: "token", value: token))
        parts.queryItems = items
        return parts.url
    }

    /// host:port/path, with no query and so no token. Safe for logs.
    var target: String {
        guard let parts = URLComponents(string: url) else { return "?" }
        let port = parts.port.map { ":\($0)" } ?? ""
        return "\(parts.host ?? "?")\(port)\(parts.path)"
    }
}

// MARK: - Capture (microphone to 16 kHz frames)

/// Cuts microphone tap buffers into 40 ms frames of 16 kHz mono Int16. It runs
/// on the tap thread only and lives for one push-to-talk press.
final class CaptureConverter {
    /// 40 ms at 16 kHz = 640 samples = 1280 bytes.
    static let frameSamples = 640

    private let converter: AVAudioConverter
    private let mono: AVAudioFormat
    private let target: AVAudioFormat
    private var monoBuffer: AVAudioPCMBuffer?
    private var pending: [Int16] = []

    /// `hardware` is the input node's format. Nil when it cannot be converted.
    init?(hardware: AVAudioFormat) {
        guard hardware.sampleRate > 0, hardware.channelCount > 0,
              hardware.commonFormat == .pcmFormatFloat32,
              !hardware.isInterleaved || hardware.channelCount == 1,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hardware.sampleRate,
                                       channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: PCM16.sampleRate,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: mono, to: target) else { return nil }
        self.mono = mono
        self.target = target
        self.converter = converter
        pending.reserveCapacity(CaptureConverter.frameSamples * 8)
    }

    /// Feed one tap buffer; get back zero or more complete 40 ms frames. Any
    /// remainder waits for the next buffer and is dropped with the converter.
    func process(_ buffer: AVAudioPCMBuffer) -> [Data] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let src = buffer.floatChannelData else { return [] }

        // Mix every channel down to one by averaging.
        if monoBuffer == nil || Int(monoBuffer!.frameCapacity) < frames {
            monoBuffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(max(frames, 4096)))
        }
        guard let input = monoBuffer, let dst = input.floatChannelData?[0] else { return [] }
        if channels == 1 {
            memcpy(dst, src[0], frames * MemoryLayout<Float>.size)
        } else {
            let scale = 1 / Float(channels)
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += src[c][i] }
                dst[i] = sum * scale
            }
        }
        input.frameLength = AVAudioFrameCount(frames)

        // Resample to 16 kHz and pack as Int16.
        let capacity = AVAudioFrameCount(Double(frames) * PCM16.sampleRate / mono.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return [] }
        var supplied = false
        var failure: NSError?
        let status = converter.convert(to: out, error: &failure) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error { return [] }
        if let samples = out.int16ChannelData?[0], out.frameLength > 0 {
            pending.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(out.frameLength)))
        }

        var frames40: [Data] = []
        while pending.count >= CaptureConverter.frameSamples {
            frames40.append(PCM16.bytes(pending[0..<CaptureConverter.frameSamples]))
            pending.removeFirst(CaptureConverter.frameSamples)
        }
        return frames40
    }
}

/// The only code that touches the microphone. `begin()` opens the capture gate
/// and starts the mic; `end()` closes the gate first, then releases the mic.
/// Nothing here writes audio anywhere except to `onFrame`.
final class IntercomCapture {
    /// One 40 ms frame, and the ticket of the press that produced it. Called
    /// on the tap thread. Re-check `isOpen(ticket)` before using the frame.
    var onFrame: ((Data, Int) -> Void)?

    private let queue = DispatchQueue(label: "tinybell.intercom.capture")
    private let lock = NSLock()
    private var gateOpen = false
    private var ticket = 0
    // Touched only on `queue`.
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?

    /// True while the press that was issued `ticket` is still held.
    func isOpen(_ ticket: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return gateOpen && self.ticket == ticket
    }

    /// Open the gate and start the microphone. Call only when the session
    /// reports the mic open.
    func begin() {
        lock.lock()
        gateOpen = true
        ticket += 1
        let mine = ticket
        lock.unlock()
        queue.async { [self] in
            guard isOpen(mine) else { return }   // released before the engine started
            start(mine)
        }
    }

    /// Close the gate at once, so nothing more is sent, then release the mic.
    func end() {
        lock.lock()
        gateOpen = false
        ticket += 1
        lock.unlock()
        queue.async { [self] in teardown() }
    }

    // Everything below runs on `queue`.

    private func start(_ mine: Int) {
        teardown()   // never two engines
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        guard status == .authorized else {
            log("intercom: capture refused, microphone permission is \(status.rawValue) (3 = allowed)")
            return
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hardware = input.outputFormat(forBus: 0)
        guard let converter = CaptureConverter(hardware: hardware) else {
            log("intercom: capture refused, unusable input format (\(hardware.sampleRate) Hz, \(hardware.channelCount) ch)")
            return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { [weak self] buffer, _ in
            guard let self = self, self.isOpen(mine) else { return }
            for frame in converter.process(buffer) {
                guard self.isOpen(mine) else { return }
                self.onFrame?(frame, mine)
            }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            log("intercom: capture failed to start (\((error as NSError).domain) \((error as NSError).code))")
            return
        }
        self.engine = engine
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                guard let self = self, self.engine === engine else { return }
                log("intercom: input device changed")
                self.teardown()
                if self.isOpen(mine) { self.start(mine) }
            }
        }
        if !isOpen(mine) { teardown() }   // released while the engine was starting
    }

    private func teardown() {
        if let o = observer {
            NotificationCenter.default.removeObserver(o)
            observer = nil
        }
        if let e = engine {
            e.inputNode.removeTap(onBus: 0)
            e.stop()
            engine = nil
        }
    }
}

// MARK: - Playback (16 kHz frames to the speaker)

/// Plays the parent's voice. Audio is accepted only while `setOpen(true)`; at
/// any other time `enqueue` drops it. The player node is connected at the wire
/// format (16 kHz mono float), so every buffer matches the node exactly and the
/// mixer resamples to whatever the output device runs at.
final class IntercomPlayer {
    private static let prebuffer = 1_280          // 80 ms of audio before play starts
    private static let startAfter: TimeInterval = 0.12

    private let queue = DispatchQueue(label: "tinybell.intercom.play")
    // Everything below is touched only on `queue`.
    private var open = false
    private var epoch = 0
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var observer: NSObjectProtocol?
    private var queued = 0                         // samples scheduled and not yet played out
    private var playing = false
    private var startWork: DispatchWorkItem?
    private var lastStartError = Date.distantPast      // last time a failed start was logged
    private var lastStartAttempt = Date.distantPast    // last failed start, throttles retries

    /// Open or close the gate. Closing stops playback and frees the speaker.
    func setOpen(_ on: Bool) {
        queue.async { [self] in
            guard on != open else { return }
            open = on
            if on { _ = ensureEngine() } else { teardown() }
        }
    }

    /// Queue wire bytes for playback. Dropped unless the gate is open.
    func enqueue(_ pcm: Data) {
        queue.async { [self] in
            guard open else { return }             // the call is not live: drop
            let n = pcm.count / 2
            guard n > 0, ensureEngine(), let node = node, let format = format,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)),
                  let channel = buffer.floatChannelData?[0] else { return }
            buffer.frameLength = AVAudioFrameCount(PCM16.fill(channel, from: pcm, count: n))
            let mine = epoch
            node.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.queue.async { self?.played(n, epoch: mine) }
            }
            queued += n
            if !playing { startOrWait(node) }
        }
    }

    private func ensureEngine() -> Bool {
        if engine != nil { return true }
        guard Date().timeIntervalSince(lastStartAttempt) > 2 else { return false }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PCM16.sampleRate,
                                         channels: 1, interleaved: false) else { return false }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            lastStartAttempt = Date()
            if Date().timeIntervalSince(lastStartError) > 30 {
                lastStartError = Date()
                log("intercom: playback engine failed to start (\((error as NSError).domain) \((error as NSError).code))")
            }
            return false
        }
        self.engine = engine
        self.node = node
        self.format = format
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                guard let self = self, self.engine === engine else { return }
                log("intercom: output device changed")
                self.teardown()
                if self.open { _ = self.ensureEngine() }
            }
        }
        return true
    }

    // Start once 80 ms is queued, or 120 ms after the first frame, so network
    // jitter does not turn into clicks.
    private func startOrWait(_ node: AVAudioPlayerNode) {
        if queued >= IntercomPlayer.prebuffer {
            begin(node)
        } else if startWork == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.startWork = nil
                if self.open, !self.playing, self.queued > 0, let node = self.node { self.begin(node) }
            }
            startWork = work
            queue.asyncAfter(deadline: .now() + IntercomPlayer.startAfter, execute: work)
        }
    }

    private func begin(_ node: AVAudioPlayerNode) {
        startWork?.cancel()
        startWork = nil
        // play() on a stopped engine raises an exception. Frames stay queued and
        // the next one retries, once the configuration-change handler has rebuilt it.
        guard engine?.isRunning == true else { return }
        node.play()
        playing = true
    }

    // A buffer finished playing out. When the queue runs dry, pause so the
    // next burst is buffered again instead of starting on a single frame.
    private func played(_ samples: Int, epoch mine: Int) {
        guard mine == epoch else { return }
        queued = max(0, queued - samples)
        if queued == 0, playing {
            node?.pause()
            playing = false
        }
    }

    private func teardown() {
        startWork?.cancel()
        startWork = nil
        epoch += 1
        queued = 0
        playing = false
        if let o = observer {
            NotificationCenter.default.removeObserver(o)
            observer = nil
        }
        node?.stop()
        engine?.stop()
        node = nil
        engine = nil
        format = nil
    }
}

// MARK: - Relay link

/// The WebSocket link to the the home server relay, plus the audio in both directions.
/// All callbacks arrive on the main thread.
final class IntercomTransport: NSObject, URLSessionWebSocketDelegate {
    /// A control signal from the parent.
    var onSignal: ((IntercomSignal) -> Void)?
    /// The relay says the parent connected (true) or left (false).
    var onPeer: ((Bool) -> Void)?
    /// The link to the relay came up (true) or was lost (false).
    var onLink: ((Bool) -> Void)?
    /// A second, independent check read on the main thread right before the
    /// microphone starts. Wired to "the overlay says the mic is open". With no
    /// answer or a "no", startCapture() refuses.
    var micPermit: (() -> Bool)?

    private let configPath: String
    private let queue = DispatchQueue(label: "tinybell.intercom.link")
    private let player = IntercomPlayer()
    private let capture = IntercomCapture()

    // Link state. Touched only on `queue`.
    private var started = false
    private var current: URLSessionWebSocketTask?
    private var opened = false
    private var backoff: TimeInterval = 1
    private var reconnectWork: DispatchWorkItem?
    private var handshakeWork: DispatchWorkItem?
    private var lastFailure: String?
    // A connection is "engaged" once it proves itself: a real message arrived
    // or it stayed up 5 s. Only then does backoff reset and the link count as
    // up. A relay that accepts the socket and closes it at once (a bad token)
    // therefore keeps backing off instead of being retried every second.
    private var engaged = false
    private var engageWork: DispatchWorkItem?
    private var lastConfigProblem: String?
    private var loggedTarget = false
    private var wakeObserver: NSObjectProtocol?
    // Video pictures handed to the socket and not yet written out.
    private var picturesInFlight = 0
    private static let maxPicturesInFlight = 2
    // Control messages are tiny; only a picture may be long.
    private static let maxControlText = 4096
    private static let framePrefix = "{\"frame\""

    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        // The socket sits silent between calls. Never let URLSession treat that
        // silence as a stalled request (its default request timeout is 60 s).
        // The handshake has its own 15 s watchdog in connect().
        cfg.timeoutIntervalForRequest = 365 * 24 * 3600
        cfg.timeoutIntervalForResource = 365 * 24 * 3600
        let ops = OperationQueue()
        ops.maxConcurrentOperationCount = 1
        ops.underlyingQueue = queue
        return URLSession(configuration: cfg, delegate: self, delegateQueue: ops)
    }()

    init(configPath: String = IntercomConfig.path) {
        self.configPath = configPath
        super.init()
        capture.onFrame = { [weak self] pcm, ticket in self?.sendAudio(pcm, ticket: ticket) }
    }

    /// Read the config and connect. With no config it logs once and stays idle,
    /// checking again every 30 s so a config dropped in later is picked up.
    func start() {
        // Registered here, on the caller's (main) thread, and only once.
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.queue.async { self?.reconnectNow("wake from sleep") }
            }
        }
        queue.async { [self] in
            guard !started else { return }
            started = true
            connect()
        }
    }

    // MARK: Outbound

    /// Send a control signal as JSON text. A video picture (`frame`) goes the
    /// same way but is dropped, silently, when two are already waiting.
    func send(_ signal: IntercomSignal) {
        guard let data = try? signal.encode(), let text = String(data: data, encoding: .utf8) else { return }
        queue.async { [self] in
            guard opened, let task = current else {
                if case .frame = signal { return }   // a stale picture is not worth a log line
                log("intercom: not connected, dropped \(signal)")
                return
            }
            guard case .frame = signal else {
                task.send(.string(text)) { _ in }
                return
            }
            guard picturesInFlight < IntercomTransport.maxPicturesInFlight else { return }
            picturesInFlight += 1
            task.send(.string(text)) { [weak self] _ in
                self?.queue.async { self?.picturesInFlight = max(0, (self?.picturesInFlight ?? 1) - 1) }
            }
        }
    }

    private func sendAudio(_ pcm: Data, ticket: Int) {
        queue.async { [self] in
            // Last fence before the network: the press that cut this frame
            // must still be held.
            guard capture.isOpen(ticket), opened, let task = current else { return }
            task.send(.data(pcm)) { _ in }
        }
    }

    // MARK: Audio

    /// Start the microphone. Call only from IntercomOverlay.micDidOpen. Refuses
    /// unless `micPermit` confirms the session has the mic open right now.
    func startCapture() {
        guard micPermit?() == true else {
            log("intercom: capture refused, the session does not have the mic open")
            return
        }
        capture.begin()
    }

    /// Stop sending at once and release the microphone.
    func stopCapture() {
        capture.end()
    }

    /// Open or close the playback gate. Open only while the call is live.
    func setPlayback(_ live: Bool) {
        player.setOpen(live)
    }

    // MARK: Connecting (all on `queue`)

    private func connect() {
        reconnectWork?.cancel()
        reconnectWork = nil
        guard started, current == nil else { return }
        let cfg: IntercomConfig
        switch IntercomConfig.load(path: configPath) {
        case .missing:
            noteConfig("no config at \(configPath); intercom stays idle")
            retryLater(30)
            return
        case .invalid(let why):
            noteConfig("bad config at \(configPath) (\(why)); intercom stays idle")
            retryLater(30)
            return
        case .ok(let found):
            if lastConfigProblem != nil {
                log("intercom: config found")
                lastConfigProblem = nil
            }
            cfg = found
        }
        guard let url = cfg.connectURL else { return }
        if !loggedTarget {
            log("intercom: relay at \(cfg.target)")
            loggedTarget = true
        }
        let task = urlSession.webSocketTask(with: url)
        current = task
        opened = false
        engaged = false
        picturesInFlight = 0
        task.resume()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, task === self.current, !self.opened else { return }
            self.lost(task, "handshake timeout")
        }
        handshakeWork = work
        queue.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func noteConfig(_ problem: String) {
        guard problem != lastConfigProblem else { return }
        lastConfigProblem = problem
        log("intercom: \(problem)")
    }

    private func retryLater(_ seconds: TimeInterval) {
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.connect() }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // Backoff 1, 2, 4, 8, 16, 30, 30 ... seconds; reset by a good connection.
    private func scheduleReconnect() {
        let delay = backoff
        backoff = min(backoff * 2, 30)
        retryLater(delay)
    }

    /// The connection `task` failed or closed. Ignored when it is not the
    /// current one, so a cancelled task cannot trigger a second reconnect.
    private func lost(_ task: URLSessionTask, _ reason: String) {
        guard task === current else { return }
        current = nil
        handshakeWork?.cancel()
        handshakeWork = nil
        engageWork?.cancel()
        engageWork = nil
        task.cancel()
        let wasEngaged = engaged
        opened = false
        engaged = false
        if wasEngaged {
            log("intercom: relay link lost (\(reason)); reconnecting")
            lastFailure = reason
            publishLink(false)
        } else if reason != lastFailure {
            lastFailure = reason
            log("intercom: relay connect failed (\(reason)); retrying with backoff")
        }
        scheduleReconnect()
    }

    private func reconnectNow(_ why: String) {
        guard started else { return }
        if let task = current {
            current = nil
            handshakeWork?.cancel()
            handshakeWork = nil
            engageWork?.cancel()
            engageWork = nil
            task.cancel(with: .goingAway, reason: nil)
            if engaged { publishLink(false) }
            opened = false
            engaged = false
        }
        log("intercom: reconnecting (\(why))")
        backoff = 1
        connect()
    }

    /// `task` has proved itself. Reset the backoff and report the link up.
    private func engage(_ task: URLSessionWebSocketTask) {
        guard task === current, opened, !engaged else { return }
        engaged = true
        engageWork?.cancel()
        engageWork = nil
        backoff = 1
        lastFailure = nil
        log("intercom: relay link up")
        publishLink(true)
    }

    // Never put the URL or error text in a log: both can carry the token.
    private func describe(_ error: Error) -> String {
        let e = error as NSError
        return "\(e.domain) \(e.code)"
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol proto: String?) {
        queue.async { [self] in
            guard webSocketTask === current else { return }
            handshakeWork?.cancel()
            handshakeWork = nil
            opened = true
            engaged = false
            let work = DispatchWorkItem { [weak self] in self?.engage(webSocketTask) }
            engageWork = work
            queue.asyncAfter(deadline: .now() + 5, execute: work)
            receiveLoop(webSocketTask)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { [self] in lost(webSocketTask, "closed by relay, code \(closeCode.rawValue)") }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async { [self] in
            lost(task, error.map { describe($0) } ?? "closed")
        }
    }

    // MARK: Inbound

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            self?.queue.async {
                guard let self = self, task === self.current else { return }
                switch result {
                case .failure(let error):
                    self.lost(task, self.describe(error))
                case .success(let message):
                    self.handle(message, from: task)
                    self.receiveLoop(task)
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message, from task: URLSessionWebSocketTask) {
        switch message {
        case .string(let text):
            handleText(text, from: task)
        case .data(let pcm):
            // The player drops it unless the call is live.
            player.enqueue(pcm)
        @unknown default:
            break
        }
    }

    private struct PeerFrame: Decodable {
        struct Peer: Decodable { let online: Bool }
        let peer: Peer
    }

    private func handleText(_ text: String, from task: URLSessionWebSocketTask) {
        let limit = text.hasPrefix(IntercomTransport.framePrefix) ? VideoFrame.maxTextBytes : IntercomTransport.maxControlText
        guard text.utf8.count <= limit, let data = text.data(using: .utf8) else { return }
        if let signal = try? IntercomSignal.decode(data) {
            engage(task)
            DispatchQueue.main.async { [weak self] in self?.onSignal?(signal) }
        } else if let frame = try? JSONDecoder().decode(PeerFrame.self, from: data) {
            engage(task)
            DispatchQueue.main.async { [weak self] in self?.onPeer?(frame.peer.online) }
        }
        // Anything else is not for us; clients ignore unknown messages.
    }

    private func publishLink(_ up: Bool) {
        DispatchQueue.main.async { [weak self] in self?.onLink?(up) }
    }
}
#endif
