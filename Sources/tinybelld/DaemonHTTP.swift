import Foundation
import TinyBellCore

/// HTTP front for the daemon. It speaks the same small HTTP/1.1 as
/// TinyBellCore.HTTPServer (one request per connection, Connection: close,
/// same request parser, same response headers) with two differences:
///
/// - the size limit depends on the route. Every request is capped at 64 KB
///   as before, except `POST /voice`, whose body may be up to 2 MB;
/// - connections are served in parallel (at most 8 at once), so a voice
///   upload, a history export or a slow phone cannot stall `/state`.
///
/// Tokens, routing and what to answer live in the handler (DeviceDaemon.route).
final class DaemonHTTPServer {
    static let requestLimit = 64 * 1024
    static let voiceBodyLimit = 2 * 1024 * 1024
    private static let headLimit = 16 * 1024
    private static let requestDeadline: TimeInterval = 30

    var handler: ((HTTPRequest) -> HTTPResponse)?

    private let port: UInt16
    private var fd: Int32 = -1
    private let workers = DispatchQueue(label: "tinybelld.http", attributes: .concurrent)
    private let slots = DispatchSemaphore(value: 8)

    init(port: UInt16) { self.port = port }

    func start() throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw IPCError.socketFailed("socket") }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw IPCError.socketFailed("bind") }
        guard listen(fd, 16) == 0 else { throw IPCError.socketFailed("listen") }
    }

    /// Accept connections for ever; each one is served on a worker.
    func serve() -> Never {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno != EINTR { usleep(50_000) }   // out of descriptors and the like: do not spin
                continue
            }
            slots.wait()   // all 8 busy: stop accepting, let the backlog hold the rest
            workers.async {
                defer { self.slots.signal() }
                self.serveConnection(client)
            }
        }
    }

    // MARK: one connection

    private enum Read {
        case request(HTTPRequest)
        case reject(Int)
    }

    private func serveConnection(_ client: Int32) {
        defer { close(client) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)   // per read and per write, as in HTTPServer
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let response: HTTPResponse
        switch readRequest(client) {
        case .request(let request): response = handler?(request) ?? HTTPResponse(500)
        case .reject(let status): response = HTTPResponse(status)
        }
        send(response, to: client)
    }

    private func readRequest(_ client: Int32) -> Read {
        let separator = Data("\r\n\r\n".utf8)
        let deadline = Date().addingTimeInterval(Self.requestDeadline)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var total: Int?   // head + body size, known as soon as the head is in

        while total == nil || data.count < total! {
            if Date() > deadline { return .reject(408) }
            let n = read(client, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return .reject(400) }   // closed or timed out before the request was complete
            data.append(chunk, count: n)
            guard total == nil else { continue }
            guard let end = data.range(of: separator) else {
                if data.count > Self.headLimit { return .reject(431) }
                continue
            }
            switch inspectHead(data[..<end.lowerBound], headEnd: end.upperBound) {
            case .reject(let status): return .reject(status)
            case .accept(let size, let expectsContinue):
                total = size
                if expectsContinue, data.count < size { send(raw: "HTTP/1.1 100 Continue\r\n\r\n", to: client) }
            }
        }
        guard let request = parseHTTPRequest(data) else { return .reject(400) }
        return .request(request)
    }

    private enum Head {
        case accept(total: Int, expectsContinue: Bool)   // head + body bytes to read
        case reject(Int)
    }

    /// The route decides the limit: only POST /voice may carry a big body.
    private func inspectHead(_ head: Data, headEnd: Int) -> Head {
        guard let text = String(data: head, encoding: .utf8) else { return .reject(400) }
        var lines = text.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return .reject(400) }
        var length = 0
        var expectsContinue = false
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                guard let n = Int(value), n >= 0 else { return .reject(400) }
                length = n
            } else if name == "expect", value.lowercased() == "100-continue" {
                expectsContinue = true
            }
        }
        let path = String(first[1].split(separator: "?", maxSplits: 1).first ?? "/")
        let isVoice = first[0] == "POST" && path == "/voice"
        if isVoice ? length > Self.voiceBodyLimit : headEnd + length > Self.requestLimit { return .reject(413) }
        return .accept(total: headEnd + length, expectsContinue: expectsContinue)
    }

    private func send(_ response: HTTPResponse, to client: Int32) {
        var out = Data("HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\nContent-Type: \(response.contentType)\r\nContent-Length: \(response.body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        out.append(response.body)
        writeAll(out, to: client)
    }

    private func send(raw: String, to client: Int32) { writeAll(Data(raw.utf8), to: client) }

    private func writeAll(_ data: Data, to client: Int32) {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let n = write(client, base + sent, bytes.count - sent)
                if n < 0 { if errno == EINTR { continue }; return }   // the phone hung up or stopped reading
                if n == 0 { return }
                sent += n
            }
        }
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 100: return "Continue"
        case 200: return "OK"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        default: return "Error"
        }
    }
}
