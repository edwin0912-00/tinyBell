import Foundation
import TinyBellCore

/// The device state of the child's Mac and every rule that changes it.
///
/// Threads: phone HTTP workers, the screen process over the socket and the
/// background tickers all come through here. `state`, `events` and
/// `policy` are touched only while `lock` is held.
/// Anything slow or fallible (shell tools, NetControl, the disk) runs with
/// `lock` released. `effectLock` serializes commands that change shared policy
/// or pair a side effect with a state change; it is always taken before `lock`.
final class DeviceDaemon {
    static let timerLockText = "Час вийшов"
    static let scheduleLockText = "Mac заблоковано"
    static let taskBonusSeconds: Double = 5 * 60
    static let nightBrightness = 0.25
    static let nightVolume = 0.2
    static let maxScheduleItems = 64
    static let maxTasks = 20

    let home: String
    let shotPath: String
    let dryRun: Bool
    /// Test aid, only meaningful in a dry run: NetControl calls report failure, as if they threw.
    let simulateNetFailure: Bool
    let token: String

    private let calendar = Calendar.autoupdatingCurrent
    private let lock = NSLock()
    private let effectLock = NSLock()
    private var state = DeviceState(online: true, battery: -1)
    private var events = EventLog()
    private let policyStore: PolicyStore
    private var policy = PersistedPolicy()
    private var policyError: String?
    private let familyMailbox: FamilyMailbox
    private let routineStore: RoutineStore?
    private let routineLoadError: String?
    private let studyStore: StudyAssignmentStore?
    private let studyLoadError: String?
    private var routineScreenSeen: Double?
    private var scheduleLast: Date
    private var lastVoiceID = 0
    private var tickers: [DispatchSourceTimer] = []

    var voiceDir: String { "\(home)/voice" }
    private var schedulePath: String { "\(home)/schedule.json" }

