import Foundation
import TinyBellCore

// User-session screen process (LaunchAgent). It polls the daemon for the
// device state and drives the kiosk overlay: lock, message, ring. The lock
// is authoritative in the daemon, so it survives sleep, reboot and a dropped
// socket - the overlay only clears when the daemon reports unlocked.
//
// v2 (docs/features-v2.md) adds, all of it visible to the child: spoken text,
// voice notes, confetti, the night tint, the countdown pill, the child's card
// (call an adult, tasks), quick replies, a screenshot that announces itself with a
// red banner first, and the front app / app-time report.
//
// No keystroke logging. The only microphone use is the walkie-talkie: the mic
// opens solely while a call is accepted and the child holds push-to-talk, a
// red banner shows for exactly that time, and nothing is recorded. The agent
// is visible.

let socketPath = "/var/run/tinybell.sock"

#if canImport(AppKit)
import AppKit
import AVFoundation

final class ScreenAgent: NSObject, NSApplicationDelegate {
    private static let maximumDaemonSilence: TimeInterval = 5
    private let overlay = LockOverlay()
    private let intercom = IntercomOverlay()
    private let transport = IntercomTransport()
    private var state = OverlayState()
    private let client = IPCClient(path: socketPath)
    private var timer: Timer?

    // v2. Output-only helpers; windows are made on first use, after launch.
    private let speaker = Speaker()
    private let voiceNotes = VoiceNotes()
    private let confetti = Confetti()
    private let nightTint = NightTint()
    private let screenshot = ScreenshotFlow()
    private lazy var pill = CountdownPill()
    private lazy var childPanel = ChildPanel()
    private lazy var familyPanel = FamilyPanel()
    private lazy var routineWindow = RoutineQuestWindow()
    private lazy var studyWindow = StudyWindow()
    private var lastAutoStudyID: String?
    private var lastStudyPhase: StudyPhase?
    private var overlayReplyIDs: [String: String] = [:]
    private var browserObserver: NSObjectProtocol?
    private var routineObserver: NSObjectProtocol?
    private var studyObserver: NSObjectProtocol?
    private var lockVisibilityObservers: [NSObjectProtocol] = []
    private var lastBrowserReminder = Date.distantPast
    private var lastDaemonContact: Date?
    private lazy var usage = UsageTracker(send: { [weak self] command in self?.send(command, what: "report") })

    /// The child's own requests (ask for time, task done, reply, presence, usage)
    /// go to the daemon from here, so a slow socket never stalls the screen.
    private let ipcQueue = DispatchQueue(label: "tinybell.screen.ipc")

