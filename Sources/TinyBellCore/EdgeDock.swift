import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Pure placement geometry used only by the visible child panel.
public enum DockSide: String, Codable, Equatable { case left, right }
public enum EdgeDock {
    public static func nearest(to frame: CGRect, in area: CGRect) -> DockSide {
        abs(frame.origin.x - area.origin.x) < abs((area.origin.x + area.size.width) - (frame.origin.x + frame.size.width)) ? .left : .right
    }
    public static func visible(collapsed: Bool, covered: Bool, pointerNear: Bool, briefHint: Bool) -> Bool {
        !covered && (!collapsed || pointerNear || briefHint)
    }
    public static func shouldFold(collapsed: Bool, pointerInside: Bool, idleSeconds: Double) -> Bool {
        !collapsed && !pointerInside && idleSeconds >= 7
    }
    public static func frame(size: CGSize, in area: CGRect, side: DockSide, centerY: CGFloat) -> CGRect {
        let width = min(max(1, size.width), area.size.width), height = min(max(1, size.height), area.size.height)
        let x = side == .left ? area.origin.x : (area.origin.x + area.size.width) - width
        let y = max(area.origin.y, min(centerY - height / 2, (area.origin.y + area.size.height) - height))
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// Only recognizes foreground browser apps for a visible reminder. It neither
/// intercepts launching nor closes any applications.
public enum BrowserReminderRule {
    private static let known = ["com.apple.safari", "com.google.chrome", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.browser", "com.vivaldi.vivaldi", "com.operasoftware.opera", "org.chromium.chromium", "company.thebrowser.browser", "com.duckduckgo.macos.browser", "app.zen-browser.zen", "org.mozilla.focus", "net.waterfox.waterfox", "com.torproject.torbrowser"]
    public static func matches(bundleID: String?, registeredBrowsers: Set<String> = [],
                                excludedBundleIDs: Set<String> = []) -> Bool {
        guard let id = bundleID?.lowercased(), !id.isEmpty,
              !excludedBundleIDs.contains(where: { $0.lowercased() == id }) else { return false }
        return known.contains { id == $0 || id.hasPrefix($0 + ".") } || registeredBrowsers.contains(id)
    }
}
