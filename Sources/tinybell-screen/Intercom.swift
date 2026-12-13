#if canImport(AppKit)
import AppKit
import TinyBellCore

/// Walkie-talkie panel on the child's Mac. It makes the channel visible and
/// consent-based, the boundary the owner set:
///   - an incoming call shows a ringing panel the child accepts or declines;
///   - audio flows only after accept, and only while a hold-to-talk button
///     is pressed;
///   - a loud red "mic live" banner is on screen for the whole time the mic
///     is open, driven by `session.micIsOpen` alone;
///   - nothing is recorded and nothing listens on its own.
///
/// The video call adds the child's camera on the same terms:
///   - it turns on only from the child's own tap, "Прийняти з камерою" or
///     "Камера" in a live call; no signal from the relay can turn it on;
///   - a red "Камера увімкнена" label and the child's own small picture are on
///     screen for the whole time it is on, driven by `session.cameraIsOpen`;
///   - it stops on camera off, hang up, decline, a reset call, a vanished
///     parent, a lost link or a quit; nothing is recorded.
///
/// The state machine is `IntercomSession` in TinyBellCore. This class draws
/// it and reports the child's actions out to the relay through `onSignalOut`.
/// Opening and closing the real microphone is the audio transport
/// (IntercomTransport), behind `micDidOpen` / `micDidClose`. The camera is
/// `IntercomCamera` (Camera.swift), owned and driven from here: its pictures
/// leave as `frame` signals through `onSignalOut`.
final class IntercomOverlay {
    /// Send a signal to the parent over the the home server relay.
    var onSignalOut: ((IntercomSignal) -> Void)?
    /// The audio transport starts capturing. Fired when the mic opens (call
    /// accepted and the child holding push-to-talk), after the banner is up.
    var micDidOpen: (() -> Void)?
    /// The audio transport stops capturing. Fired once for every `micDidOpen`,
    /// before the banner goes down, however the mic closed: release, hang up,
    /// remote hang up or a lost link.
    var micDidClose: (() -> Void)?
    /// The call entered (true) or left (false) the live state. It gates
    /// playback of the parent's voice.
    var liveDidChange: ((Bool) -> Void)?

    /// True only while the mic is open: live call and the child holding
    /// push-to-talk. The transport reads this as its independent consent check.
    var micIsOpen: Bool { session.micIsOpen }

    /// No call of any kind is going on.
    var isIdle: Bool { session.state == .idle }

    /// The child may start a call now: no call going on, and not right after
    /// their last attempt (so the button cannot be hammered at the parent).
    var canRequestCall: Bool {
        session.state == .idle && Date().timeIntervalSince(lastChildRequest) >= IntercomOverlay.callCooldown
    }

    /// Seconds before the child can ring again.
    static let callCooldown: TimeInterval = 8
    /// A call the parent does not answer is hung up after this long.
    static let callTimeout: TimeInterval = 45

    /// `ringing` is the parent calling in; `calling` is the child calling out.
    private enum PanelMode { case ringing, calling, live }

    private var session = IntercomSession()
    private var lastChildRequest = Date.distantPast
    private var callTimer: Timer?
    private var panel: NSWindow?
    private var panelMode: PanelMode?
    private var banner: NSView?
    private var parentLabel: NSTextField?
    private var talkButton: HoldToTalkButton?
    /// The parent is holding their own push-to-talk. Display only: it never
    /// reaches `session`, whose `talking` is the child's own button.
    private var parentTalking = false
    // What the outward hooks last heard, so every open gets exactly one close.
    private var micHookOpen = false
    private var liveHook = false

    // The video call. The camera is the child's own; the rest is display only.
    private let camera = IntercomCamera()
    private var cameraHookOpen = false
    /// The parent heard `video(true)` for this camera, so it is told `video(false)` when it stops.
    private var cameraAnnounced = false
    /// Ticket of a camera permission question that is still open; 0 when none.
    private var cameraAsk = 0
    private var cameraAskCount = 0
    /// What the child sees next to the camera button when the camera did not start.
    private var cameraNote: String?
    /// The parent marked the ringing call as a video call: "Прийняти з камерою" is offered.
    /// Display only: it never reaches `session`.
    private var incomingVideo = false
    /// The parent's camera is on, so their picture has room on the panel. Display only.
    private var parentVideo = false
    private var titleField: NSTextField?
    private var hintLabel: NSTextField?
    private var acceptCameraButton: FlatButton?
    private var cameraButton: FlatButton?
    private var cameraBadge: CameraBadge?
    private var cameraNoteLabel: NSTextField?
    private var remoteView: RemoteVideoView?
    private var previewView: CameraPreviewView?

