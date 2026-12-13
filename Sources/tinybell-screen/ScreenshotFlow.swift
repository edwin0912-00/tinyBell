#if canImport(AppKit)
import AppKit
import CoreGraphics
import ImageIO

/// "Опікун 1 дивиться": a screenshot the child sees coming.
///
/// The order is the rule, and it lives in this one class:
///   1. `run()` puts a red banner on EVERY screen and starts a 3 s clock.
///   2. `captureAfterBanner()` is the only place that captures the screen.
///      It runs only from the timer `run()` sets once the banner is up, and it
///      checks again that the banner is on screen on the captured display and
///      has been up for the full 3 s. If not, it captures nothing.
///   3. The banner stays on screen 1 s after the capture.
/// Nothing else captures the screen: no timer, no schedule, no other event.
final class ScreenshotFlow {
    static let directory = "/Users/Shared/tinybell"
    static let path = directory + "/shot.jpg"
    static let bannerSeconds: TimeInterval = 3
    static let afterSeconds: TimeInterval = 1
    static let maxWidth = 1600
    static let quality = 0.7
    static let bannerHeight: CGFloat = 64

    /// Everything the flow touches outside itself. The defaults are the real
    /// calls; the checks swap them to run the flow without a screen.
    struct Hooks {
        var hasAccess: () -> Bool = { CGPreflightScreenCaptureAccess() }
        var requestAccess: () -> Bool = { CGRequestScreenCaptureAccess() }
        var mainDisplay: () -> CGDirectDisplayID = { CGMainDisplayID() }
        var capture: (CGDirectDisplayID) -> CGImage? = { CGDisplayCreateImage($0) }
        var makeBanner: (NSScreen) -> NSWindow = { ScreenshotFlow.makeBanner(on: $0) }
        var save: (CGImage) -> Void = { ScreenshotFlow.save($0) }
        var now: () -> Date = { Date() }
        var after: (TimeInterval, @escaping () -> Void) -> Void = { seconds, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
    }

    private let hooks: Hooks
    private var banners: [CGDirectDisplayID: NSWindow] = [:]
    private var bannerUpAt: Date?
    private var busy = false
    private var askedForAccess = false
    private let worker = DispatchQueue(label: "tinybell.screen.shot")

    init(hooks: Hooks = Hooks()) {
        self.hooks = hooks
    }

    func run() {
        guard !busy else {
            log("screenshot: one is already in progress")
            return
        }
        // Without Screen Recording permission macOS hands back only the wallpaper,
        // so nothing is captured and there is nothing to announce. Ask once; the
        // child sees the system prompt.
        guard hooks.hasAccess() else {
            if askedForAccess {
                log("screenshot: Screen Recording permission is still missing, nothing captured")
            } else {
                askedForAccess = true
                let granted = hooks.requestAccess()
                log("screenshot: Screen Recording permission is missing; asked once (granted now: \(granted)). Turn tinybell-screen on in System Settings > Privacy & Security > Screen Recording.")
            }
            return
        }
        busy = true
        showBanners()
        hooks.after(ScreenshotFlow.bannerSeconds) { [weak self] in self?.captureAfterBanner() }
    }

    // MARK: banner

    private func showBanners() {
        hideBanners()
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let window = hooks.makeBanner(screen)
            window.orderFrontRegardless()
            banners[id] = window
        }
        bannerUpAt = hooks.now()
        log("screenshot: banner up on \(banners.count) screen(s)")
    }

    private func hideBanners() {
        for window in banners.values { window.orderOut(nil) }
        banners.removeAll()
        bannerUpAt = nil
    }

    /// A red bar across the top of one screen, above everything, click-through.
    static func makeBanner(on screen: NSScreen) -> NSWindow {
        let frame = NSRect(x: screen.frame.minX, y: screen.frame.maxY - bannerHeight,
                           width: screen.frame.width, height: bannerHeight)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.setFrame(frame, display: false)
        window.level = Overlays.bannerLevel
        window.isOpaque = true
        window.backgroundColor = Look.alert
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]

        let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = Look.alert.cgColor
        let text = Look.label("Опікун 1 дивиться", size: 30, weight: .bold)
        text.alignment = .center
        text.frame = NSRect(x: 0, y: (bannerHeight - 38) / 2, width: frame.width, height: 38)
        text.autoresizingMask = [.width]   // stays centred if the screen changes size
        content.addSubview(text)
        window.contentView = content
        return window
    }

    // MARK: capture

    private func captureAfterBanner() {
        let display = hooks.mainDisplay()
        let upFor = bannerUpAt.map { hooks.now().timeIntervalSince($0) } ?? 0
        guard let banner = banners[display], banner.isVisible,
              upFor >= ScreenshotFlow.bannerSeconds - 0.1 else {
            log("screenshot: refused, the banner has not been up on the main display for the full \(Int(ScreenshotFlow.bannerSeconds)) s")
            finish(after: 0)
            return
        }
        let image = hooks.capture(display)
        finish(after: ScreenshotFlow.afterSeconds)   // the banner stays 1 s after the capture
        guard let captured = image else {
            log("screenshot: the display returned no image")
            return
        }
        let save = hooks.save
        worker.async { save(captured) }
    }

    private func finish(after seconds: TimeInterval) {
        hooks.after(seconds) { [weak self] in
            self?.hideBanners()
            self?.busy = false
        }
    }

    /// JPEG to the shared folder. The folder is world-writable (0777) because the
    /// child's session writes it and the root daemon serves it; the file itself
    /// is 0600, readable by the child's user and by root only.
    static func save(_ image: CGImage) {
        guard let jpeg = ShotEncoder.jpeg(from: image, maxWidth: maxWidth, quality: quality) else {
            log("screenshot: JPEG encoding failed")
            return
        }
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o777])
            chmod(directory, 0o777)   // the umask trimmed the mode above
            try jpeg.data.write(to: URL(fileURLWithPath: path), options: .atomic)
            chmod(path, 0o600)
            log("screenshot: saved \(jpeg.width)x\(jpeg.height), \(jpeg.data.count) bytes")
        } catch {
            log("screenshot: cannot save (\((error as NSError).domain) \((error as NSError).code))")
        }
    }
}

/// Shrinks a capture to at most `maxWidth` pixels wide and encodes it as JPEG.
enum ShotEncoder {
    static func jpeg(from image: CGImage, maxWidth: Int, quality: Double) -> (data: Data, width: Int, height: Int)? {
        var output = image
        if image.width > maxWidth {
            let width = maxWidth
            let height = max(1, Int((Double(image.height) * Double(maxWidth) / Double(image.width)).rounded()))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = ctx.makeImage() else { return nil }
            output = scaled
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        let options = [kCGImageDestinationLossyCompressionQuality as String: quality] as CFDictionary
        CGImageDestinationAddImage(destination, output, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (data as Data, output.width, output.height)
    }
}
#endif
