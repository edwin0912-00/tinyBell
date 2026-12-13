import Foundation

// Minimal HTTP/1.1 for the phone page on the LAN. The daemon serves the
// static page and two endpoints: GET /state and POST /cmd. Both need the
// shared token in the X-TinyBell-Token header; the page carries it in the
// link fragment (#token=...), so the token never lands in a server log.

public struct HTTPRequest: Equatable {
    public var method: String
    public var path: String
    public var headers: [String: String]   // keys lowercased
    public var body: Data
    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method; self.path = path; self.headers = headers; self.body = body
    }
}

public struct HTTPResponse {
    public var status: Int
    public var contentType: String
    public var body: Data
    public init(_ status: Int, _ contentType: String = "text/plain; charset=utf-8", _ body: Data = Data()) {
        self.status = status; self.contentType = contentType; self.body = body
    }
}

/// Parse a complete request (head + body). Nil when the head is incomplete
/// or the body is shorter than Content-Length.
public func parseHTTPRequest(_ data: Data) -> HTTPRequest? {
    let sep = Data("\r\n\r\n".utf8)
    guard let r = data.range(of: sep),
          let head = String(data: data[..<r.lowerBound], encoding: .utf8) else { return nil }
    var lines = head.components(separatedBy: "\r\n")
    let first = lines.removeFirst().split(separator: " ")
    guard first.count >= 2 else { return nil }
    var headers: [String: String] = [:]
    for line in lines {
        guard let c = line.firstIndex(of: ":") else { continue }
        headers[line[..<c].lowercased()] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
    }
    let body = data[r.upperBound...]
    let need = Int(headers["content-length"] ?? "0") ?? 0
    guard body.count >= need else { return nil }
    let path = String(first[1].split(separator: "?", maxSplits: 1).first ?? "/")
    return HTTPRequest(method: String(first[0]), path: path, headers: headers, body: Data(body.prefix(need)))
}

/// Constant-time token check. An empty expected token denies everything.
public func tokenMatches(_ req: HTTPRequest, _ token: String) -> Bool {
    let got = Array((req.headers["x-tinybell-token"] ?? "").utf8), want = Array(token.utf8)
    guard !want.isEmpty, got.count == want.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<want.count { diff |= got[i] ^ want[i] }
    return diff == 0
}

public final class HTTPServer {
    private let port: UInt16
    private var fd: Int32 = -1
    public var handler: ((HTTPRequest) -> HTTPResponse)?

    public init(port: UInt16) { self.port = port }

    public func start() throws {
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

    /// Serve one connection: read one request, write one response, close.
    public func acceptOnce() {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        defer { close(client) }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var req: HTTPRequest?
        while req == nil, data.count < 64 * 1024 {
            let n = read(client, &chunk, chunk.count)
            if n <= 0 { break }
            data.append(contentsOf: chunk[0..<n])
            req = parseHTTPRequest(data)
        }
        let res = req.flatMap { handler?($0) } ?? HTTPResponse(400)
        var out = Data("HTTP/1.1 \(res.status) \(res.status == 200 ? "OK" : "Error")\r\nContent-Type: \(res.contentType)\r\nContent-Length: \(res.body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        out.append(res.body)
        out.withUnsafeBytes { _ = write(client, $0.baseAddress, out.count) }
    }
}