    init() {
        // A second check on the camera itself, like `micPermit` for the mic.
        camera.permit = { [weak self] in self?.session.cameraIsOpen == true }
        camera.onFrame = { [weak self] jpg, ticket in
            DispatchQueue.main.async { self?.cameraFrame(jpg, ticket: ticket) }
        }
        camera.onFailure = { [weak self] why in self?.cameraFailed(why) }
    }

    // MARK: inbound (relay -> screen)

    /// Apply a frame received from the parent over the relay, then redraw.
    func receive(_ signal: IntercomSignal) {
        switch signal {
        case .talk(let on):
            // The parent's push-to-talk. It only shows "Опікун 1 говорить". Applying
            // it to the session would let a remote message open the child's mic.
            guard session.state == .live else { return }
            parentTalking = on
            parentLabel?.isHidden = !on
            return
        case .video(let on):
            // The parent's own camera, like `talk`: display only. It marks a
            // ringing call as a video call or shows their picture in a live one.
            // It never reaches `session`, so no message can turn on OUR camera.
            showParentVideo(on)
            return
        case .frame(let jpg):
            showParentFrame(jpg)
            return
        case .request(let from) where from != .parent:
            return   // the parent cannot ring itself on the child's behalf
        case .accept where session.state != .ringing(from: .child):
            return   // only the child's own tap accepts a call from the parent
        default:
            break
        }
        guard session.apply(signal) else { return }
        commit()
    }

    // MARK: outbound (child action -> relay)

    /// The child taps "Подзвонити опікуну 1". This only RINGS the parent: it sends
    /// `request(from: child)` and shows the "calling" panel, which has no
    /// accept and no push-to-talk. The call goes live only when the parent's
    /// `accept` arrives (receive() honours it only in `ringing(from: child)`),
    /// and even then the mic stays shut until the child holds push-to-talk in
    /// the live panel. Returns true when the request went out.
    @discardableResult
    func requestCall() -> Bool {
        guard canRequestCall else { return false }
        lastChildRequest = Date()
        emit(.request(from: .child))
        return session.state == .ringing(from: .child)
    }

    // The child accepts only a call the PARENT started. Their own outgoing call
    // can never be accepted from this side, whatever the panel shows.
    private func acceptTapped() {
        guard session.state == .ringing(from: .parent) else { return }
        emit(.accept)
    }
    private func declineTapped() { emit(.decline) }
    private func hangUpTapped() { emit(.hangUp) }
    private func talkDown() { guard !session.talking else { return }; emit(.talk(true)) }
    private func talkUp() { guard session.talking else { return }; emit(.talk(false)) }

    // MARK: the child's camera (child action -> relay)

    // "Прийняти з камерою": accepts the call like "Прийняти", then asks for the
    // camera. Only offered when the parent marked the call as a video call.
    private func acceptWithCameraTapped() {
        guard session.state == .ringing(from: .parent), incomingVideo else { return }
        emit(.accept)
        requestCamera()
    }

    // The child's own tap on the camera button of a live call: on when it is off,
    // off when it is on.
    private func cameraTapped() {
        if session.cameraOn { cameraOffTapped() } else { requestCamera() }
    }