    init(home: String, shotPath: String, dryRun: Bool, simulateNetFailure: Bool = false, now: Date = Date()) {
        self.home = home
        self.shotPath = shotPath
        self.dryRun = dryRun
        self.simulateNetFailure = simulateNetFailure
        self.policyStore = PolicyStore(directoryURL: URL(fileURLWithPath: home, isDirectory: true))
        self.familyMailbox = FamilyMailbox(home: home)
        do {
            self.routineStore = try RoutineStore(file: URL(fileURLWithPath: home).appendingPathComponent("routine.json"))
            self.routineLoadError = nil
        } catch {
            self.routineStore = nil
            self.routineLoadError = "Не вдалося прочитати розпорядок. Потрібна перевірка батьками."
            log("routine store unavailable: \(error.localizedDescription)")
        }
        do {
            self.studyStore = try StudyAssignmentStore(file: URL(fileURLWithPath: home).appendingPathComponent("study-assignment.json"))
            self.studyLoadError = nil
        } catch {
            self.studyStore = nil
            self.studyLoadError = "Не вдалося прочитати завдання. Потрібна перевірка батьками."
            log("study store unavailable")
        }
        self.scheduleLast = now
        self.token = (try? String(contentsOfFile: "\(home)/token", encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if token.isEmpty { log("no token file - phone commands are refused") }

        switch policyStore.load() {
        case .existing(let loaded), .recovered(let loaded):
            policy = loaded
        case .fresh:
            policy = PersistedPolicy(schedule: loadSchedule())
            do {
                policy = try policyStore.save(policy, at: now)
            } catch {
                policyError = "policy-storage-unavailable: \(error)"
                policy.manualLock = PolicyLock(text: "tinyBell policy storage unavailable",
                                               actor: "recovery", changedAt: now.timeIntervalSince1970)
            }
        case .recoveryRequired(let reason):
            policyError = "policy-recovery-required: \(reason)"
            policy.manualLock = PolicyLock(text: "tinyBell policy recovery required",
                                           actor: "recovery", changedAt: now.timeIntervalSince1970)
        }

        if let end = policy.timerEnd, end <= now.timeIntervalSince1970 {
            var expired = policy
            if expired.timerLock == nil {
                expired.timerLock = PolicyLock(text: expired.timerText ?? Self.timerLockText,
                                               actor: "timer", changedAt: end)
            }
            expired.scheduleHolders = Array(Set(expired.scheduleHolders).union(
                scheduleOpenLocks(expired.schedule ?? [], at: now, calendar: calendar).compactMap {
                    if case .lock(_, let id) = $0 { return id }
                    return nil
                })).sorted()
            expired.timerEnd = nil
            expired.timerText = nil
            do {
                policy = try policyStore.save(expired, at: now)
            } catch {
                // Keep the screen fail-closed and retry persistence after a
                // storage repair/restart; do not publish the expired timer as
                // an unlocked desktop.
                policy = expired
                policyError = "policy-storage-unavailable: \(error)"
            }
        }
        refreshPolicyViewLocked()
        // The screen process runs as the child and plays these files: world-readable directory.
        try? FileManager.default.createDirectory(atPath: voiceDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o755])
    }

    @discardableResult
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    // MARK: commands

    /// Run a command from the phone (HTTP) or from the socket and return the new snapshot.
    func apply(_ command: Command) -> DeviceState { applyWithStatus(command).state }

    /// HTTP uses the status to avoid acknowledging a lock/unlock/timer change
    /// whose policy record was not durably committed.
    func applyWithStatus(_ command: Command) -> (state: DeviceState, status: Int) {
        if let result = familyMailbox.apply(command) {
            var state = snapshot()
            state.familyAcceptedID = result.acceptedID
            state.familyError = result.error
            return (state, result.error == nil ? 200 : 503)
        }
        let now = Date()
        effectLock.lock(); defer { effectLock.unlock() }
        switch command {
        case .routineScreenStatus:
            let first = locked { () -> Bool in
                let was = routineScreenSeen; routineScreenSeen = now.timeIntervalSince1970
                return was == nil || now.timeIntervalSince1970 - (was ?? 0) > 12
            }
            if first { publishRoutineAccessLocked(at: now) }
        case .routineConfigure, .routineStart, .routineFinish, .routineReleaseToday:
            let response = applyRoutine(command, at: now)
            publishRoutineAccessLocked(at: now)
            return response
        case .studySet, .studySubmit, .studyReview, .studyClear:
            let response = applyStudy(command, at: now)
            publishRoutineAccessLocked(at: now)
            return response
        case .blockInternet(let on):
            if runNetControl("setBlocked(\(on))", { try NetControl.setBlocked(on) }) {
                locked { state.internetBlocked = on }
                saveNet()
            }
        case .familyFilter(let on):
            if runNetControl("setFamilyFilter(\(on))", { try NetControl.setFamilyFilter(on) }) {
                locked { state.familyFilter = on }
                saveNet()
            }
        case .shutdown(let restart):
            startShutdown(restart: restart, now: now)
        case .cancelShutdown:
            cancelShutdown()
        case .setSchedule(let items):
            let kept = Array(items.prefix(Self.maxScheduleItems))
            let result = applyPolicyChange(at: now) { next, _, _ in
                next.schedule = kept.isEmpty ? nil : kept
                let ids = Set(kept.filter { $0.kind == "lock" }.map(\.id))
                next.scheduleHolders.removeAll { !ids.contains($0) }
            }
            if result.status == 200 {
                locked { scheduleLast = now }
                saveScheduleMirror(kept)
            }
            return result
        case .sleepMac:
            log("sleepMac: sleeping in 5 s")
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in
                change("/usr/bin/pmset", ["sleepnow"])
            }
        case .screenshot:
            // The old picture goes first, so /shot never answers with a stale one while
            // the screen shows its "Опікун 1 дивиться" banner and takes the new one.
            unlink(shotPath)
            locked { events.append(.screenshot) }
        case .playVoice:
            log("playVoice refused: only an uploaded voice note may queue it")
        default:
            switch command {
            case .lock, .unlock, .timer, .cancelTimer, .taskDone, .answerAsk:
                return applyPolicyChange(at: now) { next, state, events in
                    self.reducePolicyLocked(command, now: now, policy: &next, state: &state, events: &events)
                }
            default:
                locked { reduceLocked(command, now: now) }
            }
        }
        return (snapshot(), 200)
    }

