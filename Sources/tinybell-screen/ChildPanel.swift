#if canImport(AppKit)
import AppKit
import TinyBellCore

/// The child's card: a small floating card in the bottom-right corner with the
/// "Подзвонити опікуну" button and the task list. It never blocks work: it does not
/// take focus, can be dragged away, and folds down to a small chip.
///
/// The call button only asks the intercom to ring the parent (see
/// `IntercomOverlay.requestCall`). The card never touches audio: the mic still
/// opens only in the live call panel, on the child's own push-to-talk.
final class ChildPanel: NSObject, NSWindowDelegate {
    /// What the call button can do right now.
    enum Call: Equatable {
        case ready
        case busy                  // a call is going on
        case unavailable(String)   // the reason, shown on the button
    }

    /// An undone task. `index` is the place in the daemon's full list.
    struct Item: Hashable {
        let index: Int
        let text: String
    }

    var onCall: (() -> Void)?
    var onRoutine: (() -> Void)?
    var onStudy: (() -> Void)?
    var onOpenMediaApp: (() -> Void)?
    var onTaskDone: ((Int) -> Void)?

    static let width: CGFloat = 288
    static let chipWidth: CGFloat = 40
    static let maxRows = 6
    static let pad: CGFloat = 14

    private let panel = FloatingPanel(size: NSSize(width: ChildPanel.width, height: 100))
    private var collapsed = true
    private var routine: RoutineSnapshot?
    private var study: StudyChildView?
    private var lastInside = Date()
    private var revealUntil = Date().addingTimeInterval(3)
    private var browserReminder = false
    private var dockSide: DockSide = .right
    private var snapping = false
    private var snapJob: DispatchWorkItem?
    private var edgeTimer: Timer?
    private var items: [Item] = []
    private var call: Call = .ready
    private var hidden = false
    private var placed = false
    private var built = false
    // Ticked on this screen but not yet confirmed by the daemon. The row stays
    // hidden meanwhile; if the daemon still lists it after 5 s, the send failed
    // and the row comes back.
    private var confirming: [Item: Date] = [:]
    private var screenObserver: NSObjectProtocol?

