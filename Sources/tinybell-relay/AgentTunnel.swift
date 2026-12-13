import Foundation
import TinyBellCore

// The child's Mac away from home. Its daemon cannot be reached from here, so it calls in: it holds
// POST /agent/poll open (with the DAEMON token), gets the next phone call as the answer, runs it
// locally and posts the result to POST /agent/reply. While the Mac polls, DaemonProxy sends every
// call this way; otherwise it uses the LAN hop as before. Only bodies pass through, never logged.

final class AgentTunnel {
    static let pollHoldSeconds = 25.0      // an idle poll is answered 204 after this
    static let onlineSeconds = 40.0        // a Mac that polled this recently counts as connected
    static let maxReplyBytes = 8 << 20     // a screenshot or the history, with room to spare

    struct Job {
        let id: Int
        let route: RelayRules.APIRoute
        let body: [UInt8]
        let contentType: String?
        let completion: (DaemonAnswer) -> Void
    }

    private let q = DispatchQueue(label: "tinybell.relay.agent")
    private var nextID = 1
    private var queued: [Job] = []
    private var sent: [Int: Job] = [:]
    private var poller: (id: Int, answer: (Job?) -> Void)?
    private var pollSeq = 0
    private var lastSeen = 0.0

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    var isOnline: Bool { q.sync { poller != nil || now - lastSeen < AgentTunnel.onlineSeconds } }

    /// A phone call for the Mac. `completion` runs exactly once: the Mac's answer, or unreachable on timeout.
    func enqueue(_ route: RelayRules.APIRoute, body: [UInt8], contentType: String?,
                 completion: @escaping (DaemonAnswer) -> Void) {
        q.async { [self] in
            let job = Job(id: nextID, route: route, body: body, contentType: contentType, completion: completion)
            nextID += 1
            if let p = poller { poller = nil; sent[job.id] = job; p.answer(job) } else { queued.append(job) }
            q.asyncAfter(deadline: .now() + route.upstreamSeconds) { [self] in
                if let i = queued.firstIndex(where: { $0.id == job.id }) { queued.remove(at: i) }
                else if sent.removeValue(forKey: job.id) == nil { return }
                job.completion(.unreachable(code: URLError.timedOut.rawValue))
            }
        }
    }

    /// The Mac asks for work. `answer` runs once, with a job or with nil after `pollHoldSeconds`.
    func poll(_ answer: @escaping (Job?) -> Void) {
        q.async { [self] in
            lastSeen = now
            poller?.answer(nil)                        // a newer poll replaces an older one
            poller = nil
            if !queued.isEmpty {
                let job = queued.removeFirst()
                sent[job.id] = job
                answer(job)
                return
            }
            pollSeq += 1
            let mine = pollSeq
            poller = (mine, answer)
            q.asyncAfter(deadline: .now() + AgentTunnel.pollHoldSeconds) { [self] in
                guard let p = poller, p.id == mine else { return }
                poller = nil
                lastSeen = now
                p.answer(nil)
            }
        }
    }

    /// The Mac's result for job `id`. A job that already timed out is dropped.
    func complete(id: Int, status: Int, body: [UInt8]) {
        q.async { [self] in
            lastSeen = now
            sent.removeValue(forKey: id)?.completion(.reply(status: status, body: body))
        }
    }
}