    // THE ONLY WAYS THE CAMERA STARTS are the two taps above, and both end here.
    // No received signal reaches this function. The system permission is asked
    // on the first tap; nothing is captured until the answer is yes and the
    // session itself says the camera is open (live call + this child's choice).
    private func requestCamera() {
        guard session.state == .live, !session.cameraOn, cameraAsk == 0 else { return }
        cameraNote = nil
        cameraAskCount += 1
        let ask = cameraAskCount
        cameraAsk = ask
        camera.ensureAccess(willAsk: { [weak self] in
            // The system question must not hide behind the screen-saver-level panel.
            self?.panel?.level = .normal
        }, done: { [weak self] access in
            guard let self = self else { return }
            self.panel?.level = .screenSaver
            self.panel?.orderFrontRegardless()
            // The call may have ended, or the child may have changed their mind,
            // while the question was on screen.
            guard self.cameraAsk == ask, self.session.state == .live else { return }
            self.cameraAsk = 0
            guard access == .allowed else {
                self.cameraNote = IntercomOverlay.note(for: .denied)
                self.renderToMatchState()
                return
            }
            if self.session.setCamera(true) { self.commit() }
        })
    }

    // The child's own tap on "Вимкнути камеру": the parent is told, the capture
    // stops, and then the label goes (commit closes before it draws).
    private func cameraOffTapped() {
        cameraAsk = 0
        cameraNote = nil
        guard session.cameraOn else { return }
        session.setCamera(false)
        endAnnouncement()
        commit()
    }

    // The camera could not run, or stopped by itself.
    private func cameraFailed(_ why: IntercomCamera.Failure) {
        log("intercom camera failed: \(why)")
        cameraNote = IntercomOverlay.note(for: why)
        guard session.cameraOn else { renderToMatchState(); return }
        session.setCamera(false)
        endAnnouncement()
        commit()
    }

    // The parent heard `video(true)` for this camera: tell them it is off.
    private func endAnnouncement() {
        if cameraAnnounced, session.state == .live { onSignalOut?(.video(false)) }
        cameraAnnounced = false
    }

    // A picture from the camera, on the main thread. The first one announces
    // `video(true)`: the parent hears "on" only when a picture really is coming.
    private func cameraFrame(_ jpg: String, ticket: Int) {
        // Last fence before the network: the session must still say the camera
        // is open, for the very start that made this picture.
        guard session.cameraIsOpen, camera.isOpen(ticket) else { return }
        if !cameraAnnounced {
            cameraAnnounced = true
            onSignalOut?(.video(true))
            previewView?.mirror()
        }
        onSignalOut?(.frame(jpg: jpg))
    }

    private static func note(for failure: IntercomCamera.Failure) -> String {
        switch failure {
        case .denied:   return "Немає доступу до камери. Дозвіл дають у налаштуваннях Mac."
        case .noCamera: return "Камеру не знайдено."
        case .failed:   return "Камера не вмикається."
        }
    }

    // MARK: the parent's camera (display only)

    private func showParentVideo(_ on: Bool) {
        switch session.state {
        case .ringing(from: .parent):
            incomingVideo = on
        case .live:
            parentVideo = on
            if !on { remoteView?.clear() }
        default:
            return   // no call to show it in
        }
        renderToMatchState()
    }

    // A picture from the parent. Shown only in a live call; anything that is
    // not a plausible JPEG is dropped before the image decoder sees it.
    private func showParentFrame(_ jpg: String) {
        guard session.state == .live, panelMode == .live,
              let bytes = VideoFrame.jpeg(fromBase64: jpg), let picture = NSImage(data: bytes) else { return }
        if !parentVideo {   // a picture before the "video" message still has its place
            parentVideo = true
            renderToMatchState()
        }
        remoteView?.show(picture)
    }

    // Drive our own session with the child's action, tell the relay, redraw.
    private func emit(_ signal: IntercomSignal) {
        guard session.apply(signal) else { return }
        onSignalOut?(signal)
        commit()
    }

    // After every change to the session. The order is the consent boundary:
    // the banner goes up before the mic opens, and the mic closes before the
    // banner goes down, so the banner always covers the capture. The camera
    // follows the same order: its label and picture are up before it starts,
    // and it has stopped before they go.
    private func commit() {
        let live = session.state == .live
        if !live { setLiveHook(false) }          // call over: stop playback first
        if !session.micIsOpen { setMicHook(false) }
        if !session.cameraIsOpen { setCameraHook(false) }
        renderToMatchState()
        if session.micIsOpen { setMicHook(true) }
        if session.cameraIsOpen { setCameraHook(true) }
        if live { setLiveHook(true) }
        updateCallTimeout()
    }