    override init() {
        super.init()
        panel.delegate = self
        let visibilityTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.edgeTick() }
        RunLoop.main.add(visibilityTimer, forMode: .common)
        edgeTimer = visibilityTimer
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            if self?.built == true { self?.rebuild() }
        }
    }

    deinit {
        edgeTimer?.invalidate(); snapJob?.cancel()
        if let o = screenObserver { NotificationCenter.default.removeObserver(o) }
    }

    /// Called from every poll. `hidden` is true while a lock or message covers
    /// the screen.
    func update(tasks: [TaskItem]?, call: Call, hidden: Bool, routine nextRoutine: RoutineSnapshot? = nil,
                study nextStudy: StudyChildView? = nil) {
        let now = Date()
        var undone: [Item] = []
        for (index, task) in (tasks ?? []).enumerated() where !task.done {
            undone.append(Item(index: index, text: task.text))
        }
        confirming = confirming.filter { undone.contains($0.key) && now.timeIntervalSince($0.value) < 5 }
        let shown = undone.filter { confirming[$0] == nil }
        var changed = !built || shown != items || call != self.call || routine?.requiredPending != nextRoutine?.requiredPending || (routine != nil) != (nextRoutine != nil) || study?.id != nextStudy?.id || study?.phase != nextStudy?.phase
        if hidden && !collapsed { collapsed = true; browserReminder = false; changed = true }
        routine = nextRoutine
        study = nextStudy
        items = shown
        self.call = call
        self.hidden = hidden
        if changed { rebuild() }
        applyVisibility()
    }

    // MARK: actions

    private func taskTapped(_ item: Item) {
        confirming[item] = Date()
        items.removeAll { $0 == item }
        onTaskDone?(item.index)
        // The row is in the middle of its own mouse-up: rebuild after it returns.
        DispatchQueue.main.async { [weak self] in self?.rebuild() }
    }

    private func foldTapped() {
        collapsed.toggle()
        lastInside = Date(); revealUntil = Date().addingTimeInterval(3)
        DispatchQueue.main.async { [weak self] in self?.rebuild() }
    }

    // MARK: drawing

    /// At rest only the edge handle is revealed near the screen edge. The
    /// expanded card folds after the pointer leaves; nothing covers the film.
    private func applyVisibility() {
        let shouldShow = EdgeDock.visible(collapsed: collapsed, covered: hidden, pointerNear: nearEdge(), briefHint: Date() < revealUntil)
        if shouldShow && !panel.isVisible { panel.orderFrontRegardless() }
        else if !shouldShow && panel.isVisible { panel.orderOut(nil) }
    }

    private func nearEdge() -> Bool {
        guard let area = (panel.screen ?? NSScreen.main)?.visibleFrame else { return false }
        let point = NSEvent.mouseLocation
        guard point.y >= area.minY && point.y <= area.maxY else { return false }
        let edge = dockSide == .right ? area.maxX : area.minX
        return abs(point.x - edge) <= 26 || panel.frame.contains(point)
    }

    private func edgeTick() {
        if !collapsed {
            if panel.frame.contains(NSEvent.mouseLocation) { lastInside = Date() }
            else if EdgeDock.shouldFold(collapsed: collapsed, pointerInside: false, idleSeconds: Date().timeIntervalSince(lastInside)) { collapsed = true; browserReminder = false; rebuild() }
        }
        applyVisibility()
    }

    func showBrowserReminder() {
        guard !hidden else { return }
        browserReminder = true; collapsed = false; lastInside = Date()
        rebuild(); applyVisibility()
    }

    func windowDidMove(_ notification: Notification) {
        if snapping || hidden { return }
        snapJob?.cancel()
        let job = DispatchWorkItem { [weak self] in
            guard let self = self, let area = (self.panel.screen ?? NSScreen.main)?.visibleFrame else { return }
            self.dockSide = EdgeDock.nearest(to: self.panel.frame, in: area)
            self.applyFrame(width: self.panel.frame.width, height: self.panel.frame.height)
        }
        snapJob = job; DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: job)
    }

    private func rebuild() {
        built = true
        let width = collapsed ? ChildPanel.chipWidth : ChildPanel.width
        let pad = ChildPanel.pad
        let root = FlippedView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        root.wantsLayer = true
        root.layer?.backgroundColor = Look.page.withAlphaComponent(0.97).cgColor
        root.layer?.cornerRadius = Look.radius
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1
        root.layer?.borderColor = Look.hairline.cgColor

        if collapsed {
            let height: CGFloat = 66
            let bell = FlatButton(title: "🔔", kind: .card, size: NSSize(width: width - 4, height: 36), fontSize: 17, cornerRadius: 11)
            bell.spokenLabel = "Розгорнути tinyBell"
            bell.frame = NSRect(x: 2, y: 2, width: width - 4, height: 36)
            bell.onTap = { [weak self] in self?.foldTapped() }
            root.addSubview(bell)
            let count = routine?.requiredPending ?? items.count
            let badge = Look.label(count > 0 ? "\(count)" : "·", size: 12, weight: .semibold, color: count > 0 ? Look.amber : Look.muted)
            badge.alignment = .center; badge.frame = NSRect(x: 2, y: 42, width: width - 4, height: 18); root.addSubview(badge)
            root.frame = NSRect(x: 0, y: 0, width: width, height: height)
            panel.contentView = root; applyFrame(width: width, height: height); applyVisibility(); return
        }

        // Header: name, a count when folded, the fold button.
        var y: CGFloat = 8
        let title = Look.label("tinyBell", size: 13, weight: .semibold, color: Look.muted)
        title.frame = NSRect(x: pad, y: y + 9, width: 62, height: 18)
        root.addSubview(title)
        let fold = FlatButton(title: "", kind: .quiet, size: NSSize(width: 34, height: 28),
                              fontSize: 15, weight: .regular, cornerRadius: 14)
        fold.chevron = .down
        fold.spokenLabel = "Згорнути"
        fold.frame = NSRect(x: width - pad - 34 + 8, y: y + 4, width: 34, height: 28)
        fold.onTap = { [weak self] in self?.foldTapped() }
        root.addSubview(fold)
        y += 36

        do {
            y += 2
            let label: String
            let enabled: Bool
            switch call {
            case .ready:
                label = "Подзвонити опікуну"
                enabled = true
            case .busy:
                label = "Розмова триває"
                enabled = false
            case .unavailable(let why):
                label = why
                enabled = false
            }
            let callButton = FlatButton(title: label, kind: .primary, size: NSSize(width: width - 2 * pad, height: 44),
                                        fontSize: 15, weight: .semibold, cornerRadius: 14)
            callButton.isEnabled = enabled
            callButton.frame = NSRect(x: pad, y: y, width: width - 2 * pad, height: 44)
            callButton.onTap = { [weak self] in self?.onCall?() }
            root.addSubview(callButton)
            y += 44

            if routine != nil {
                y += 10
                let remaining = routine?.requiredPending ?? 0
                let quest = FlatButton(title: remaining > 0 ? "Мій день · \(remaining) справ" : "Мій день", kind: .card,
                                       size: NSSize(width: width - 2 * pad, height: 42), fontSize: 14, cornerRadius: 12)
                quest.frame = NSRect(x: pad, y: y, width: width - 2 * pad, height: 42)
                quest.onTap = { [weak self] in self?.onRoutine?() }; root.addSubview(quest); y += 42
            }
            if let study = study {
                y += 10
                let title: String
                switch study.phase {
                case .reading, .retry: title = "Завдання · відкрити"
                case .awaitingReview: title = "Завдання · перевірка"
                case .complete: title = "Завдання · готово"
                }
                let button = FlatButton(title: title, kind: .card, size: NSSize(width: width - 2 * pad, height: 42), fontSize: 14, cornerRadius: 12)
                button.frame = NSRect(x: pad, y: y, width: width - 2 * pad, height: 42)
                button.onTap = { [weak self] in self?.onStudy?() }; root.addSubview(button); y += 42
            }
            if browserReminder {
                y += 10
                let reminder = NSTextField(wrappingLabelWithString: "Відео дивись у медіазастосунку, погодженому з дорослими. Браузер для навчання використовуй за домовленістю з ними.")
                reminder.textColor = Look.muted; reminder.font = Look.font(12, .medium)
                reminder.frame = NSRect(x: pad, y: y, width: width - 2 * pad, height: 56); root.addSubview(reminder); y += 60
                if onOpenMediaApp != nil {
                    let mediaApp = FlatButton(title: "Відкрити медіазастосунок", kind: .card,
                                              size: NSSize(width: width - 2 * pad, height: 38), fontSize: 13)
                    mediaApp.frame = NSRect(x: pad, y: y, width: width - 2 * pad, height: 38)
                    mediaApp.onTap = { [weak self] in self?.onOpenMediaApp?() }
                    root.addSubview(mediaApp); y += 38
                }
            }

            if !items.isEmpty {
                y += 14
                let heading = Look.label("Завдання", size: 12, weight: .semibold, color: Look.muted)
                heading.frame = NSRect(x: pad + 2, y: y, width: width - 2 * pad, height: 16)
                root.addSubview(heading)
                y += 22
                for item in items.prefix(ChildPanel.maxRows) {
                    let row = TaskRow(text: item.text, width: width - 2 * pad)
                    row.frame.origin = NSPoint(x: pad, y: y)
                    row.onTap = { [weak self] in self?.taskTapped(item) }
                    root.addSubview(row)
                    y += row.frame.height + 6
                }
                if items.count > ChildPanel.maxRows {
                    let more = Look.label("і ще \(items.count - ChildPanel.maxRows)", size: 12, color: Look.muted)
                    more.frame = NSRect(x: pad + 2, y: y, width: width - 2 * pad, height: 16)
                    root.addSubview(more)
                    y += 22
                }
                y -= 6
            }
            y += pad
        }

        root.frame = NSRect(x: 0, y: 0, width: width, height: y)
        panel.contentView = root
        applyFrame(width: width, height: y)
    }

    /// Resize toward the top-left, so the card keeps its bottom-right corner
    /// (and keeps the place the child dragged it to).
    private func applyFrame(width: CGFloat, height: CGFloat) {
        guard let screen = panel.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let area = screen.visibleFrame
        let center = placed ? panel.frame.midY : area.minY + area.height * 0.45
        placed = true
        let frame = EdgeDock.frame(size: NSSize(width: width, height: height), in: area, side: dockSide, centerY: center)
        if panel.frame != frame { snapping = true; panel.setFrame(frame, display: true); snapping = false }
        panel.invalidateShadow()
    }
}

