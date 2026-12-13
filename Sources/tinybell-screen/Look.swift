#if canImport(AppKit)
import AppKit

/// The look of everything the screen agent draws, in one place: near-black
/// page, #1c1c1f cards with radius 20, amber accent, system font. It is the
/// same palette as the phone page, so both ends feel like one app.
enum Look {
    static let page = NSColor(srgbRed: 17.0 / 255, green: 17.0 / 255, blue: 19.0 / 255, alpha: 1)   // #111113
    static let card = NSColor(srgbRed: 28.0 / 255, green: 28.0 / 255, blue: 31.0 / 255, alpha: 1)   // #1c1c1f
    static let amber = NSColor(srgbRed: 1.0, green: 159.0 / 255, blue: 67.0 / 255, alpha: 1)        // #ff9f43
    static let text = NSColor.white
    static let muted = NSColor(white: 1, alpha: 0.55)
    static let hairline = NSColor(white: 1, alpha: 0.10)
    /// The red of every "this is live" banner on the child's screen.
    static let alert = NSColor(srgbRed: 0.86, green: 0.16, blue: 0.16, alpha: 1)
    static let radius: CGFloat = 20

    static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: weight)
    }

    /// One-line text that takes no clicks.
    static func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                      color: NSColor = Look.text) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = font(size, weight)
        l.textColor = color
        l.drawsBackground = false
        l.isBezeled = false
        l.isEditable = false
        l.isSelectable = false
        l.lineBreakMode = .byTruncatingTail
        return l
    }
}

/// A view whose origin is the top left, so cards can be laid out top-down.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// A flat, layer-drawn button. It takes the very first click even when the app
/// is not active: the agent is an accessory app and its windows never become
/// key, so a stock NSButton would swallow the first click.
final class FlatButton: NSView {
    enum Kind { case primary, card, quiet }
    /// A fold arrow drawn instead of text.
    enum Chevron { case up, down }

    var onTap: (() -> Void)?
    var title: String { didSet { refresh() } }
    var isEnabled = true { didSet { refresh() } }
    /// What a screen reader says when the button has no text.
    var spokenLabel: String?
    var chevron: Chevron? { didSet { rebuildArrow() } }

    private let kind: Kind
    private let field: NSTextField
    private let font: NSFont
    private let fixedSize: NSSize
    private var arrow: CAShapeLayer?
    private var pressed = false { didSet { refresh() } }

    init(title: String, kind: Kind, size: NSSize, fontSize: CGFloat = 15,
         weight: NSFont.Weight = .semibold, cornerRadius: CGFloat = 14) {
        self.title = title
        self.kind = kind
        self.fixedSize = size
        self.font = Look.font(fontSize, weight)
        self.field = Look.label(title, size: fontSize, weight: weight)
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        if kind == .card {
            layer?.borderWidth = 1
            layer?.borderColor = Look.hairline.cgColor
        }
        field.alignment = .center
        addSubview(field)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("FlatButton is built in code") }

    override var intrinsicContentSize: NSSize { fixedSize }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // The label inside must not steal the click: the whole button is the target.
    override func hitTest(_ point: NSPoint) -> NSView? {
        isHidden ? nil : (frame.contains(point) ? self : nil)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        let point = convert(event.locationInWindow, from: nil)
        if isEnabled, bounds.contains(point) { onTap?() }
    }

    override func layout() {
        super.layout()
        // Measure the text ourselves: a label's intrinsic size can lag behind its
        // font and clip the title. A text field also keeps 2 pt inside each edge.
        let text = (title as NSString).size(withAttributes: [.font: font])
        let width = min(ceil(text.width) + 8, max(0, bounds.width - 8))
        let height = ceil(text.height)
        field.frame = NSRect(x: ((bounds.width - width) / 2).rounded(),
                             y: ((bounds.height - height) / 2).rounded(),
                             width: width, height: height)
        if let arrow = arrow, let kind = chevron {
            arrow.frame = bounds
            let cx = bounds.midX, cy = bounds.midY
            let dx: CGFloat = 6, dy: CGFloat = 3.5
            let path = CGMutablePath()
            switch kind {
            case .down:
                path.move(to: CGPoint(x: cx - dx, y: cy + dy))
                path.addLine(to: CGPoint(x: cx, y: cy - dy))
                path.addLine(to: CGPoint(x: cx + dx, y: cy + dy))
            case .up:
                path.move(to: CGPoint(x: cx - dx, y: cy - dy))
                path.addLine(to: CGPoint(x: cx, y: cy + dy))
                path.addLine(to: CGPoint(x: cx + dx, y: cy - dy))
            }
            arrow.path = path
        }
    }

    private func rebuildArrow() {
        arrow?.removeFromSuperlayer()
        arrow = nil
        field.isHidden = chevron != nil
        if chevron != nil, let host = layer {
            let shape = CAShapeLayer()
            shape.fillColor = nil
            shape.lineWidth = 2.4
            shape.lineCap = .round
            shape.lineJoin = .round
            host.addSublayer(shape)
            arrow = shape
        }
        needsLayout = true
        refresh()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { title.isEmpty ? spokenLabel : title }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onTap?()
        return true
    }

    private func refresh() {
        field.stringValue = title
        let background: NSColor
        let foreground: NSColor
        switch (kind, isEnabled) {
        case (.primary, true):
            background = pressed ? (Look.amber.blended(withFraction: 0.25, of: .black) ?? Look.amber) : Look.amber
            foreground = Look.page
        case (.primary, false):
            background = NSColor(white: 1, alpha: 0.10)
            foreground = Look.muted
        case (.card, true):
            background = pressed ? NSColor(white: 0.26, alpha: 1) : Look.card
            foreground = Look.text
        case (.card, false):
            background = Look.card
            foreground = Look.muted
        case (.quiet, _):
            background = pressed ? NSColor(white: 1, alpha: 0.14) : .clear
            foreground = isEnabled ? NSColor(white: 1, alpha: 0.75) : NSColor(white: 1, alpha: 0.3)
        }
        layer?.backgroundColor = background.cgColor
        field.textColor = foreground
        arrow?.strokeColor = foreground.cgColor
        needsLayout = true
    }
}

/// A small floating window that never takes focus and never hides when the
/// app is inactive. Used for the countdown pill and the child's card.
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
    }
}

/// Window levels and factories shared by the full-screen effects.
enum Overlays {
    // The kiosk lock/message and the intercom panel sit at `.screenSaver`.
    // Everything else is placed against that level.

    /// Night tint: just under the kiosk level, so the red "mic live" banner of
    /// the intercom is never tinted, but menu bar, Dock and floating cards are.
    static let tintLevel = level(-1)
    /// Confetti: above the kiosk, so it also shows over a lock.
    static let confettiLevel = level(1)
    /// Red "Опікун 1 дивиться" banner: above everything.
    static let bannerLevel = level(2)

    private static func level(_ offset: Int) -> NSWindow.Level {
        NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + offset)
    }

    /// A transparent borderless window over all of `screen` that takes no clicks.
    static func clickThrough(on screen: NSScreen, level: NSWindow.Level) -> NSWindow {
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        // No `screen:` argument: with it the rect is read relative to that screen,
        // which would push a window on a second display off to the side.
        window.setFrame(screen.frame, display: false)
        window.level = level
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        return window
    }
}

extension NSScreen {
    /// The CoreGraphics id of this screen's display.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
#endif
