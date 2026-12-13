import Foundation
import TinyBellCore

/// The way in when the Mac is away from home. It calls the relay on the home server (the public address in
/// <home>/tunnel.url), holds POST /agent/poll open, runs each call it gets with the daemon's own
/// handler, and posts the answer to /agent/reply. Outbound HTTPS only, so any Wi-Fi works.
/// The daemon token proves it is this Mac; bodies are never logged.
final class AgentClient {
    private let base: URL
    private let token: String
    private let handler: (HTTPRequest) -> HTTPResponse
    private let session: URLSession
    private var lastProblem = ""

    init(base: URL, token: String, handler: @escaping (HTTPRequest) -> HTTPResponse) {
        self.base = base
        self.token = token
        self.handler = handler
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45          // the relay holds an idle poll for 25 s
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    func start() {
        Thread { [self] in
            var backoff = 2.0
            var wasUp = false
            while true {
                if pollOnce() {
                    if !wasUp { log("tunnel up \(base.host ?? "")"); wasUp = true }
                    backoff = 2
                } else {
                    if wasUp { log("tunnel down"); wasUp = false }
                    if problem != lastProblem { log("tunnel: \(problem)"); lastProblem = problem }
                    Thread.sleep(forTimeInterval: backoff)
                    backoff = min(30, backoff * 2)
                }
            }
        }.start()
    }

    /// One poll, and the job it brought if any. False when the relay could not be reached.
    /// Why the last poll failed, for the log (no bodies, no token).
    private var problem = ""

    private func pollOnce() -> Bool {
        var req = URLRequest(url: base.appendingPathComponent("agent/poll"))
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "X-TinyBell-Token")
        guard let (data, http) = call(req) else { return false }
        if http.statusCode != 200 && http.statusCode != 204 { problem = "poll http \(http.statusCode)" }
        guard http.statusCode == 200,
              let id = http.value(forHTTPHeaderField: "X-Job-Id"),
              let method = http.value(forHTTPHeaderField: "X-Job-Method"),
              let path = http.value(forHTTPHeaderField: "X-Job-Path") else { return http.statusCode == 204 }
        var headers = ["x-tinybell-token": token]
        if let type = http.value(forHTTPHeaderField: "X-Job-Type") { headers["content-type"] = type }
        headers["content-length"] = String(data.count)
        let res = handler(HTTPRequest(method: method, path: path, headers: headers, body: data))
        var out = URLRequest(url: base.appendingPathComponent("agent/reply"))
        out.httpMethod = "POST"
        out.setValue(token, forHTTPHeaderField: "X-TinyBell-Token")
        out.setValue(id, forHTTPHeaderField: "X-Job-Id")
        out.setValue(String(res.status), forHTTPHeaderField: "X-Job-Status")
        out.setValue(res.contentType, forHTTPHeaderField: "Content-Type")
        out.httpBody = res.body
        if call(out) == nil { return false }
        return true
    }

    private func call(_ req: URLRequest) -> (Data, HTTPURLResponse)? {
        let done = DispatchSemaphore(value: 0)
        var result: (Data, HTTPURLResponse)?
        session.dataTask(with: req) { [self] data, response, error in
            if let http = response as? HTTPURLResponse { result = (data ?? Data(), http) }
            else { problem = error.map { "\(($0 as NSError).domain) \(($0 as NSError).code)" } ?? "no response" }
            done.signal()
        }.resume()
        done.wait()
        return result
    }
}
