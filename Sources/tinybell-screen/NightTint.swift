#if canImport(AppKit)
import AppKit

/// Night mode's warm tint: a click-through amber window over each screen. It
/// sits just under the kiosk level, so it warms the menu bar, Dock and every
/// app but never changes the colour of the intercom's red "mic live" banner.
/// Brightness and volume for night mode arrive as their own events.
final class NightTint {
    /// Warm amber at low alpha.
    static let color = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.26, alpha: 0.18)

    private(set) var isOn = false
    private var windows: [NSWindow] = []
    private var observer: NSObjectProtocol?

    init() {
        // A screen plugged in or out while night mode is on must be tinted too.
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isOn else { return }
            self.rebuild()
        }
    }

    deinit {
        if let observer = observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Idempotent: safe to call every poll.
    func set(_ on: Bool) {
        if on == isOn {
            if on && windows.isEmpty { rebuild() }
            return
        }
        isOn = on
        if on { rebuild() } else { clear() }
        log("night tint \(on ? "on" : "off")")
    }

    private func rebuild() {
        clear()
        for screen in NSScreen.screens {
            let window = Overlays.clickThrough(on: screen, level: Overlays.tintLevel)
            window.backgroundColor = NightTint.color
            window.orderFrontRegardless()
            windows.append(window)
        }
    }

    private func clear() {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
    }
}
#endif