    /// Commands that only change state or queue an event for the screen.
    private func reduceLocked(_ command: Command, now: Date) {
        let at = now.timeIntervalSince1970
        switch command {
        case .lock, .unlock:
            break // policy mutations are durably committed by applyPolicyChange
        case .ring, .message, .brightness, .volume, .mute,
             .pauseMedia, .say, .confetti, .closeApp, .wakeDisplay:
            events.append(command)   // the screen process runs these
        case .setTheme(let raw):
            state.overlayTheme = raw.isEmpty ? nil : raw
        case .setRingSound(let name):
            // Played from <home>/sounds/<name>: a bare file name or "" (default), never a path.
            if name.isEmpty || (!name.contains("/") && !name.hasPrefix(".") && name.count <= 120
                                && name.unicodeScalars.allSatisfy({ $0.value >= 32 })) {
                state.ringSound = name
            } else {
                log("setRingSound refused: not a plain file name")
            }
        case .night(let on):
            state.night = on
            events.append(.night(on))
            if on {
                events.append(.brightness(Self.nightBrightness))
                events.append(.volume(Self.nightVolume))
            }
        case .timer, .cancelTimer:
            break // policy mutations are durably committed by applyPolicyChange
        case .setTasks(let items):
            let texts = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(Self.maxTasks)
                .map { String($0.prefix(120)) }
            state.tasks = texts.isEmpty ? nil : texts.map { TaskItem(text: $0) }
        case .taskDone:
            break // task completion may extend a timer and is committed as policy
        case .askTime(let minutes):
            guard minutes > 0 else { break }
            state.ask = TimeAsk(minutes: min(minutes, 120), at: at)   // a newer ask replaces the older one
        case .answerAsk:
            break // ask approval may change the timer/lock policy
        case .presence(let app):
            state.frontApp = app.isEmpty ? nil : String(app.prefix(120))
        case .usage(let seconds):
            var clean: [String: Int] = [:]
            for (name, value) in seconds.prefix(64) { clean[String(name.prefix(80))] = min(max(value, 0), 86_400) }
            state.usage = clean
        case .reply(let text):
            let line = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
            if !line.isEmpty { state.lastReply = Reply(text: line, at: at) }
        default:
            break   // status, exportHistory (served over GET /history), applyPreset
        }
    }

    private func reducePolicyLocked(_ command: Command, now: Date,
                                    policy next: inout PersistedPolicy,
                                    state nextState: inout DeviceState,
                                    events nextEvents: inout EventLog) {
        let at = now.timeIntervalSince1970
        switch command {
        case .lock(let text):
            next.manualLock = PolicyLock(text: text, actor: "authorized-parent", changedAt: at)
        case .unlock:
            // A parent unlock clears lock causes, but an unexpired timer keeps
            // its original deadline and can lock again when it expires.
            next.manualLock = nil
            next.timerLock = nil
            next.scheduleHolders.removeAll()
        case .timer(let minutes, let text):
            guard minutes > 0 else { log("timer refused: \(minutes) minutes"); return }
            next.timerEnd = at + Double(min(minutes, 24 * 60)) * 60
            next.timerText = text.isEmpty ? nil : text
        case .cancelTimer:
            next.timerEnd = nil
            next.timerText = nil
        case .taskDone(let index):
            guard var tasks = nextState.tasks, tasks.indices.contains(index), !tasks[index].done else { return }
            tasks[index].done = true
            nextState.tasks = tasks
            if let end = next.timerEnd, end > at { next.timerEnd = end + Self.taskBonusSeconds }
        case .answerAsk(let approve):
            guard let ask = nextState.ask else { return }
            nextState.ask = nil
            guard approve else {
                nextEvents.append(.message(text: "Опікун 1: ні"))
                return
            }
            let extraSeconds = Double(ask.minutes) * 60
            if let end = next.timerEnd, end > at {
                next.timerEnd = end + extraSeconds
            } else {
                // Approval creates/extends a timer window and releases only an
                // expired timer lock. Manual locks always require an explicit
                // parent unlock; a schedule lock keeps its normal owner too.
                next.timerEnd = at + extraSeconds
                next.timerText = next.timerText ?? Self.timerLockText
                next.timerLock = nil
            }
            nextEvents.append(.message(text: "Опікун 1: так, +\(ask.minutes) хв"))
        default:
            return
        }
    }

