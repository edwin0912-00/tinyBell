#if canImport(AppKit)
import AppKit
import QuartzCore

/// A short burst of confetti, hearts or stars over everything, with optional
/// big text in the middle. One click-through window per screen; the windows
/// are removed when the burst is over. The phone sends `confetti(kind, text)`.
final class Confetti {
    enum Kind: String {
        case confetti, hearts, stars

        init(wire: String) {
            self = Kind(rawValue: wire.trimmingCharacters(in: .whitespaces).lowercased()) ?? .confetti
        }
    }

    /// About three seconds on screen. Emission stops early so the last pieces
    /// can finish falling before the windows go.
    static let totalSeconds: TimeInterval = 3.4
    static let maxAtOnce = 3

    private var bursts: [Burst] = []

    func show(kind wire: String, text: String) {
        guard bursts.count < Confetti.maxAtOnce else {
            log("confetti: too many at once, dropped")
            return
        }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let burst = Burst(kind: Kind(wire: wire), text: String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)))
        bursts.append(burst)
        burst.start(on: screens)
        DispatchQueue.main.asyncAfter(deadline: .now() + Confetti.totalSeconds) { [weak self] in
            burst.end()
            self?.bursts.removeAll { $0 === burst }
        }
    }
}

/// One burst: the windows, the emitters, the optional text.
///
/// Core Animation emitters have two traps, both found by measuring them:
///  - An emitter is "pre-warmed": with the default `beginTime` its first frame
///    is already a steady-state cloud, and changing `birthRate` later re-runs
///    the history. So every emitter is started at "now" (`beginTime`) and gets
///    its birth rate once; the stars pulse with a NEW emitter per pulse.
///  - A `.line` emitter turns the emission direction by 90 degrees. A thin
///    `.rectangle` takes the direction as written (0 = right, pi/2 = up).
final class Burst {
    /// One screen's window, where its emitters live.
    private struct Stage {
        let host: CALayer
        let bounds: CGRect
        let scale: CGFloat
    }

    private let kind: Confetti.Kind
    private let text: String
    private var windows: [NSWindow] = []
    private var stages: [Stage] = []
    private var emitters: [CAEmitterLayer] = []
    private var ended = false

    init(kind: Confetti.Kind, text: String) {
        self.kind = kind
        self.text = text
    }