/// One undone task: a ring and the task text on a card. The whole row is the
/// tap target.
private final class TaskRow: NSView {
    var onTap: (() -> Void)?
    private var pressed = false {
        didSet { layer?.backgroundColor = (pressed ? NSColor(white: 0.26, alpha: 1) : Look.card).cgColor }
    }

    init(text: String, width: CGFloat) {
        let font = Look.font(14, .medium)
        let textX: CGFloat = 44
        let textWidth = width - textX - 12
        let measured = NSAttributedString(string: text, attributes: [.font: font])
            .boundingRect(with: NSSize(width: textWidth, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let textHeight = min(ceil(measured), lineHeight * 2)   // at most two lines
        let height = max(40, textHeight + 20)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        wantsLayer = true
        layer?.backgroundColor = Look.card.cgColor
        layer?.cornerRadius = 12

        let ring = CALayer()
        ring.frame = CGRect(x: 14, y: (height - 20) / 2, width: 20, height: 20)
        ring.cornerRadius = 10
        ring.borderWidth = 2
        ring.borderColor = Look.amber.cgColor
        layer?.addSublayer(ring)

        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.textColor = Look.text
        label.drawsBackground = false
        label.isBezeled = false
        label.isSelectable = false
        // Two lines, then "...": wrapping stays on, and the last line truncates.
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        label.cell?.truncatesLastVisibleLine = true
        label.frame = NSRect(x: textX, y: ((height - textHeight) / 2).rounded(), width: textWidth, height: textHeight)
        addSubview(label)
    }

    required init?(coder: NSCoder) { fatalError("TaskRow is built in code") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden ? nil : (frame.contains(point) ? self : nil)
    }

    override func mouseDown(with event: NSEvent) { pressed = true }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap?() }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
}
#endif