    private func applyPolicyChange(at now: Date,
                                   _ mutate: (inout PersistedPolicy, inout DeviceState, inout EventLog) -> Void)
        -> (state: DeviceState, status: Int) {
        let (current, previousState, previousEvents) = locked { (policy, state, events) }
        var next = current
        var nextState = previousState
        var nextEvents = previousEvents
        mutate(&next, &nextState, &nextEvents)
        guard next != current else {
            locked {
                state = nextState
                events = nextEvents
                refreshPolicyViewLocked()
            }
            return (snapshot(), 200)
        }
        do {
            next = try policyStore.save(next, at: now)
            locked {
                policy = next
                state = nextState
                events = nextEvents
                policyError = nil
                refreshPolicyViewLocked()
            }
            return (snapshot(), 200)
        } catch {
            locked {
                policyError = "policy-storage-unavailable: \(error)"
                state.policyError = policyError
                state.locked = true
                state.lockText = "tinyBell policy storage unavailable"
            }
            return (snapshot(), 503)
        }
    }

    /// Project the durable causes into the legacy DeviceState contract.
    /// Manual ownership has priority, then an expired timer, then schedules.
    private func refreshPolicyViewLocked() {
        state.policyError = policyError
        state.schedule = policy.schedule
        state.timerEnd = policy.timerEnd
        state.timerText = policy.timerText
        if let owner = policy.manualLock ?? policy.timerLock {
            state.locked = true
            state.lockText = owner.text
        } else if let id = policy.scheduleHolders.last,
                  let owner = policy.schedule?.first(where: { $0.id == id }) {
            state.locked = true
            state.lockText = owner.text.isEmpty ? Self.scheduleLockText : owner.text
        } else {
            state.locked = false
            state.lockText = nil
        }
    }

    /// Network changes go through NetControl. When it throws, the state keeps
    /// what is really true (still unblocked, still unfiltered) and the failure is logged.
    private func runNetControl(_ what: String, _ body: () throws -> Void) -> Bool {
        if dryRun {
            log("dry-run: NetControl.\(what)\(simulateNetFailure ? " (simulated failure)" : "")")
            return !simulateNetFailure
        }
        do {
            try body()
            return true
        } catch {
            log("NetControl.\(what) failed, state unchanged: \(error)")
            return false
        }
    }

    /// A tool that changes the machine. In dry-run mode it is only logged.
    @discardableResult
    private func change(_ path: String, _ args: [String],
                        timeout: TimeInterval = 15, killOnTimeout: Bool = true) -> DaemonTool.Result? {
        if dryRun {
            log("dry-run: \(path) \(args.joined(separator: " "))")
            return DaemonTool.Result(status: 0, output: "")
        }
        return DaemonTool.run(path, args, timeout: timeout, killOnTimeout: killOnTimeout)
    }

    // MARK: shutdown

    private func startShutdown(restart: Bool, now: Date) {
        if locked({ state.shutdownAt != nil }) { change("/usr/bin/killall", ["shutdown"]) }   // the new request replaces the old
        let flag = restart ? "-r" : "-h"
        // shutdown forks and waits out the minute in the background. If it ever stays in the
        // foreground, a timeout must not kill it: that would cancel the shutdown.
        let result = change("/sbin/shutdown", [flag, "+1"], timeout: 5, killOnTimeout: false)
        guard let status = result, status.status == nil || status.status == 0 else {
            log("shutdown \(flag) +1 failed (exit \(String(describing: result?.status)))")
            locked { state.shutdownAt = nil }
            return
        }
        let verb = restart ? "перезавантажиться" : "вимкнеться"
        locked {
            state.shutdownAt = now.timeIntervalSince1970 + 60
            events.append(.message(text: "Mac \(verb) через 1 хвилину"))
        }
    }

    private func cancelShutdown() {
        change("/usr/bin/killall", ["shutdown"])   // exits 1 when nothing was pending: fine
        locked { state.shutdownAt = nil }
    }

    // MARK: timer

