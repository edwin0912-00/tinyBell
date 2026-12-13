import Foundation

// Line-framed JSON over a Unix domain socket between the root daemon
// (server) and the user-session screen process (client).
// One JSON Command per line in, one JSON DeviceState per line out.

public enum IPCError: Error { case socketFailed(String), notConnected, badReply }

public final class IPCServer {
    private let path: String
    private var fd: Int32 = -1
    private var running = false
    public var onCommand: ((Command) -> DeviceState)?

    public init(path: String) { self.path = path }

    public func start() throws {
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.socketFailed("socket") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            path.withCString { strncpy(ptr, $0, 103) }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) }
        }
        guard bound == 0 else { throw IPCError.socketFailed("bind") }
        // The daemon runs as root, the screen process as the logged-in user:
        // let the user connect. Commands still need the daemon's own checks.
        chmod(path, 0o666)
        guard listen(fd, 8) == 0 else { throw IPCError.socketFailed("listen") }
        running = true
    }

    // Accept one connection and serve its lines until it closes.
    public func acceptOnce() {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        // Only root may change state. Any other local user (the child's
        // session) may only read it, so the socket cannot be used to unlock.
        var uid: uid_t = 0, gid: gid_t = 0
        let isRoot = getpeereid(client, &uid, &gid) == 0 && uid == 0
        var buf = Data()
        var byte = [UInt8](repeating: 0, count: 1)
        while read(client, &byte, 1) == 1 {
            if byte[0] == UInt8(ascii: "\n") {
                if let decoded = try? Command.decode(buf),
                   let state = onCommand?(isRoot || allowsUnprivileged(decoded) ? decoded : .status),
                   var out = try? JSONEncoder().encode(state) {
                    out.append(UInt8(ascii: "\n"))
                    out.withUnsafeBytes { _ = write(client, $0.baseAddress, out.count) }
                }
                buf.removeAll(keepingCapacity: true)
            } else {
                buf.append(byte[0])
            }
        }
    }

    public func stop() { running = false; if fd >= 0 { close(fd) }; unlink(path) }
}

/// Commands a non-root peer may send over the socket. Read-only only: the
/// child's session can poll state but never change it.
public func allowsUnprivileged(_ command: Command) -> Bool {
    switch command {
    case .status, .presence, .usage, .askTime, .taskDone, .routineScreenStatus, .routineStart, .routineFinish, .reply, .familySend, .familyDraft, .familyRead, .studySubmit: return true
    default: return false
    }
}

public final class IPCClient {
    private let path: String
    public init(path: String) { self.path = path }

    public func send(_ command: Command) throws -> DeviceState {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.socketFailed("socket") }
        defer { close(fd) }
        // Bound the ordinary screen client's waits when the daemon version or
        // its response is unavailable. The UI can display a retry state.
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) { setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size)) }
        _ = withUnsafePointer(to: &timeout) { setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, $0, socklen_t(MemoryLayout<timeval>.size)) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            path.withCString { strncpy(ptr, $0, 103) }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        guard ok == 0 else { throw IPCError.notConnected }
        var out = try command.encode()
        out.append(UInt8(ascii: "\n"))
        out.withUnsafeBytes { _ = write(fd, $0.baseAddress, out.count) }
        var buf = Data()
        var byte = [UInt8](repeating: 0, count: 1)
        while read(fd, &byte, 1) == 1 {
            if byte[0] == UInt8(ascii: "\n") { break }
            buf.append(byte[0])
        }
        guard !buf.isEmpty else { throw IPCError.badReply }
        return try JSONDecoder().decode(DeviceState.self, from: buf)
    }
}
