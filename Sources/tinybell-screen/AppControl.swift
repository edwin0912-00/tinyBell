#if canImport(AppKit)
import AppKit
import IOKit.pwr_mgt

/// "Close an app" (for example Roblox). It asks matching apps to quit the way
/// Cmd-Q does, so an app that wants to save first can still say so. Nothing is
/// force-killed.
enum AppCloser {
    /// A name shorter than this would match half the apps on the Mac.
    static let minimumNeedle = 2

    /// Never closed, whatever name the phone sends. The agent itself is also
    /// skipped by bundle id prefix and by process id.
    static let protectedBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.loginwindow",
        "com.apple.dock",
        "com.apple.systemuiserver",
        "com.apple.windowserver",
        "com.apple.securityagent",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
    ]

    /// Case-insensitive "contains" on the app name or the bundle id.
    static func matches(name: String?, bundleID: String?, needle: String) -> Bool {
        let n = needle.lowercased()
        guard !n.isEmpty else { return false }
        return (name?.lowercased().contains(n) ?? false) || (bundleID?.lowercased().contains(n) ?? false)
    }

    static func isProtected(bundleID: String?, processID: pid_t) -> Bool {
        if processID == ProcessInfo.processInfo.processIdentifier { return true }
        guard let id = bundleID?.lowercased() else { return false }
        return protectedBundleIDs.contains(id) || id.hasPrefix("com.tinybell")
    }

    /// Ask every matching app to quit. Returns the names that were asked.
    @discardableResult
    static func close(matching raw: String) -> [String] {
        let needle = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= minimumNeedle else {
            log("closeApp: the name is too short, ignored")
            return []
        }
        var asked: [NSRunningApplication] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy != .prohibited {
            guard matches(name: app.localizedName, bundleID: app.bundleIdentifier, needle: needle) else { continue }
            guard !isProtected(bundleID: app.bundleIdentifier, processID: app.processIdentifier) else {
                log("closeApp: \(app.localizedName ?? "?") is protected, left alone")
                continue
            }
            if app.terminate() { asked.append(app) }
        }
        let names = asked.map { $0.localizedName ?? $0.bundleIdentifier ?? "?" }
        log("closeApp: asked \(names.count) app(s) to quit: \(names.joined(separator: ", "))")
        if !asked.isEmpty {
            // Leave a trace if an app ignored the request (an unsaved-work sheet).
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                for app in asked where !app.isTerminated {
                    log("closeApp: \(app.localizedName ?? "?") is still running after 5 s")
                }
            }
        }
        return names
    }
}

/// Wakes the display as if the user had touched the Mac.
enum Wake {
    // One assertion id, reused: a repeat call refreshes it instead of piling up.
    private static var assertion: IOPMAssertionID = 0

    @discardableResult
    static func userActivity() -> Bool {
        let result = IOPMAssertionDeclareUserActivity("tinyBell wake display" as CFString, kIOPMUserActiveLocal, &assertion)
        if result != kIOReturnSuccess { log("wakeDisplay: IOPMAssertionDeclareUserActivity returned \(result)") }
        return result == kIOReturnSuccess
    }
}

/// Where the ring sound clips live: `<home>/sounds/<name>`. The owner drops
/// the clips there; the phone picks one by file name.
enum RingSounds {
    static let directory = "/Library/Application Support/tinybell/sounds"

    /// The clip for `name`, or nil (default alert) when the name is empty, is
    /// not a plain file name, or the file is not there.
    static func url(for name: String?, in directory: String = RingSounds.directory) -> URL? {
        guard let name = name, !name.isEmpty, name.utf8.count <= 255,
              name == (name as NSString).lastPathComponent,   // no folders, no ".."
              !name.hasPrefix("."),
              !name.contains("\0") else { return nil }
        let path = (directory as NSString).appendingPathComponent(name)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
        return URL(fileURLWithPath: path)
    }
}
#endif