    // A call the child started rings for `callTimeout` and is then hung up, so
    // nobody is left waiting on a phone that is not answering. Any other state
    // cancels the timer.
    private func updateCallTimeout() {
        guard session.state == .ringing(from: .child) else {
            callTimer?.invalidate()
            callTimer = nil
            return
        }
        guard callTimer == nil else { return }
        let timer = Timer(timeInterval: IntercomOverlay.callTimeout, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.callTimer = nil
            if self.session.state == .ringing(from: .child) {
                log("intercom: no answer, hanging up")
                self.emit(.hangUp)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        callTimer = timer
    }

    // The hooks fire exactly on a transition, both directions, so the audio
    // transport can never be left capturing after a call ends.
    private func setMicHook(_ open: Bool) {
        guard open != micHookOpen else { return }
        micHookOpen = open
        if open { micDidOpen?() } else { micDidClose?() }
    }

    private func setLiveHook(_ live: Bool) {
        guard live != liveHook else { return }
        liveHook = live
        liveDidChange?(live)
    }

    // The camera, like the mic: exactly one close for every open, whichever way
    // the camera ended (camera off, hang up, decline, remote hang up, vanished
    // parent, lost link). Opening is reached only with `session.cameraIsOpen`.
    private func setCameraHook(_ open: Bool) {
        guard open != cameraHookOpen else { return }
        cameraHookOpen = open
        if open {
            log("intercom camera open")
            if let capture = camera.start() {
                previewView?.show(capture)
            } else {
                // Refused (no permission, or the session no longer agrees): the child
                // is not left looking at a label for a camera that is not running.
                cameraHookOpen = false
                DispatchQueue.main.async { [weak self] in self?.cameraFailed(.denied) }
            }
        } else {
            camera.stop()
            previewView?.clear()
            log("intercom camera closed")
        }
    }

    // MARK: rendering

    // Idempotent: the panel is rebuilt only when its mode changes. Rebuilding on
    // every signal would destroy the hold-to-talk button under the child's
    // finger the moment their press was applied.
    private func renderToMatchState() {
        switch session.state {
        case .idle, .ended:
            tearDown()
            if case .ended = session.state { session.reset() }
        case .ringing(let from):
            // The parent calling in gets accept/decline; the child calling out
            // gets a panel with only "cancel" - they cannot accept their own call.
            let wanted: PanelMode = from == .child ? .calling : .ringing
            if panelMode != wanted { showPanel(mode: wanted) }
        case .live:
            if panelMode != .live {
                parentVideo = incomingVideo   // a video call shows the parent's picture from the start
                showPanel(mode: .live)
            }
        }
        if session.state != .live {
            parentTalking = false
            parentVideo = false
            cameraAsk = 0
            cameraNote = nil
            cameraAnnounced = false
        }
        if session.state != .ringing(from: .parent), session.state != .live { incomingVideo = false }
        banner?.isHidden = !session.micIsOpen
        parentLabel?.isHidden = !parentTalking
        layoutPanel()
    }

    // MARK: layout

    private static let panelWidth: CGFloat = 460

    /// The video area is up while either side's camera is on.
    private var videoShown: Bool { parentVideo || session.cameraIsOpen }

    private func panelHeight(for mode: PanelMode) -> CGFloat {
        switch mode {
        case .calling: return 300
        case .ringing: return incomingVideo ? 340 : 300
        case .live:    return videoShown ? 640 : 362
        }
    }

    // Places what depends on the panel's height or on who has a camera on.
    // Idempotent: it runs after every change, and it never rebuilds a view, so
    // the hold-to-talk button under the child's finger is only ever moved by
    // the panel growing upward from the buttons' own edge (never under it).
    private func layoutPanel() {
        guard let win = panel, let card = win.contentView, let mode = panelMode else { return }
        let w = IntercomOverlay.panelWidth
        let h = panelHeight(for: mode)
        resize(win, toHeight: h)
        card.frame = NSRect(x: 0, y: 0, width: w, height: h)
        titleField?.frame = NSRect(x: 0, y: h - 86, width: w, height: 40)
        banner?.frame = NSRect(x: 20, y: h - 150, width: w - 40, height: 48)
        switch mode {
        case .ringing:
            hintLabel?.frame = NSRect(x: 0, y: h - 130, width: w, height: 26)
            hintLabel?.isHidden = !incomingVideo
            acceptCameraButton?.frame = NSRect(x: 40, y: 124, width: w - 80, height: 56)
            acceptCameraButton?.isHidden = !incomingVideo
        case .calling:
            break
        case .live:
            let cameraOpen = session.cameraIsOpen
            parentLabel?.frame = NSRect(x: 0, y: 176, width: w, height: 28)
            remoteView?.frame = NSRect(x: 50, y: 212, width: 360, height: 270)
            remoteView?.isHidden = !videoShown
            previewView?.frame = NSRect(x: 50 + 360 - 8 - 96, y: 212 + 8, width: 96, height: 72)
            previewView?.isHidden = !cameraOpen
            cameraButton?.title = session.cameraOn ? "Вимкнути камеру" : "Камера"
            cameraButton?.frame = NSRect(x: 40, y: 124, width: session.cameraOn ? 200 : 150, height: 44)
            cameraBadge?.frame.origin = NSPoint(x: 252, y: 132)
            cameraBadge?.isHidden = !cameraOpen
            cameraNoteLabel?.frame = NSRect(x: 202, y: 124, width: w - 202 - 20, height: 44)
            cameraNoteLabel?.stringValue = cameraNote ?? ""
            cameraNoteLabel?.isHidden = cameraNote == nil || session.cameraOn
        }
    }

    // The bottom edge stays where it is, so the push-to-talk button never moves
    // under the child's finger; the top grows. Kept on screen, title first.
    private func resize(_ win: NSWindow, toHeight height: CGFloat) {
        guard abs(win.frame.height - height) > 0.5 else { return }
        var frame = win.frame
        frame.size.height = height
        if let area = (win.screen ?? NSScreen.main)?.visibleFrame, frame.maxY > area.maxY {
            frame.origin.y = max(area.minY, area.maxY - height)
        }
        win.setFrame(frame, display: true)
    }

    private func showPanel(mode: PanelMode) {
        tearDown()
        guard let screen = NSScreen.main else { return }
        let size = NSSize(width: IntercomOverlay.panelWidth, height: panelHeight(for: mode))
        let frame = NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.midY - size.height / 2,
            width: size.width, height: size.height
        )
        let win = NSWindow(contentRect: frame, styleMask: .borderless,
                           backing: .buffered, defer: false, screen: screen)
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = .clear
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        let card = NSView(frame: NSRect(origin: .zero, size: size))
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.97).cgColor
        card.layer?.cornerRadius = 22

        let headline: String
        switch mode {
        case .ringing: headline = "Опікун 1 дзвонить"
        case .calling: headline = "Дзвоню опікуну 1"
        case .live:    headline = "На зв'язку з опікуном 1"
        }
        let title = label(headline, size: 30, color: .white)
        title.frame = NSRect(x: 0, y: size.height - 86, width: size.width, height: 40)
        title.alignment = .center
        card.addSubview(title)
        titleField = title

        // The always-visible "mic live" banner. Created now, shown only while
        // session.micIsOpen is true. This is the disclosure the boundary needs.
        let b = NSView(frame: NSRect(x: 20, y: size.height - 150, width: size.width - 40, height: 48))
        b.wantsLayer = true
        b.layer?.backgroundColor = NSColor(calibratedRed: 0.86, green: 0.16, blue: 0.16, alpha: 1).cgColor
        b.layer?.cornerRadius = 12
        let bl = label("🔴 Мікрофон увімкнено · без запису", size: 18, color: .white)
        bl.frame = b.bounds
        bl.alignment = .center
        b.addSubview(bl)
        b.isHidden = true
        card.addSubview(b)
        banner = b

        switch mode {
        case .ringing:
            let accept = bigButton(PanelButton(frame: .zero), title: "Прийняти",
                                   color: NSColor(calibratedRed: 0.17, green: 0.7, blue: 0.4, alpha: 1))
            accept.target = self
            accept.action = #selector(onAccept)
            accept.frame = NSRect(x: 40, y: 36, width: 180, height: 76)
            card.addSubview(accept)
            let decline = bigButton(PanelButton(frame: .zero), title: "Відхилити",
                                    color: NSColor(calibratedRed: 0.8, green: 0.3, blue: 0.2, alpha: 1))
            decline.target = self
            decline.action = #selector(onDecline)
            decline.frame = NSRect(x: size.width - 220, y: 36, width: 180, height: 76)
            card.addSubview(decline)

            // A video call (the parent's `video(true)` came with the ring): the same
            // "Прийняти" stays as it is and keeps the camera off. "Прийняти з камерою"
            // is the child's separate, deliberate choice. Both are hidden until the
            // parent marks the call (layoutPanel).
            let hint = label("Опікун 1 хоче відеодзвінок", size: 18, color: NSColor(calibratedWhite: 1, alpha: 0.6))
            hint.alignment = .center
            hint.isHidden = true
            card.addSubview(hint)
            hintLabel = hint
            let withCamera = FlatButton(title: "Прийняти з камерою", kind: .primary,
                                        size: NSSize(width: size.width - 80, height: 56),
                                        fontSize: 20, weight: .semibold, cornerRadius: 14)
            withCamera.onTap = { [weak self] in self?.acceptWithCameraTapped() }
            withCamera.isHidden = true
            card.addSubview(withCamera)
            acceptCameraButton = withCamera
        case .calling:
            // The child is calling the parent. There is no accept here: the call
            // goes live only when the parent's accept arrives over the relay.
            let wait = label("Чекаю на відповідь опікуна 1", size: 18, color: NSColor(calibratedWhite: 1, alpha: 0.6))
            wait.frame = NSRect(x: 0, y: size.height - 130, width: size.width, height: 26)
            wait.alignment = .center
            card.addSubview(wait)
            let cancel = bigButton(PanelButton(frame: .zero), title: "Скасувати",
                                   color: NSColor(calibratedRed: 0.5, green: 0.5, blue: 0.55, alpha: 1))
            cancel.target = self
            cancel.action = #selector(onHangUp)
            cancel.frame = NSRect(x: (size.width - 200) / 2, y: 36, width: 200, height: 76)
            card.addSubview(cancel)
        case .live:
            // "Опікун 1 говорить": shown while the parent holds their push-to-talk.
            let pl = label("Опікун 1 говорить", size: 20, color: NSColor(calibratedRed: 0.4, green: 0.85, blue: 0.55, alpha: 1))
            pl.frame = NSRect(x: 0, y: 176, width: size.width, height: 28)
            pl.alignment = .center
            pl.isHidden = true
            card.addSubview(pl)
            parentLabel = pl

            // The video area. Hidden until a camera is on (layoutPanel): the
            // parent's picture (or a waiting line), and the child's own small
            // picture over its corner while the child's camera is on.
            let remote = RemoteVideoView(frame: NSRect(x: 50, y: 212, width: 360, height: 270),
                                         waiting: "Камера опікуна 1 ще вимкнена")
            remote.isHidden = true
            card.addSubview(remote)
            remoteView = remote
            let preview = CameraPreviewView(frame: NSRect(x: 306, y: 220, width: 96, height: 72))
            preview.isHidden = true
            card.addSubview(preview)
            previewView = preview

            // "Камера": the child's own switch. Off it reads "Камера"; on it reads
            // "Вимкнути камеру" (layoutPanel), beside the red "Камера увімкнена".
            let cameraSwitch = FlatButton(title: "Камера", kind: .primary, size: NSSize(width: 150, height: 44),
                                          fontSize: 17, weight: .semibold, cornerRadius: 14)
            cameraSwitch.onTap = { [weak self] in self?.cameraTapped() }
            card.addSubview(cameraSwitch)
            cameraButton = cameraSwitch
            let badge = CameraBadge()
            badge.isHidden = true
            card.addSubview(badge)
            cameraBadge = badge
            let note = NSTextField(wrappingLabelWithString: "")
            note.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
            note.textColor = NSColor(calibratedWhite: 1, alpha: 0.6)
            note.isHidden = true
            card.addSubview(note)
            cameraNoteLabel = note

            // Hold-to-talk: mouse-down opens the mic, mouse-up closes it.
            let talk = bigButton(HoldToTalkButton(frame: .zero), title: "Тримай - говори",
                                 color: NSColor(calibratedRed: 0.2, green: 0.5, blue: 0.9, alpha: 1))
            talk.frame = NSRect(x: 40, y: 36, width: 250, height: 76)
            talk.onPress = { [weak self] in self?.talkDown() }
            talk.onRelease = { [weak self] in self?.talkUp() }
            card.addSubview(talk)
            talkButton = talk

            let hang = bigButton(PanelButton(frame: .zero), title: "Відбій",
                                 color: NSColor(calibratedRed: 0.5, green: 0.5, blue: 0.55, alpha: 1))
            hang.target = self
            hang.action = #selector(onHangUp)
            hang.frame = NSRect(x: size.width - 160, y: 36, width: 120, height: 76)
            card.addSubview(hang)
        }

        win.contentView = card
        win.makeKeyAndOrderFront(nil)
        win.orderFrontRegardless()
        panel = win
        panelMode = mode
        layoutPanel()
    }

