#if canImport(AppKit)
import AppKit

/// The countdown pill: a small rounded card in the top-right corner while the
/// parent's timer runs. It shows the time left (mm:ss) and a "Ще 15 хв?" button
/// that asks the parent for more time. It floats above normal windows, never
/// takes focus, and can be dragged out of the way.
final class CountdownPill {
    /// The child tapped "Ще 15 хв?".
    var onAsk: (() -> Void)?

    static let size = NSSize(width: 244, height: 44)
    static let askLabel = "Ще 15 хв?"
    static let waitingLabel = "Чекаю опікуна 1"

    private let panel = FloatingPanel(size: CountdownPill.size)
    private let clock = Look.label("00:00", size: 20, weight: .semibold)
    private let button = FlatButton(title: CountdownPill.askLabel, kind: .primary, size: NSSize(width: 128, height: 32),
                                    fontSize: 14, weight: .semibold, cornerRadius: 16)
    private var timerEnd: Double?
    private var askPending = false
    private var askingUntil = Date.distantPast
    private var overlayShowing = false
    private var ticker: Timer?
    private var screenObserver: NSObjectProtocol?

    init() {
        let root = NSView(frame: NSRect(origin: .zero, size: CountdownPill.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = Look.page.withAlphaComponent(0.97).cgColor
        root.layer?.cornerRadius = CountdownPill.size.height / 2
        root.layer?.borderWidth = 1
        root.layer?.borderColor = Look.hairline.cgColor
        clock.font = NSFont.monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
        clock.frame = NSRect(x: 18, y: (CountdownPill.size.height - 26) / 2, width: 84, height: 26)
        button.frame = NSRect(x: CountdownPill.size.width - 128 - 8, y: 6, width: 128, height: 32)
        button.onTap = { [weak self] in self?.askTapped() }
        root.addSubview(clock)
        root.addSubview(button)
        panel.contentView = root
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            if self?.panel.isVisible == true { self?.place() }
        }
    }

    deinit {
        ticker?.invalidate()
        if let o = screenObserver { NotificationCenter.default.removeObserver(o) }
    }

    /// Called from every poll with what the daemon says. `overlayShowing` is true
    /// while a lock or message covers the screen: the pill stays out of the way.
    func update(timerEnd: Double?, askPending: Bool, overlayShowing: Bool) {
        self.timerEnd = timerEnd
        self.askPending = askPending
        self.overlayShowing = overlayShowing
        refresh()
    }

    /// The ask could not reach the daemon: let the child try again.
    func askFailed() {
        askingUntil = .distantPast
        refresh()
    }

    // MARK: pure helpers

    /// "05:07". Minutes may pass 59 ("90:00"): the pill counts the whole timer.
    static func format(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// Whole seconds left, rounded up so "00:00" shows only at the end.
    static func remaining(until end: Double, now: Double) -> Int {
        Int((end - now).rounded(.up))
    }

    /// A timer that ended more than this long ago is stale: the daemon has
    /// locked (or forgot to clear it) and the pill must not linger.
    static let staleAfter: Double = 5

    // MARK: drawing

    private func askTapped() {
        guard !isAskPending else { return }
        askingUntil = Date().addingTimeInterval(3)   // covers the gap until the daemon's state shows the ask
        refresh()
        onAsk?()
    }

    private var isAskPending: Bool { askPending || Date() < askingUntil }

    private func refresh() {
        let now = Date().timeIntervalSince1970
        let live: Bool
        if let end = timerEnd, !overlayShowing, end - now > -CountdownPill.staleAfter { live = true } else { live = false }
        if live {
            if !panel.isVisible {
                place()
                panel.orderFrontRegardless()
            }
            tick()
            button.title = isAskPending ? CountdownPill.waitingLabel : CountdownPill.askLabel
            button.isEnabled = !isAskPending
            startTicker()
        } else {
            panel.orderOut(nil)
            stopTicker()
        }
    }

    private func tick() {
        guard let end = timerEnd else { return }
        let left = CountdownPill.remaining(until: end, now: Date().timeIntervalSince1970)
        clock.stringValue = CountdownPill.format(left)
        clock.textColor = left <= 60 ? NSColor(srgbRed: 1, green: 0.42, blue: 0.42, alpha: 1) : Look.text
        // The pending state can expire between two polls.
        let waiting = isAskPending
        if button.isEnabled == waiting {
            button.title = waiting ? CountdownPill.waitingLabel : CountdownPill.askLabel
            button.isEnabled = !waiting
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    /// Top-right corner of the main screen, under the menu bar.
    private func place() {
        guard let screen = NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: area.maxX - CountdownPill.size.width - 14,
                                     y: area.maxY - CountdownPill.size.height - 10))
    }
}
#endif