    func start(on screens: [NSScreen]) {
        for screen in screens {
            let (window, content) = makeWindow(on: screen)
            windows.append(window)
            guard let host = content.layer else { continue }
            let stage = Stage(host: host, bounds: content.bounds, scale: screen.backingScaleFactor)
            stages.append(stage)
            if !text.isEmpty { host.addSublayer(Burst.textLayer(text, in: content.bounds, scale: stage.scale)) }
            window.orderFrontRegardless()
        }
        switch kind {
        case .confetti, .hearts:
            // One continuous emitter for the first 1.2 s; the last pieces fall out after.
            launch(stopAfter: 1.2)
        case .stars:
            // Three quick pops from the middle, 0.7 s apart.
            for delay in [0.0, 0.7, 1.4] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.launch(stopAfter: 0.2) }
            }
        }
    }

    func end() {
        ended = true
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        for emitter in emitters { emitter.removeFromSuperlayer() }
        emitters.removeAll()
        stages.removeAll()
    }

    /// Start a fresh emitter on every screen, now, and stop its emission after `seconds`.
    private func launch(stopAfter seconds: Double) {
        guard !ended else { return }
        for stage in stages {
            let emitter = makeEmitter(bounds: stage.bounds, scale: stage.scale)
            stage.host.addSublayer(emitter)
            emitter.beginTime = emitter.convertTime(CACurrentMediaTime(), from: nil)   // start now, not pre-warmed
            emitters.append(emitter)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak emitter] in emitter?.birthRate = 0 }
        }
    }

    private func makeWindow(on screen: NSScreen) -> (NSWindow, NSView) {
        let window = Overlays.clickThrough(on: screen, level: Overlays.confettiLevel)
        let content = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        content.wantsLayer = true
        window.contentView = content
        return (window, content)
    }

    // MARK: emitters

    private func makeEmitter(bounds: CGRect, scale: CGFloat) -> CAEmitterLayer {
        let emitter = CAEmitterLayer()
        emitter.frame = bounds
        emitter.renderMode = .unordered
        // Speeds, gravity and piece size follow the screen height: fixed numbers
        // looked thin on a big display and fine on a small one. A 900 pt screen
        // (the child's Air) is the reference.
        let h = bounds.height
        let unit = max(1, h / 900)
        switch kind {
        case .confetti:
            // A shower from the top edge that reaches the bottom in about 1.7 s.
            emitter.emitterShape = .rectangle
            emitter.emitterPosition = CGPoint(x: bounds.midX, y: bounds.maxY + 12)
            emitter.emitterSize = CGSize(width: bounds.width, height: 4)
            emitter.emitterCells = Burst.palette([0xff9f43, 0xff5c8a, 0x4cc3ff, 0x5be37d, 0xffd93d, 0xb57bff]).enumerated().map { i, color in
                let image = i % 3 == 2 ? ParticleArt.dot(scale: scale) : ParticleArt.strip(scale: scale)
                return Burst.cell(image: image, scale: scale, color: color, rate: 24, lifetime: 1.8,
                                  velocity: 0.30 * h, velocityRange: 0.12 * h, longitude: -.pi / 2, range: .pi / 5,
                                  yAccel: -0.32 * h, spin: 6, size: 1.1 * unit)
            }
        case .hearts:
            // Hearts float up from the bottom edge, slowing as they rise.
            emitter.emitterShape = .rectangle
            emitter.emitterPosition = CGPoint(x: bounds.midX, y: bounds.minY - 12)
            emitter.emitterSize = CGSize(width: bounds.width, height: 4)
            emitter.emitterCells = Burst.palette([0xff5c8a, 0xff3b4e, 0xff7bd0, 0xffb3c7]).map { color in
                Burst.cell(image: ParticleArt.heart(scale: scale), scale: scale, color: color, rate: 12, lifetime: 1.9,
                           velocity: 0.55 * h, velocityRange: 0.15 * h, longitude: .pi / 2, range: .pi / 9,
                           yAccel: -0.12 * h, spin: 0.6, size: 1.2 * unit)
            }
        case .stars:
            // Pops from the middle of the screen.
            emitter.emitterShape = .point
            emitter.emitterPosition = CGPoint(x: bounds.midX, y: bounds.midY)
            emitter.emitterCells = Burst.palette([0xffd93d, 0xff9f43, 0xffffff, 0xfff1a8]).map { color in
                Burst.cell(image: ParticleArt.star(scale: scale), scale: scale, color: color, rate: 130, lifetime: 1.5,
                           velocity: 0.34 * h, velocityRange: 0.15 * h, longitude: 0, range: .pi * 2,
                           yAccel: -0.12 * h, spin: 4, size: 0.9 * unit)
            }
        }
        return emitter
    }

    private static func palette(_ hex: [UInt32]) -> [NSColor] {
        hex.map {
            NSColor(srgbRed: CGFloat(($0 >> 16) & 0xff) / 255, green: CGFloat(($0 >> 8) & 0xff) / 255,
                    blue: CGFloat($0 & 0xff) / 255, alpha: 1)
        }
    }

    private static func cell(image: CGImage?, scale: CGFloat, color: NSColor, rate: Float, lifetime: Float,
                             velocity: CGFloat, velocityRange: CGFloat, longitude: CGFloat, range: CGFloat,
                             yAccel: CGFloat, spin: CGFloat, size: CGFloat) -> CAEmitterCell {
        let c = CAEmitterCell()
        c.contents = image
        c.contentsScale = scale
        c.color = color.cgColor
        c.birthRate = rate
        c.lifetime = lifetime
        c.lifetimeRange = 0.3
        c.velocity = velocity
        c.velocityRange = velocityRange
        c.emissionLongitude = longitude
        c.emissionRange = range
        c.yAcceleration = yAccel
        c.spin = spin * 0.25
        c.spinRange = spin
        c.scale = size
        c.scaleRange = 0.35
        c.alphaSpeed = -0.35
        return c
    }

    // MARK: big text

    /// The text sits on a dark rounded plate so it reads on any background. It
    /// pops in with a spring and fades out near the end of the burst.
    static func textLayer(_ text: String, in bounds: CGRect, scale: CGFloat) -> CALayer {
        let points: CGFloat = text.count <= 18 ? 96 : (text.count <= 40 ? 64 : 44)
        let font = NSFont.systemFont(ofSize: points, weight: .heavy)
        let maxWidth = min(bounds.width * 0.8, 1200)
        let pad: CGFloat = 28

        // One attributed string both measures and draws, so the two cannot differ.
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let box = attributed.boundingRect(with: NSSize(width: maxWidth, height: 10_000),
                                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        let textSize = CGSize(width: ceil(box.width), height: ceil(box.height))

        let plate = CALayer()
        plate.frame = CGRect(x: ((bounds.width - textSize.width) / 2 - pad).rounded(),
                             y: ((bounds.height - textSize.height) / 2 - pad / 2).rounded(),
                             width: textSize.width + 2 * pad, height: textSize.height + pad)
        plate.cornerRadius = 32
        plate.backgroundColor = Look.page.withAlphaComponent(0.62).cgColor
        plate.zPosition = 10   // above the particles, which are added later

        let layer = CATextLayer()
        layer.string = attributed
        layer.alignmentMode = .center
        layer.isWrapped = true
        layer.contentsScale = scale
        // CATextLayer lays a line out a few points wider than it is measured
        // (an emoji at the end wrapped onto its own line). The layer gets slack
        // on each side; the text stays centred, the plate stays snug.
        let slack: CGFloat = 40
        layer.frame = CGRect(x: pad - slack / 2, y: pad / 2 - 2, width: textSize.width + slack, height: textSize.height + 4)
        plate.addSublayer(layer)

        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.4
        pop.toValue = 1
        pop.mass = 1
        pop.stiffness = 180
        pop.damping = 12
        pop.duration = pop.settlingDuration
        plate.add(pop, forKey: "pop")

        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, 0.8, 1]
        fade.duration = Confetti.totalSeconds - 0.1
        fade.isRemovedOnCompletion = false
        fade.fillMode = .forwards
        plate.add(fade, forKey: "fade")
        return plate
    }
}