    private func tearDown() {
        setCameraHook(false)   // the camera never outlives its panel
        panel?.orderOut(nil)
        panel = nil
        panelMode = nil
        banner = nil
        parentLabel = nil
        talkButton = nil
        titleField = nil
        hintLabel = nil
        acceptCameraButton = nil
        cameraButton = nil
        cameraBadge = nil
        cameraNoteLabel = nil
        remoteView = nil
        previewView = nil
    }

    // MARK: AppKit glue

    @objc private func onAccept() { acceptTapped() }
    @objc private func onDecline() { declineTapped() }
    @objc private func onHangUp() { hangUpTapped() }

    private func label(_ text: String, size: CGFloat, color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = NSFont.systemFont(ofSize: size, weight: .semibold)
        l.textColor = color
        l.drawsBackground = false
        l.isBezeled = false
        return l
    }

    private func bigButton<B: PanelButton>(_ btn: B, title: String, color: NSColor) -> B {
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 14
        btn.fill = color
        btn.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        btn.attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: NSColor.white,
            .font: NSFont.systemFont(ofSize: 20, weight: .semibold),
        ])
        return btn
    }
}

/// A flat panel button. It takes the very first click even when the app is
/// not active, which a screen-saver-level panel of an accessory app never is.
private class PanelButton: NSButton {
    var fill: NSColor = .gray { didSet { paint() } }
    var looksPressed = false { didSet { paint() } }

