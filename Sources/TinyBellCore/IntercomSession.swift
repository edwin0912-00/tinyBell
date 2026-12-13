import Foundation

/// Who is on an end of the walkie-talkie.
public enum Party: String, Codable, Equatable {
    case parent, child
}

/// State of one walkie-talkie call.
public enum IntercomState: Equatable {
    case idle
    case ringing(from: Party)   // request made, not yet accepted
    case live                   // accepted and connected
    case ended
}

/// The walkie-talkie session state machine. It encodes the consent boundary
/// the owner set: the microphone opens only after the call is accepted and
/// only while push-to-talk is held. `micIsOpen` is the single source of truth
/// for the on-screen "mic live" indicator; there is no path that opens the
/// mic from idle, ringing or ended. This is an intercom, not silent capture.
///
/// The video call adds the child's camera on the same terms: it can be on only
/// in a live call, only after the child's own tap (`setCamera`), and `apply`
/// can never turn it on. `cameraIsOpen` is the single source of truth for the
/// "Камера увімкнена" label and for the capture itself.
public struct IntercomSession: Equatable {
    public private(set) var state: IntercomState
    public private(set) var talking: Bool
    /// The CHILD's own camera. Only `setCamera` changes it, and the screen app
    /// calls that from the child's own tap, never from a received signal.
    public private(set) var cameraOn: Bool

    public init() {
        state = .idle
        talking = false
        cameraOn = false
    }

    /// True only when the mic is actually capturing: live call + PTT held.
    public var micIsOpen: Bool {
        state == .live && talking
    }

    /// True only when the camera is actually capturing: live call + the child
    /// turned it on.
    public var cameraIsOpen: Bool {
        state == .live && cameraOn
    }

    /// A call is requested. Only from idle. Returns true when it took effect.
    @discardableResult
    public mutating func request(from party: Party) -> Bool {
        guard state == .idle else { return false }
        state = .ringing(from: party)
        return true
    }

    /// Accept a ringing call. Returns true when it took effect.
    @discardableResult
    public mutating func accept() -> Bool {
        guard case .ringing = state else { return false }
        state = .live
        return true
    }

    /// Decline a ringing call. Returns true when it took effect.
    @discardableResult
    public mutating func decline() -> Bool {
        guard case .ringing = state else { return false }
        state = .ended
        talking = false
        cameraOn = false
        return true
    }

    /// Hold or release push-to-talk. Ignored unless the call is live, so the
    /// mic can never open outside an accepted call. Returns true when applied.
    @discardableResult
    public mutating func setTalking(_ on: Bool) -> Bool {
        guard state == .live else { return false }
        talking = on
        return true
    }

    /// The child turns their own camera on or off. Ignored unless the call is
    /// live, so the camera can never open outside an accepted call. Only the
    /// child's own tap may call this; `apply` never does.
    @discardableResult
    public mutating func setCamera(_ on: Bool) -> Bool {
        guard state == .live else { return false }
        cameraOn = on
        return true
    }

    /// End the call from any active state. Always closes the mic and the camera.
    @discardableResult
    public mutating func hangUp() -> Bool {
        guard state != .idle, state != .ended else { return false }
        state = .ended
        talking = false
        cameraOn = false
        return true
    }

    /// Return to idle so a new call can start.
    public mutating func reset() {
        state = .idle
        talking = false
        cameraOn = false
    }

    /// Apply a signal received over the relay. Routes to the same guarded
    /// transitions above, so a signal can never open the mic outside a live,
    /// talking call - the consent boundary holds no matter who sent the frame.
    /// `video` and `frame` are the SENDER's camera and pictures: they never
    /// change this session, so no signal can turn the child's camera on.
    @discardableResult
    public mutating func apply(_ signal: IntercomSignal) -> Bool {
        switch signal {
        case .request(let party): return request(from: party)
        case .accept:             return accept()
        case .decline:            return decline()
        case .talk(let on):       return setTalking(on)
        case .video, .frame:      return false
        case .hangUp:             return hangUp()
        }
    }
}

/// One wire frame on the walkie-talkie channel, line-framed JSON over the
/// the home server relay. Carries control and video pictures, never audio; the audio
/// stream rides its own transport. Both ends feed every control frame through
/// `IntercomSession`, so the two sides stay in the same state.
public enum IntercomSignal: Codable, Equatable {
    case request(from: Party)
    case accept
    case decline
    case talk(Bool)             // push-to-talk pressed (true) or released (false)
    case video(Bool)            // the SENDER's own camera turned on (true) or off (false)
    case frame(jpg: String)     // one video picture: base64 JPEG
    case hangUp

    public func encode() throws -> Data { try JSONEncoder().encode(self) }
    public static func decode(_ data: Data) throws -> IntercomSignal {
        try JSONDecoder().decode(IntercomSignal.self, from: data)
    }
}

/// How a signal reads in a log line. A picture prints as its size and never as
/// its content: the agent logs every signal, and a log must not hold frames.
extension IntercomSignal: CustomStringConvertible {
    public var description: String {
        switch self {
        case .request(let party): return "request(from: \(party.rawValue))"
        case .accept:             return "accept"
        case .decline:            return "decline"
        case .talk(let on):       return "talk(\(on))"
        case .video(let on):      return "video(\(on))"
        case .frame(let jpg):     return "frame(\(jpg.utf8.count) bytes)"
        case .hangUp:             return "hangUp"
        }
    }
}

/// Limits and checks for the video pictures that ride the intercom as text.
/// Pure, so the rules that guard the decoder are tested without a screen.
public enum VideoFrame {
    /// Pictures per second each side sends.
    public static let fps = 6.0
    /// Longest `{"frame":...}` text the screen app accepts. A 320 px JPEG at
    /// quality 0.5 is 8-20 KB as base64; the relay itself cuts at 256 KiB.
    public static let maxTextBytes = 96 * 1024
    /// Largest picture, after decoding the base64.
    public static let maxJPEGBytes = 64 * 1024

    /// The JPEG inside a received `frame`, or nil when it is not a plausible
    /// picture: bad base64, empty, too big, or without the JPEG signature.
    public static func jpeg(fromBase64 text: String) -> Data? {
        guard text.utf8.count <= maxTextBytes, let data = Data(base64Encoded: text),
              data.count >= 4, data.count <= maxJPEGBytes else { return nil }
        let bytes = [UInt8](data.prefix(3))
        guard bytes == [0xFF, 0xD8, 0xFF] else { return nil }
        return data
    }
}

/// Lets about `fps` pictures per second through a faster camera. Pure: the
/// caller supplies the clock (the camera's own timestamps, in seconds).
public struct FramePacer {
    private let interval: Double
    private var last: Double?

    public init(fps: Double = VideoFrame.fps) {
        interval = 1 / max(fps, 0.1)
    }

    /// True when a picture stamped `time` may be used. A little early is fine
    /// (a 30 fps camera lands on every fifth picture); a clock that jumps back
    /// starts the count again. A stamp that is not a number is never used.
    public mutating func admit(at time: Double) -> Bool {
        guard time.isFinite else { return false }
        if let last = last, time >= last, time - last < interval * 0.85 { return false }
        last = time
        return true
    }

    public mutating func reset() { last = nil }
}