    /// Once a second. When the timer runs out the Mac locks with the timer's
    /// text (a lock that is already up stays as it is) and the timer is gone.
    /// A schedule window that is open at that moment takes the lock over, so
    /// the end of the window lifts it instead of leaving it up for the morning.
    func tickTimer(now: Date = Date()) {
        effectLock.lock(); defer { effectLock.unlock() }
        let at = now.timeIntervalSince1970
        let pending = locked { policy.timerEnd }
        if let end = pending, at >= end {
            let result = applyPolicyChange(at: now) { next, _, _ in
                guard let deadline = next.timerEnd, at >= deadline else { return }
                next.timerLock = next.timerLock ?? PolicyLock(text: next.timerText ?? Self.timerLockText,
                                                              actor: "timer", changedAt: deadline)
                let openIDs = scheduleOpenLocks(next.schedule ?? [], at: now, calendar: calendar).compactMap {
                    if case .lock(_, let id) = $0 { return id }
                    return nil
                }
                next.scheduleHolders = Array(Set(next.scheduleHolders).union(openIDs)).sorted()
                next.timerEnd = nil
                next.timerText = nil
            }
            if result.status != 200 {
                // A failed commit keeps the original deadline on disk. Hold
                // the visible desktop closed until the same transition can be
                // committed after storage repair or a daemon restart.
                locked {
                    policy.timerLock = policy.timerLock ?? PolicyLock(text: policy.timerText ?? Self.timerLockText,
                                                                      actor: "timer", changedAt: end)
                    policyError = result.state.policyError ?? "policy-storage-unavailable"
                    refreshPolicyViewLocked()
                }
            } else {
                log("timer ended - lock persisted")
            }
        }
        // The Mac is still here well after the minute is up: the shutdown did not happen.
        locked { if let due = state.shutdownAt, at > due + 120 { state.shutdownAt = nil } }
    }

    // MARK: schedule

    private func loadSchedule() -> [ScheduleItem]? {
        guard let data = FileManager.default.contents(atPath: schedulePath) else { return nil }
        guard let items = try? JSONDecoder().decode([ScheduleItem].self, from: data) else {
            log("schedule.json is unreadable - ignored")
            return nil
        }
        return items.isEmpty ? nil : Array(items.prefix(Self.maxScheduleItems))
    }

    /// Keep the pre-policy schedule file in sync for safe rollback to older
    /// daemon builds; policy.json remains the authoritative source.
    private func saveScheduleMirror(_ items: [ScheduleItem]) {
        do {
            try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
            try JSONEncoder().encode(items).write(to: URL(fileURLWithPath: schedulePath), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: schedulePath)
        } catch {
            log("schedule policy committed, but legacy schedule mirror failed: \(error)")
        }
    }

    // Internet block and family filter survive a daemon restart or reboot:
    // pf rules vanish on reboot and the phone must never show "off" while on.
    private struct NetSaved: Codable { var blocked: Bool; var family: Bool }
    private var netPath: String { "\(home)/net.json" }

    private func saveNet() {
        let saved = locked { NetSaved(blocked: state.internetBlocked, family: state.familyFilter ?? false) }
        do {
            try JSONEncoder().encode(saved).write(to: URL(fileURLWithPath: netPath), options: .atomic)
        } catch {
            log("cannot save net.json: \(error)")
        }
    }

    /// Re-apply the saved internet block and family filter at start.
    func restoreNet() {
        guard let data = FileManager.default.contents(atPath: netPath),
              let saved = try? JSONDecoder().decode(NetSaved.self, from: data) else { return }
        if saved.blocked { _ = apply(.blockInternet(true)); log("net: restored internet block") }
        if saved.family { _ = apply(.familyFilter(true)); log("net: restored family filter") }
    }

    /// Reconcile the persisted schedule owners before the server advertises
    /// readiness. Open finite windows resume; intentionally owner-held items
    /// with no end keep their ownership across reboot.
    func restoreScheduleLocks(now: Date = Date()) {
        effectLock.lock(); defer { effectLock.unlock() }
        let current = locked { policy }
        let items = current.schedule ?? []
        let openIDs = scheduleOpenLocks(items, at: now, calendar: calendar).compactMap { action -> String? in
            if case .lock(_, let id) = action { return id }
            return nil
        }
        let indefinite = Set(items.filter(isIndefiniteScheduleLock).map(\.id))
        let restored = Array(Set(openIDs).union(current.scheduleHolders.filter { indefinite.contains($0) })).sorted()
        guard restored != current.scheduleHolders else { return }
        let result = applyPolicyChange(at: now) { next, _, _ in next.scheduleHolders = restored }
        if result.status == 200 {
            locked { scheduleLast = now }
            for id in restored { log("schedule: restored lock \(id)") }
        }
    }

    private func isIndefiniteScheduleLock(_ item: ScheduleItem) -> Bool {
        guard item.kind == "lock", let start = clockMinutes(item.start) else { return false }
        guard let rawEnd = item.end, let end = clockMinutes(rawEnd) else { return true }
        return end == start
    }