    /// The last snapshot the daemon gave, for the pill and the card.
    private var latest: DeviceState?
    private var companionMediaBundleIdentifier: String? {
        guard let value = ProcessInfo.processInfo.environment["TINYBELL_COMPANION_MEDIA_BUNDLE_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
    /// `state.ringSound` from the last snapshot: the clip a ring plays.
    private var ringSoundName: String?
    /// Relay link and adult presence, for the call button.
    private var linkUp = false
    private var parentOnline: Bool?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // Ask once for microphone permission for the walkie-talkie. This only
        // asks; nothing is captured until a live call with push-to-talk held.
        if #available(macOS 10.14, *) {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            log("mic permission: \(status.rawValue) (0 asked never, 2 denied, 3 allowed)")
            if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { ok in log("mic permission answer: \(ok)") }
            }
        }
        // Walkie-talkie wiring. IntercomTransport is the WebSocket link to the
        // the home server relay: inbound frames go to intercom.receive(_:), intercom's
        // own frames go out through transport.send. The mic hooks start and
        // stop the on-device capture, and the live hook gates playback of the
        // parent's voice. The red "mic live" banner is driven inside
        // IntercomOverlay by session.micIsOpen - the disclosure the owner
        // required. startCapture is reached only from micDidOpen, and it also
        // refuses unless intercom.micIsOpen is true (transport.micPermit).
        intercom.onSignalOut = { [weak self] frame in
            if case .frame = frame {} else { log("intercom out: \(frame)") }
            self?.transport.send(frame)
        }
        intercom.micDidOpen = { [weak self] in
            log("intercom mic open")
            self?.transport.startCapture()
        }
        intercom.micDidClose = { [weak self] in
            self?.transport.stopCapture()
            log("intercom mic closed")
        }
        intercom.liveDidChange = { [weak self] live in
            log("intercom call live: \(live)")
            self?.transport.setPlayback(live)
        }
        transport.micPermit = { [weak self] in self?.intercom.micIsOpen == true }
        transport.onSignal = { [weak self] signal in
            if case .frame = signal {} else { log("intercom in: \(signal)") }   // pictures: no line per frame
            self?.intercom.receive(signal)
        }
        // A vanished parent or a dropped relay link ends the call: no panel
        // is left up and no mic is left open for a call nobody can hear.
        transport.onPeer = { [weak self] online in
            log("intercom peer \(online ? "online" : "offline")")
            self?.parentOnline = online
            if !online { self?.intercom.receive(.hangUp) }
        }
        transport.onLink = { [weak self] up in
            log("intercom relay link \(up ? "up" : "down")")
            self?.linkUp = up
            if !up {
                self?.parentOnline = nil   // unknown until the relay says again
                self?.intercom.receive(.hangUp)
            }
        }
        transport.start()
        overlay.onChildDismiss = { [weak self] in
            guard let self = self else { return }
            if self.state.childDismiss() {
                log("child dismissed message")
                let style = PerimeterStyle.resolve(screen: self.state.screen, theme: self.lastTheme)
                self.overlay.render(self.state.screen, style: style)
                self.refreshChrome()
            }
        }
        // v2 wiring. Quick replies and the card go to the daemon as the child's
        // own (unprivileged) requests: reply, askTime, taskDone.
        overlay.onReply = { [weak self] text in
            log("quick reply: \(text)")
            self?.send(.reply(text), what: "reply")
        }
        // Long written answers go to the existing private, durable family
        // mailbox, not the public legacy hundred-character quick-reply field.
        overlay.onTypedReply = { [weak self] recipient, text, completion in
            guard let self = self else { completion(false); return }
            let key = recipient.rawValue + "\u{0}" + text
            let id = self.overlayReplyIDs[key] ?? UUID().uuidString
            if self.overlayReplyIDs.count >= 16 && self.overlayReplyIDs[key] == nil { self.overlayReplyIDs.removeAll() }
            self.overlayReplyIDs[key] = id
            self.send(.familySend(id: id, recipient: recipient, text: text), what: "written reply", done: { snapshot in
                self.latest = snapshot
                let saved = snapshot.familyError == nil && snapshot.familyAcceptedID == id
                if saved { self.overlayReplyIDs.removeValue(forKey: key) }
                completion(saved); self.refreshFamily()
            }, failed: { completion(false) })
        }
        pill.onAsk = { [weak self] in self?.askMoreTime() }
        childPanel.onCall = { [weak self] in
            guard let self = self else { return }
            // Only rings the parent. The mic stays shut until a live call and
            // the child's own push-to-talk.
            log("child requests an adult call: \(self.intercom.requestCall() ? "ringing" : "not started")")
        }
        childPanel.onTaskDone = { [weak self] index in
            log("task \(index) done")
            self?.send(.taskDone(index), what: "taskDone")
        }
        overlay.onOpenMessages = { [weak self] in self?.familyPanel.open() }
        overlay.onOpenRoutine = { [weak self] in self?.routineWindow.show() }
        overlay.onOpenStudy = { [weak self] in self?.studyWindow.show() }
        childPanel.onRoutine = { [weak self] in self?.routineWindow.show() }
        childPanel.onStudy = { [weak self] in self?.studyWindow.show() }
        if let bundleIdentifier = companionMediaBundleIdentifier {
            childPanel.onOpenMediaApp = {
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        routineWindow.onFamily = { [weak self] in self?.familyPanel.open() }
        routineWindow.onVisibilityChange = { [weak self] in self?.refreshChrome() }
        routineWindow.onStep = { [weak self] action, key in
            guard let self = self else { return }
            self.send(action == "start" ? .routineStart(key) : .routineFinish(key), what: "routine", done: { snapshot in
                self.latest = snapshot
                self.routineWindow.update(snapshot.routine, connected: true, covered: self.state.screen != .hidden,
                                          error: snapshot.routineError, acknowledge: true)
                self.refreshChrome()
            }, failed: {
                self.routineWindow.update(nil, connected: false, covered: self.state.screen != .hidden,
                                          error: "Немає відповіді tinyBell. Спробуй ще раз.", acknowledge: true)
            })
        }
        routineObserver = DistributedNotificationCenter.default().addObserver(forName: Notification.Name("dev.tinybell.openRoutine"), object: nil, queue: .main) { [weak self] _ in
            self?.routineWindow.show()
        }
        studyObserver = DistributedNotificationCenter.default().addObserver(forName: Notification.Name("dev.tinybell.openStudy"), object: nil, queue: .main) { [weak self] _ in
            self?.studyWindow.show()
        }
        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
            lockVisibilityObservers.append(workspaceNotifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.overlay.maintainLockVisibility()
            })
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            lockVisibilityObservers.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main) { [weak self] _ in
                self?.overlay.maintainLockVisibility()
            })
        }
        studyWindow.onFamily = { [weak self] in self?.familyPanel.open() }
        studyWindow.onVisibilityChange = { [weak self] in self?.refreshChrome() }
        studyWindow.onSubmit = { [weak self] id, revision, written, selections in
            guard let self = self else { return }
            self.send(.studySubmit(id: id, revision: revision, written: written, selections: selections), what: "assignment response", done: { snapshot in
                self.latest = snapshot
                self.studyWindow.update(snapshot.study, connected: true, covered: self.state.screen != .hidden,
                                        error: snapshot.studyError, acknowledge: true)
                self.refreshChrome()
            }, failed: {
                self.studyWindow.update(nil, connected: false, covered: self.state.screen != .hidden,
                                        error: "Немає відповіді tinyBell. Спробуй ще раз.", acknowledge: true)
            })
        }
        browserObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                       object: nil, queue: .main) { [weak self] note in self?.foregroundChanged(note) }
        familyPanel.onSend = { [weak self] id, recipient, text, completion in
            guard let self = self else { completion(.failed("Немає зв’язку")); return }
            self.send(.familySend(id: id, recipient: recipient, text: text), what: "family send", done: { snapshot in
                self.latest = snapshot
                if snapshot.familyError == nil && snapshot.familyAcceptedID == id {
                    completion(.savedOnMac)
                } else { completion(.failed("Не збережено. Повтори надсилання.")) }
                self.refreshFamily()
            }, failed: { completion(.failed("Немає зв’язку. Надсилання не підтверджено.")) })
        }
        familyPanel.onRetry = { [weak self] id, recipient, text in
            self?.send(.familySend(id: id, recipient: recipient, text: text), what: "family retry", done: { snapshot in
                self?.latest = snapshot
                self?.refreshFamily()
            })
        }
        familyPanel.onRead = { [weak self] id, _, completion in
            self?.send(.familyRead(id: id), what: "family read", done: { snapshot in
                completion(snapshot.familyError == nil && snapshot.familyAcceptedID == id)
            }, failed: { completion(false) })
        }
        familyPanel.onDraft = { [weak self] recipient, text in
            self?.send(.familyDraft(recipient: recipient, text: text), what: "family draft")
        }
        familyPanel.onCall = { [weak self] in _ = self?.intercom.requestCall() }
        familyPanel.onAskTime = { [weak self] in self?.askMoreTime() }
        _ = state.apply(.lock(text: "Перевіряємо стан tinyBell…"))
        overlay.render(state.screen, style: .none)
        refreshFamily()
        usage.start()
        // Poll once a second. A lock stays up if the daemon is unreachable.
        let heartbeat = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.failClosedIfDaemonIsStale()
            self.overlay.maintainLockVisibility()
            self.poll()
        }
        heartbeat.tolerance = 0.25
        timer = heartbeat
        // The default-mode scheduledTimer pauses during modal panels and
        // event tracking. Keep lock repair alive in AppKit's common modes.
        RunLoop.main.add(heartbeat, forMode: .common)
        poll()
    }

    private var lastTheme: String?

    private var lastError: String?

    // Seq of the last event run. Nil until the first poll, which only records
    // the current top so old events are not replayed after a restart.
    private var lastSeq: Int?

    /// Run phone commands queued by the daemon. Returns true when the overlay
    /// changed (a message arrived).
    private func runNewEvents(_ events: [Event]) -> Bool {
        let top = events.last?.seq ?? 0
        guard var seen = lastSeq else { lastSeq = top; return false }
        if top < seen { seen = 0 }   // daemon restarted, seq began again
        var changed = false
        for e in EventLog.newer(than: seen, in: events) {
            log("event \(e.seq): \(e.command)")
            switch e.command {
            case .ring:
                Media.ring(soundURL: RingSounds.url(for: ringSoundName))
            case .message:
                changed = state.apply(e.command) || changed
                // Ring after this poll draws the message, not before.
                let clip = RingSounds.url(for: ringSoundName)
                DispatchQueue.main.async { Media.ring(soundURL: clip) }
            case .brightness(let v):
                Brightness.set(v)
            case .volume(let v):
                Media.setVolume(v)
            case .mute(let on):
                Media.setMuted(on)
            case .pauseMedia:
                Media.pause()
            case .say(let text):
                speaker.say(text)
            case .confetti(let kind, let text):
                confetti.show(kind: kind, text: text)
            case .closeApp(let name):
                AppCloser.close(matching: name)
            case .wakeDisplay:
                Wake.userActivity()
            case .playVoice(let id):
                voiceNotes.play(id: id)
            case .screenshot:
                screenshot.run()
            case .night(let on):
                nightTint.set(on)
            default:
                break
            }
            seen = e.seq
        }
        lastSeq = seen
        return changed
    }

    private var pollInFlight = false
    private func poll() {
        guard !pollInFlight else { return }
        pollInFlight = true
        let client = self.client
        let currentSupportsRoutine = latest?.routine != nil
        ipcQueue.async { [weak self] in
            let result: Result<DeviceState, Error>
            do {
                var snapshot = try client.send(currentSupportsRoutine ? .routineScreenStatus : .status)
                if !currentSupportsRoutine && snapshot.routine != nil { snapshot = try client.send(.routineScreenStatus) }
                result = .success(snapshot)
            } catch {
                // Allows the existing older daemon to remain usable during a
                // supervised update/rollback without an indefinite UI wait.
                if currentSupportsRoutine, let fallback = try? client.send(.status) { result = .success(fallback) }
                else { result = .failure(error) }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.pollInFlight = false; self.receivePoll(result)
            }
        }
    }
    private func receivePoll(_ result: Result<DeviceState, Error>) {
        let snapshot: DeviceState
        switch result {
        case .success(let value): snapshot = value; lastError = nil
        case .failure(let error):
            let e = "\(error)"
            if e != lastError { log("daemon unreachable: \(e)"); lastError = e }
            failClosedAfterDaemonLoss()
            refreshFamily()
            routineWindow.update(nil, connected: false, covered: state.screen != .hidden, error: "Немає зв’язку з tinyBell.")
            studyWindow.update(nil, connected: false, covered: state.screen != .hidden, error: "Немає зв’язку з tinyBell.")
            return
        }
        latest = snapshot
        lastDaemonContact = Date()
        ringSoundName = snapshot.ringSound   // events below ring with the clip in force now
        var changed = state.syncLock(from: snapshot)
        changed = runNewEvents(snapshot.events ?? []) || changed
        if changed || snapshot.overlayTheme != lastTheme {
            lastTheme = snapshot.overlayTheme
            let style = PerimeterStyle.resolve(screen: state.screen, theme: snapshot.overlayTheme)
            overlay.render(state.screen, style: style)
            log("render \(state.screen) style=\(style) screens=\(NSScreen.screens.count)")
        }
        overlay.maintainLockVisibility()
        // The tint follows the daemon's state, so it also returns after an agent
        // restart (events from before the restart are not replayed).
        if let night = snapshot.night { nightTint.set(night) }
        refreshChrome()
    }

    private func failClosedIfDaemonIsStale() {
        guard let lastDaemonContact,
              Date().timeIntervalSince(lastDaemonContact) > Self.maximumDaemonSilence else { return }
        failClosedAfterDaemonLoss()
    }

    private func failClosedAfterDaemonLoss() {
        if !state.isLocked {
            _ = state.apply(.lock(text: "Немає відповіді tinyBell. Екран заблоковано до відновлення зв’язку."))
            let style = PerimeterStyle.resolve(screen: state.screen, theme: lastTheme)
            overlay.render(state.screen, style: style)
            log("render locked fail-closed after IPC loss")
        }
        overlay.maintainLockVisibility()
    }

    // MARK: pill and card

    /// Hide the pill and the card under a lock or message; otherwise show what
    /// the daemon reports.
    private func refreshChrome() {
        refreshFamily()
        guard let s = latest else { return }
        let covered = state.screen != .hidden
        pill.update(timerEnd: s.timerEnd, askPending: s.ask != nil, overlayShowing: covered)
        routineWindow.update(s.routine, connected: true, covered: covered, error: s.routineError)
        studyWindow.update(s.study, connected: true, covered: covered, error: s.studyError)
        overlay.setStudyAvailable(s.study != nil)
        childPanel.update(tasks: s.tasks, call: callState(), hidden: covered || routineWindow.hasFocus || studyWindow.isVisible,
                          routine: s.routine, study: s.study)
        if let study = s.study {
            let newTask = study.id != lastAutoStudyID
            let returned = lastStudyPhase != .retry && study.phase == .retry
            lastAutoStudyID = study.id; lastStudyPhase = study.phase
            if (newTask || returned), study.phase != .complete, !studyWindow.isVisible { studyWindow.show() }
        } else {
            lastAutoStudyID = nil; lastStudyPhase = nil
        }
    }

    private func refreshFamily() {
        let messages = latest?.familyMessages ?? []
        let fresh = lastDaemonContact.map { Date().timeIntervalSince($0) < 30 } ?? false
        let connection: FamilyPanel.Connection = fresh && linkUp ? .connected : (lastDaemonContact == nil ? .unknown : .offline)
        let call: FamilyPanel.Call
        switch callState() {
        case .ready: call = .ready
        case .busy: call = .busy
        case .unavailable(let reason): call = .unavailable(reason)
        }
        familyPanel.update(connection: connection,
                           pendingCount: messages.filter { $0.direction == .outgoing && ($0.status == .pending || $0.status == .failed) }.count,
                           unreadCount: messages.filter { $0.direction == .incoming && $0.status != .read }.count,
                           locked: latest?.locked ?? true, lockReason: latest?.lockText,
                           lastContact: lastDaemonContact, messages: messages, drafts: latest?.familyDrafts,
                           call: call, askPending: latest?.ask != nil,
                           serviceProblem: latest?.familyError != nil ? "Не вдалося зберегти повідомлення" : (latest?.policyError != nil ? "tinyBell потребує перевірки" : nil))
    }

    /// App-level reminder requested by the parent. No app is killed or
    /// intercepted; the child's administrator account is left unchanged.
    private func foregroundChanged(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        if state.screen == .hidden && familyPanel.isOpen { familyPanel.close() }
        guard state.screen == .hidden, latest?.routine?.plan.browserReminder == true,
              Date().timeIntervalSince(lastBrowserReminder) >= 90 else { return }
        var registered = Set<String>()
        if #available(macOS 12.0, *), let url = URL(string: "https://example.invalid/") {
            registered = Set(NSWorkspace.shared.urlsForApplications(toOpen: url).compactMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() })
        }
        let excludedBundleIDs = Set([companionMediaBundleIdentifier?.lowercased()].compactMap { $0 })
        guard BrowserReminderRule.matches(bundleID: app.bundleIdentifier, registeredBrowsers: registered,
                                          excludedBundleIDs: excludedBundleIDs) else { return }
        lastBrowserReminder = Date()
        childPanel.showBrowserReminder()
    }

    private func callState() -> ChildPanel.Call {
        if !intercom.isIdle { return .busy }
        if !linkUp { return .unavailable("Немає зв'язку") }
        if parentOnline == false { return .unavailable("Опікун не в мережі") }
        if !intercom.canRequestCall { return .unavailable("Зачекай хвилинку") }
        return .ready
    }

    private func askMoreTime() {
        log("child asks for 15 more minutes")
        send(.askTime(minutes: 15), what: "askTime",
             done: { [weak self] reply in
                 self?.latest = reply   // shows the pending ask at once
                 self?.refreshChrome()
             },
             failed: { [weak self] in self?.pill.askFailed() })
    }

    // MARK: child requests to the daemon

    /// Send one of the child's own commands off the main thread. The socket
    /// allows these from an unprivileged peer: status, presence, usage, askTime,
    /// taskDone, reply.
    private func send(_ command: Command, what: String,
                      done: ((DeviceState) -> Void)? = nil, failed: (() -> Void)? = nil) {
        let client = self.client
        ipcQueue.async {
            do {
                let reply = try client.send(command)
                if let done = done { DispatchQueue.main.async { done(reply) } }
            } catch {
                log("\(what) not sent: \(error)")
                if let failed = failed { DispatchQueue.main.async { failed() } }
            }
        }
    }
}

func log(_ s: String) {
    FileHandle.standardError.write(Data("\(Date()) tinybell-screen: \(s)\n".utf8))
}

let app = NSApplication.shared
let agent = ScreenAgent()
app.delegate = agent
app.run()

#else

// No AppKit on this host (CI, Linux). Report state once and exit; the kiosk
// overlay only exists on the child Mac.
let client = IPCClient(path: socketPath)
do {
    let snapshot = try client.send(.status)
    print("tinybell-screen: connected, locked=\(snapshot.locked)")
} catch {
    FileHandle.standardError.write(Data("tinybell-screen: \(error)\n".utf8))
    exit(1)
}

#endif
