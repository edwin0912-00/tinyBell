#if canImport(AppKit)
import AppKit
import TinyBellCore

/// Tells the daemon which app is in front, and how long each app has been in
/// front today. This is what Screen Time shows: app names and seconds. It reads
/// no window contents, no keystrokes and no documents - only which app is active.
///
///  - On every app switch it sends `presence(app)` (a short pause merges rapid switches).
///  - It keeps seconds per app for today (reset at local midnight) and sends
///    `usage([app: seconds])` every 60 s.
///  - Time does not count while the Mac sleeps, the screens sleep, the session
///    is switched away, or the lock/message overlay (this agent) is in front.
///  - The day's totals are saved in the child's own Library, so an agent restart
///    does not wipe the morning.
final class UsageTracker {
    static let flushInterval: TimeInterval = 60
    static let maxApps = 30
    static let nameLimit = 60

    private var ledger: UsageLedger
    private let send: (Command) -> Void
    private let myPID = ProcessInfo.processInfo.processIdentifier
    private var flushTimer: Timer?
    private var presenceWork: DispatchWorkItem?
    private var lastPresence: String?
    private var lastSentDay: String?
    private var observers: [NSObjectProtocol] = []

    init(send: @escaping (Command) -> Void) {
        self.send = send
        let now = Date()
        self.ledger = UsageLedger(now: now, restored: UsageStore.load())
    }

    deinit {
        flushTimer?.invalidate()
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.activated(app) }
        })
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.pause() })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.resume() })
        }
        let timer = Timer(timeInterval: UsageTracker.flushInterval, repeats: true) { [weak self] _ in self?.flush() }
        RunLoop.main.add(timer, forMode: .common)
        flushTimer = timer
        resume()
        flush()
    }

    // MARK: events

    private func activated(_ app: NSRunningApplication) {
        guard app.processIdentifier != myPID else {
            // This agent's own overlay is in front: nobody is using an app.
            ledger.switchTo(nil, at: Date())
            return
        }
        let name = UsageTracker.displayName(of: app)
        ledger.switchTo(name, at: Date())
        reportPresence(name)
    }

    private func pause() {
        ledger.switchTo(nil, at: Date())
        flush()
    }

    private func resume() {
        guard let app = NSWorkspace.shared.frontmostApplication else { return }
        activated(app)
    }

    private func flush() {
        let now = Date()
        ledger.tick(at: now)
        let seconds = ledger.export(limit: UsageTracker.maxApps)
        UsageStore.save(day: ledger.day, seconds: seconds)
        // An empty list is sent once after midnight, to clear yesterday's numbers.
        if !seconds.isEmpty || lastSentDay != ledger.day {
            lastSentDay = ledger.day
            send(.usage(seconds))
        }
    }

    private func reportPresence(_ name: String) {
        guard name != lastPresence else { return }
        lastPresence = name
        presenceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.send(.presence(app: name)) }
        presenceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    static func displayName(of app: NSRunningApplication) -> String {
        let raw = app.localizedName ?? app.bundleIdentifier ?? "?"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((trimmed.isEmpty ? "?" : trimmed).prefix(nameLimit))
    }
}

/// Seconds per app for one local day. Pure bookkeeping: it is handed the clock,
/// so a test can walk it across midnight and across a sleep.
struct UsageLedger {
    /// A gap longer than this between two looks at the clock means the Mac slept
    /// without telling us. The gap is not counted.
    static let maxGap: TimeInterval = 300

    private(set) var day: String
    private var seconds: [String: Double] = [:]
    private var current: String?
    private var since: Date?
    private let dayKey: (Date) -> String
    private let startOfDay: (Date) -> Date

    init(now: Date,
         restored: (day: String, seconds: [String: Int])? = nil,
         dayKey: @escaping (Date) -> String = UsageLedger.localDayKey,
         startOfDay: @escaping (Date) -> Date = { Calendar.current.startOfDay(for: $0) }) {
        self.dayKey = dayKey
        self.startOfDay = startOfDay
        self.day = dayKey(now)
        if let restored = restored, restored.day == day {
            for (app, value) in restored.seconds where value > 0 { seconds[app] = Double(value) }
        }
    }

    /// `app` is now in front (nil = no app is being used). Time so far goes to
    /// the app that was in front until now.
    mutating func switchTo(_ app: String?, at now: Date) {
        account(now)
        current = app
        since = app == nil ? nil : now
    }

    /// Count the time since the last look, for the app still in front.
    mutating func tick(at now: Date) {
        account(now)
    }

    /// Whole seconds per app, busiest first, at most `limit` apps.
    func export(limit: Int) -> [String: Int] {
        var out: [String: Int] = [:]
        for (app, value) in seconds.sorted(by: { $0.value > $1.value }).prefix(limit) {
            let whole = Int(value.rounded())
            if whole > 0 { out[app] = whole }
        }
        return out
    }

    private mutating func account(_ now: Date) {
        // New local day: yesterday's numbers go; time since midnight starts the new day.
        let key = dayKey(now)
        if key != day {
            seconds.removeAll()
            day = key
            if let s = since { since = max(s, startOfDay(now)) }
        }
        guard let app = current, let start = since else { return }
        let elapsed = now.timeIntervalSince(start)
        since = now
        guard elapsed > 0, elapsed <= UsageLedger.maxGap else { return }
        seconds[app, default: 0] += elapsed
    }

    static func localDayKey(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// Today's totals on disk, in the child's own `~/Library/Application Support/tinybell`.
enum UsageStore {
    private struct File: Codable {
        var day: String
        var seconds: [String: Int]
    }

    private static var url: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        return base.appendingPathComponent("tinybell", isDirectory: true).appendingPathComponent("usage.json")
    }

    static func load() -> (day: String, seconds: [String: Int])? {
        guard let url = url, let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        return (file.day, file.seconds)
    }

    static func save(day: String, seconds: [String: Int]) {
        guard let url = url, let data = try? JSONEncoder().encode(File(day: day, seconds: seconds)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
#endif