    private func clockMinutes(_ value: String) -> Int? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    /// Every 30 s: fire what came due since the last run. If the process was
    /// frozen (the Mac slept), lock and unlock edges still apply in order, but
    /// reminders from the gap are dropped as stale.
    func tickSchedule(now: Date = Date()) {
        effectLock.lock(); defer { effectLock.unlock() }
        let (items, last): ([ScheduleItem], Date) = locked {
            (policy.schedule ?? [], scheduleLast)
        }
        guard !items.isEmpty else { locked { scheduleLast = now }; return }
        var actions = scheduleDue(items, from: last, to: now, calendar: calendar)
        if now.timeIntervalSince(last) > 120 {
            actions = actions.filter {
                switch $0 {
                case .lock, .unlock: return true
                case .message, .say: return false
                }
            }
        }
        guard !actions.isEmpty else { locked { scheduleLast = now }; return }
        for action in actions { log("schedule: \(action)") }
        let result = applyPolicyChange(at: now) { next, _, nextEvents in
            for action in actions {
                switch action {
                case .lock(_, let id):
                    if !next.scheduleHolders.contains(id) { next.scheduleHolders.append(id) }
                case .unlock(let id):
                    next.scheduleHolders.removeAll { $0 == id }
                case .message(let text): nextEvents.append(.message(text: text))
                case .say(let text): nextEvents.append(.say(text: text))
                }
            }
        }
        if result.status != 200 {
            log("schedule: policy persistence failed; retained prior committed state")
        } else {
            locked { scheduleLast = now }
        }
    }

    // MARK: snapshot

    /// The state as the phone and the screen see it. `shotAt` is read from the
    /// picture itself, so it changes exactly when a new /shot is ready.
    func snapshot() -> DeviceState {
        let shot = shotModificationTime()
        var result = locked {
            state.shotAt = shot
            state.events = events.events
            familyMailbox.attach(to: &state)
            return state
        }
        result.routine = routineStore?.snapshot()
        result.routineError = routineLoadError
        result.study = studyStore?.childView()
        result.studyError = studyLoadError
        return result
    }

    // MARK: Family routine. It never changes existing Lock ownership.

    private func applyRoutine(_ command: Command, at now: Date) -> (state: DeviceState, status: Int) {
        do {
            guard let store = routineStore else { throw RoutineError.unavailable }
            switch command {
            case .routineConfigure(let plan, let expectedRevision):
                try store.configure(plan, expectedRevision: expectedRevision, at: now, calendar: calendar)
            case .routineStart(let key): try store.start(key: key, at: now, calendar: calendar)
            case .routineFinish(let key): try store.finish(key: key, at: now, calendar: calendar)
            case .routineReleaseToday(let release): try store.releaseToday(release, at: now, calendar: calendar)
            default: throw RoutineError.unavailable
            }
            return (snapshot(), 200)
        } catch {
            var response = snapshot()
            response.routineError = (error as? RoutineError)?.errorDescription ?? "Не вдалося зберегти розпорядок."
            return (response, error is RoutineError ? 409 : 503)
        }
    }

    // Assignment completion releases only its own entertainment hold. It does
    // not change manual pause, timer, schedule, or routine completion.
    private func applyStudy(_ command: Command, at now: Date) -> (state: DeviceState, status: Int) {
        guard let store = studyStore else { return (snapshot(), 503) }
        do {
            switch command {
            case .studySet(let spec, let expectedRevision):
                try store.set(spec, expectedRevision: expectedRevision, at: now)
            case .studySubmit(let id, let revision, let written, let selections):
                try store.submit(id: id, revision: revision, written: written, selections: selections, at: now)
            case .studyReview(let id, let revision, let approve, let feedback, let completedOutsideApp):
                try store.review(id: id, revision: revision, approve: approve, feedback: feedback, completedOutsideApp: completedOutsideApp == true, at: now)
            case .studyClear(let id, let revision):
                try store.clear(id: id, revision: revision, at: now)
            default: return (snapshot(), 400)
            }
            return (snapshot(), 200)
        } catch {
            var response = snapshot()
            response.studyError = error.localizedDescription
            return (response, 409)
        }
    }

    func studyParentView() -> StudyParentView? { studyStore?.parentView() }