/// White particle shapes. The emitter cell tints them, so one image per shape
/// serves every color.
enum ParticleArt {
    static func strip(scale: CGFloat) -> CGImage? {
        make(width: 10, height: 16, scale: scale) { ctx, size in
            ctx.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: 2 * scale, cornerHeight: 2 * scale, transform: nil))
            ctx.fillPath()
        }
    }

    static func dot(scale: CGFloat) -> CGImage? {
        make(width: 12, height: 12, scale: scale) { ctx, size in
            ctx.fillEllipse(in: CGRect(origin: .zero, size: size))
        }
    }

    static func heart(scale: CGFloat) -> CGImage? {
        make(width: 30, height: 28, scale: scale) { ctx, s in
            let w = s.width, h = s.height
            let path = CGMutablePath()
            path.move(to: CGPoint(x: w * 0.5, y: h * 0.04))
            path.addCurve(to: CGPoint(x: w * 0.02, y: h * 0.64),
                          control1: CGPoint(x: w * 0.30, y: h * 0.22), control2: CGPoint(x: w * 0.02, y: h * 0.42))
            path.addCurve(to: CGPoint(x: w * 0.5, y: h * 0.76),
                          control1: CGPoint(x: w * 0.02, y: h * 0.92), control2: CGPoint(x: w * 0.38, y: h * 0.98))
            path.addCurve(to: CGPoint(x: w * 0.98, y: h * 0.64),
                          control1: CGPoint(x: w * 0.62, y: h * 0.98), control2: CGPoint(x: w * 0.98, y: h * 0.92))
            path.addCurve(to: CGPoint(x: w * 0.5, y: h * 0.04),
                          control1: CGPoint(x: w * 0.98, y: h * 0.42), control2: CGPoint(x: w * 0.70, y: h * 0.22))
            path.closeSubpath()
            ctx.addPath(path)
            ctx.fillPath()
        }
    }

    static func star(scale: CGFloat) -> CGImage? {
        make(width: 30, height: 30, scale: scale) { ctx, s in
            let center = CGPoint(x: s.width / 2, y: s.height / 2)
            let outer = min(s.width, s.height) / 2
            let inner = outer * 0.45
            let path = CGMutablePath()
            for i in 0..<10 {
                let radius = i % 2 == 0 ? outer : inner
                let angle = CGFloat.pi / 2 + CGFloat(i) * CGFloat.pi / 5   // first point straight up
                let p = CGPoint(x: center.x + cos(angle) * radius, y: center.y + sin(angle) * radius)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            path.closeSubpath()
            ctx.addPath(path)
            ctx.fillPath()
        }
    }

    /// Draw white shapes into a bitmap of `width` x `height` points at `scale`.
    private static func make(width: CGFloat, height: CGFloat, scale: CGFloat,
                             draw: (CGContext, CGSize) -> Void) -> CGImage? {
        let w = max(1, Int((width * scale).rounded()))
        let h = max(1, Int((height * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(NSColor.white.cgColor)
        draw(ctx, CGSize(width: w, height: h))
        return ctx.makeImage()
    }
}
#endif
