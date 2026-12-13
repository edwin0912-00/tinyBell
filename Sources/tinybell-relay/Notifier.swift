import Foundation
import TinyBellCore

// The Telegram notifier (docs/features-v2.md, "Telegram"). Every `interval` seconds (15 in production)
// it asks the daemon for /state, the same call the phone makes, with the daemon token.
// RelayRules.DaemonWatch (pure, unit-tested in RelayTests) turns each answer into the lines to send:
// the Mac went offline or came back, a new time ask, a new quick reply, a shutdown was scheduled.
// Each line reaches the owner as one message, by running
//   /usr/bin/python3 <bridge> send --instance exampleBot --text "<line>"
// The log carries the event kind and the outcome only: never the line text, a token or the bridge's output.

final class TelegramNotifier {
    static let defaultSeconds = 15.0
    static let firstPollSeconds = 1.0        // the first answer is the silent baseline, so take it early
    static let bridgeSeconds = 30.0          // a bridge call that runs longer is killed
    static let retrySeconds = 5.0            // one more try after a failed send

    private let daemon: DaemonProxy
    private let bridge: String
    private let interval: TimeInterval
    // Two serial queues, so a slow Telegram call never delays the next poll. `watch`, `budget`, `polling`
    // and `lastPoll` belong to `poller`; `sender` only runs the bridge.
    private let poller = DispatchQueue(label: "tinybell.relay.notify.poll")
    private let sender = DispatchQueue(label: "tinybell.relay.notify.send")
    private var watch = RelayRules.DaemonWatch()
    private var budget = RelayRules.SendBudget()
    private var timer: DispatchSourceTimer?
    private var polling = false
    private var studyPolling = false
    private var studyWatch = RelayRules.StudyReviewWatch()
    private var lastPoll = ""

    init(daemon: DaemonProxy, bridge: String, interval: TimeInterval) {
        self.daemon = daemon
        self.bridge = bridge
        self.interval = interval
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: poller)
        t.schedule(deadline: .now() + TelegramNotifier.firstPollSeconds, repeating: interval,
                   leeway: .milliseconds(100))
        t.setEventHandler { [self] in poll() }
        t.resume()
        timer = t
    }

    // MARK: polling

    private func poll() {
        guard !polling else { return }
        polling = true
        daemon.send(.state) { [self] answer in
            poller.async { [self] in
                polling = false
                handle(answer)
            }
        }
        if !studyPolling {
            studyPolling = true
            daemon.send(.study) { [self] answer in
                poller.async { [self] in
                    studyPolling = false
                    if case .reply(let status, let body) = answer, status == 200,
                       let notice = studyWatch.observe(body) { deliver(notice) }
                }
            }
        }
    }

    private func handle(_ answer: DaemonAnswer) {
        let poll: RelayRules.DaemonWatch.Poll
        let seen: String
        switch answer {
        case .reply(let status, let body):
            if status == 200, let glimpse = RelayRules.StateGlimpse.parse(body) {
                poll = .state(glimpse); seen = "ok"
            } else {
                poll = .noState; seen = "no-state status=\(status)"
            }
        case .unreachable(let code):
            poll = .unreachable; seen = "unreachable err=\(code)"
        }
        if seen != lastPoll {                        // a change only: one line per 15 s would fill the log
            lastPoll = seen
            note("poll=\(seen)")
        }
        for notice in watch.observe(poll) { deliver(notice) }
    }

    // MARK: sending

    private func deliver(_ notice: RelayRules.Notice) {
        guard budget.take(at: ProcessInfo.processInfo.systemUptime) else {
            note("send kind=\(notice.kind.rawValue) result=skipped reason=rate-cap")
            return
        }
        sender.async { [self] in
            var attempts = 1
            var outcome = run(notice.line)
            if !outcome.delivered {
                Thread.sleep(forTimeInterval: TelegramNotifier.retrySeconds)
                attempts = 2
                outcome = run(notice.line)
            }
            note("send kind=\(notice.kind.rawValue) result=\(outcome.delivered ? "ok" : "failed") "
                + "exit=\(outcome.exit) attempts=\(attempts)")
        }
    }

    private struct Outcome {
        var delivered: Bool
        var exit: Int32
    }

    /// Runs the bridge once. `bridge.py send` exits 0 even when Telegram says no, so the verdict is the
    /// `"ok": true` in the JSON it prints, read through RelayRules.bridgeDelivered.
    private func run(_ line: String) -> Outcome {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: RelayRules.pythonPath)
        process.arguments = RelayRules.bridgeArguments(bridge: bridge, line: line)
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONIOENCODING"] = "utf-8"        // a launchd job has no locale; the line is Ukrainian
        environment["PYTHONUTF8"] = "1"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice    // a traceback can name URLs; the relay keeps none of it
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return Outcome(delivered: false, exit: -1) }
        // A bridge without a network must not hold the queue for ever.
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + TelegramNotifier.bridgeSeconds, execute: killer)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return Outcome(delivered: process.terminationStatus == 0 && RelayRules.bridgeDelivered(stdout: [UInt8](data)),
                       exit: process.terminationStatus)
    }

    /// One log line. A formatter per call keeps it thread-safe; the lines are rare.
    private func note(_ text: String) {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime]
        FileHandle.standardError.write(Data("\(stamp.string(from: Date())) notify \(text)\n".utf8))
    }
}