    /// The service publishes only a minimal, short-lived readiness record for
    /// an optional companion media app. This is not an OS access-control mechanism.
    private func publishRoutineAccessLocked(at now: Date = Date()) {
        let (manuallyLocked, seen) = locked { (state.locked || state.policyError != nil, routineScreenSeen) }
        let age = seen.map { now.timeIntervalSince1970 - $0 } ?? Double.infinity
        var access = RoutineAccessStatus(snapshot: routineStore?.snapshot(at: now, calendar: calendar),
                                         manualLocked: manuallyLocked, screenAvailable: age >= 0 && age < 12,
                                         studyBlocks: studyStore?.parentView().blocksEntertainment == true,
                                         studyAvailable: studyStore != nil, at: now)
        if access.allowed, let seen = seen { access.validUntil = min(access.validUntil, seen + 12) }
        let url = URL(fileURLWithPath: home).appendingPathComponent("routine-access.json")
        do {
            try JSONEncoder().encode(access).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        } catch { log("routine readiness unavailable: \(error.localizedDescription)") }
    }

    func publishRoutineAccess() {
        effectLock.lock(); defer { effectLock.unlock() }
        publishRoutineAccessLocked()
    }

    /// The private inbox endpoint can return the bounded mailbox history and
    /// outbox; ordinary state and IPC snapshots stay within the smaller cap.
    func familySnapshot() -> DeviceState {
        var result = snapshot()
        familyMailbox.attach(to: &result, full: true)
        return result
    }

    private func shotModificationTime() -> Double? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: shotPath),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return modified.timeIntervalSince1970
    }

    // MARK: voice notes

    /// Save an uploaded voice note and tell the screen to play it. Nil if it cannot be saved.
    func storeVoice(_ audio: Data) -> String? {
        let id: String = locked {
            lastVoiceID = max(Int(Date().timeIntervalSince1970 * 1000), lastVoiceID + 1)
            return String(lastVoiceID)
        }
        let path = "\(voiceDir)/\(id).m4a"
        do {
            try FileManager.default.createDirectory(atPath: voiceDir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
            try audio.write(to: URL(fileURLWithPath: path), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        } catch {
            log("voice note not saved: \(error)")
            return nil
        }
        removeOldVoiceNotes()
        locked { events.append(.playVoice(id: id)) }   // after the file is complete and readable
        return id
    }

    /// Voice notes live for ten minutes: long enough to play, then gone.
    func removeOldVoiceNotes(now: Date = Date()) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: voiceDir) else { return }
        for name in names {
            let path = "\(voiceDir)/\(name)"
            guard let attributes = try? manager.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > 10 * 60 else { continue }
            try? manager.removeItem(atPath: path)
        }
    }

    // MARK: battery and idle time

    func pollBattery() {
        guard let result = DaemonTool.run("/usr/bin/pmset", ["-g", "batt"], capture: true, timeout: 10),
              result.succeeded, let reading = parsePmsetBattery(result.output) else { return }
        locked {
            state.battery = reading.percent
            state.charging = reading.charging
        }
    }

    func pollIdle() {
        // The small form of the query (4 KB); plain `ioreg -c IOHIDSystem` prints 360 KB.
        guard let result = DaemonTool.run("/usr/sbin/ioreg", ["-r", "-c", "IOHIDSystem", "-d", "1"], capture: true, timeout: 10),
              result.succeeded, let seconds = parseHIDIdleSeconds(result.output) else { return }
        locked { state.idleSeconds = seconds }
    }

    // MARK: background work

    /// Start the tickers: timer 1 s, schedule 30 s, idle 30 s, battery 60 s,
    /// voice clean-up 60 s. Slow tools get their own queue so they never delay the timer.
    func startBackground() {
        every(1, "timer") { self.tickTimer() }
        every(5, "routine-access") { self.publishRoutineAccess() }
        every(30, "schedule", firstAfter: 30) { self.tickSchedule() }
        every(30, "idle") { self.pollIdle() }
        every(60, "battery") { self.pollBattery() }
        every(60, "voice", firstAfter: 60) { self.removeOldVoiceNotes() }
    }

    private func every(_ seconds: Double, _ label: String, firstAfter: Double = 0, _ body: @escaping () -> Void) {
        let ticker = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "tinybelld.\(label)"))
        ticker.schedule(deadline: .now() + firstAfter, repeating: seconds, leeway: .milliseconds(200))
        ticker.setEventHandler(handler: body)
        ticker.resume()
        tickers.append(ticker)
    }
}
