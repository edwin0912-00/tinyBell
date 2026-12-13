import Foundation

/// What the kiosk overlay shows on the child's screen. Pure and testable;
/// the AppKit window in tinybell-screen renders whatever screen this holds.
public enum OverlayScreen: Equatable {
    case hidden
    case message(text: String)   // child dismisses with the "read" button
    case locked(text: String)    // only a parent unlock clears it
}

/// Reduces parent commands into the overlay screen. A lock outranks a
/// message: a message never replaces a lock, and the child cannot dismiss
/// a lock. Ring, brightness and volume do not touch the overlay.
public struct OverlayState: Equatable {
    public private(set) var screen: OverlayScreen

    public init(screen: OverlayScreen = .hidden) {
        self.screen = screen
    }

    public var isLocked: Bool {
        if case .locked = screen { return true }
        return false
    }

    /// Apply a command from the parent. Returns true when the overlay changed.
    @discardableResult
    public mutating func apply(_ command: Command) -> Bool {
        let before = screen
        switch command {
        case .lock(let text):
            screen = .locked(text: text)
        case .unlock:
            screen = .hidden
        case .message(let text):
            if !isLocked { screen = .message(text: text) }
        default:
            break   // ring, brightness, volume, etc. leave the overlay as is
        }
        return screen != before
    }

    /// Sync the lock dimension from the daemon snapshot. The daemon is the
    /// authority on lock; a message set locally is left alone. Returns true
    /// when the overlay changed.
    @discardableResult
    public mutating func syncLock(from state: DeviceState) -> Bool {
        let before = screen
        if state.locked {
            screen = .locked(text: state.lockText ?? "")
        } else if isLocked {
            screen = .hidden
        }
        return screen != before
    }

    /// The child pressed "read" on a message. A lock cannot be dismissed here.
    @discardableResult
    public mutating func childDismiss() -> Bool {
        if case .message = screen {
            screen = .hidden
            return true
        }
        return false
    }
}