    private func paint() {
        let color = looksPressed ? (fill.blended(withFraction: 0.35, of: .black) ?? fill) : fill
        layer?.backgroundColor = color.cgColor
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Push-to-talk. `onPress` fires on mouse-down and `onRelease` on mouse-up.
/// There is no tracking loop: the window delivers the mouse-up to the view that
/// took the mouse-down wherever the pointer ends up. As a safety net a timer
/// also releases the button when the mouse button is physically up, so a lost
/// mouse-up can never leave the mic open.
private final class HoldToTalkButton: PanelButton {
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    private(set) var isHeld = false
    private var heldSince = Date.distantPast
    private var watchdog: Timer?

    override func mouseDown(with event: NSEvent) {
        guard !isHeld else { return }
        isHeld = true
        heldSince = Date()
        looksPressed = true
        armWatchdog()
        onPress?()
    }

    override func mouseUp(with event: NSEvent) {
        endHold()
    }

    private func endHold() {
        guard isHeld else { return }
        isHeld = false
        watchdog?.invalidate()
        watchdog = nil
        looksPressed = false
        onRelease?()
    }

    // Every 0.15 s: if the left mouse button is up although we think it is
    // held, release. The first 0.4 s is exempt so the press itself is seen.
    private func armWatchdog() {
        watchdog?.invalidate()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self = self, self.isHeld else { return }
            if Date().timeIntervalSince(self.heldSince) > 0.4, NSEvent.pressedMouseButtons & 1 == 0 {
                self.endHold()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    deinit { watchdog?.invalidate() }
}
#endif
