import Foundation

/// Animated frame drawn around the edge of the kiosk overlay. Pure here;
/// the Core Animation layers that actually move live in the screen target.
public enum PerimeterStyle: String, Codable, Equatable, CaseIterable {
    case none, rainbow, chase, neon, ants, fire, sparkle
}

/// A named situation the overlay shows. Each theme owns one perimeter style
/// (the map the owner approved on 2026-10-31). A preset sets the theme; the
/// screen reads it from the device snapshot.
public enum Theme: String, Codable, Equatable, CaseIterable {
    case plain, bedtime, dinner, message, read, stop, ring, unlock

    public var perimeter: PerimeterStyle {
        switch self {
        case .plain:   return .none
        case .bedtime: return .neon
        case .dinner:  return .chase
        case .message: return .sparkle
        case .read:    return .ants
        case .stop:    return .fire
        case .ring:    return .rainbow
        case .unlock:  return .sparkle
        }
    }
}

public extension PerimeterStyle {
    /// Pick the perimeter for what is on screen. A named theme wins; without
    /// one, fall back to a sensible default per screen kind.
    static func resolve(screen: OverlayScreen, theme: String?) -> PerimeterStyle {
        if let theme = theme, let t = Theme(rawValue: theme) { return t.perimeter }
        switch screen {
        case .hidden:  return .none
        case .message: return .sparkle
        case .locked:  return .neon
        }
    }
}
