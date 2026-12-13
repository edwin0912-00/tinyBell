#if canImport(AppKit)
import AppKit
import QuartzCore
import TinyBellCore

/// Core Animation layers that draw the fun animated frame around the kiosk
/// overlay. One builder per PerimeterStyle; LockWindow adds the returned
/// layer on top of the dim. All motion is on the GPU, so it is cheap even on
/// the old Intel target. Visual look is verified on-device.
enum Perimeter {
    static let thickness: CGFloat = 12

    static func makeLayer(style: PerimeterStyle, bounds: CGRect) -> CALayer? {
        switch style {
        case .none:    return nil
        case .rainbow: return rainbow(bounds)
        case .chase:   return dashed(bounds, pattern: [20, 16], duration: 0.6,
                                     color: NSColor(calibratedRed: 0, green: 0.9, blue: 1, alpha: 1).cgColor)
        case .ants:    return dashed(bounds, pattern: [11, 9], duration: 1.4,
                                     color: NSColor.white.cgColor)
        case .neon:    return neon(bounds)
        case .fire:    return fire(bounds)
        case .sparkle: return sparkle(bounds)
        }
    }

    // A rectangular stroke hugging the screen edge. White by default so it
    // also works as a gradient mask; callers override the color when drawn.
    private static func strokeShape(_ bounds: CGRect, width: CGFloat) -> CAShapeLayer {
        let s = CAShapeLayer()
        let inset = width / 2
        s.frame = bounds
        s.path = CGPath(rect: bounds.insetBy(dx: inset, dy: inset), transform: nil)
        s.fillColor = NSColor.clear.cgColor
        s.strokeColor = NSColor.white.cgColor
        s.lineWidth = width
        return s
    }

    private static func dashed(_ b: CGRect, pattern: [NSNumber], duration: Double, color: CGColor) -> CALayer {
        let s = strokeShape(b, width: thickness)
        s.strokeColor = color
        s.lineDashPattern = pattern
        let a = CABasicAnimation(keyPath: "lineDashPhase")
        a.fromValue = 0
        a.toValue = pattern.reduce(0) { $0 + $1.doubleValue }
        a.duration = duration
        a.repeatCount = .infinity
        s.add(a, forKey: "phase")
        return s
    }

    private static func neon(_ b: CGRect) -> CALayer {
        let s = strokeShape(b, width: thickness)
        let cyan = NSColor(calibratedRed: 0.1, green: 0.96, blue: 0.78, alpha: 1).cgColor
        s.strokeColor = cyan
        s.shadowColor = cyan
        s.shadowOffset = .zero
        s.shadowOpacity = 0.9
        s.shadowRadius = 10
        let glow = CABasicAnimation(keyPath: "shadowRadius")
        glow.fromValue = 6; glow.toValue = 26
        glow.duration = 1.6; glow.autoreverses = true; glow.repeatCount = .infinity
        s.add(glow, forKey: "glow")
        let width = CABasicAnimation(keyPath: "lineWidth")
        width.fromValue = thickness * 0.7; width.toValue = thickness * 1.25
        width.duration = 1.6; width.autoreverses = true; width.repeatCount = .infinity
        s.add(width, forKey: "width")
        return s
    }

    private static func fire(_ b: CGRect) -> CALayer {
        let s = strokeShape(b, width: thickness)
        s.strokeColor = NSColor.orange.cgColor
        s.shadowColor = NSColor(calibratedRed: 1, green: 0.35, blue: 0, alpha: 1).cgColor
        s.shadowOffset = .zero
        s.shadowOpacity = 0.85
        s.shadowRadius = 12
        let flicker = CAKeyframeAnimation(keyPath: "opacity")
        flicker.values = [1, 0.72, 1, 0.85, 1, 0.68, 1]
        flicker.keyTimes = [0, 0.15, 0.3, 0.5, 0.65, 0.8, 1]
        flicker.duration = 1.0
        flicker.repeatCount = .infinity
        s.add(flicker, forKey: "flicker")
        let hue = CAKeyframeAnimation(keyPath: "strokeColor")
        hue.values = [
            NSColor.orange.cgColor,
            NSColor.yellow.cgColor,
            NSColor(calibratedRed: 1, green: 0.3, blue: 0, alpha: 1).cgColor,
            NSColor.orange.cgColor,
        ]
        hue.duration = 1.2
        hue.repeatCount = .infinity
        s.add(hue, forKey: "hue")
        return s
    }

    private static func rainbow(_ b: CGRect) -> CALayer {
        let g = CAGradientLayer()
        g.frame = b
        g.startPoint = CGPoint(x: 0, y: 0)
        g.endPoint = CGPoint(x: 1, y: 1)
        let hues: [CGColor] = (0..<7).map {
            NSColor(calibratedHue: CGFloat($0) / 7.0, saturation: 0.9, brightness: 1, alpha: 1).cgColor
        }
        g.colors = hues + [hues[0]]
        g.mask = strokeShape(b, width: thickness)
        let n = g.colors!.count
        let base = (0..<n).map { NSNumber(value: Double($0) / Double(n - 1)) }
        g.locations = base
        let flow = CABasicAnimation(keyPath: "locations")
        flow.fromValue = base
        flow.toValue = base.map { NSNumber(value: $0.doubleValue - 1.0) }
        flow.duration = 3.0
        flow.repeatCount = .infinity
        g.add(flow, forKey: "flow")
        return g
    }

    private static func sparkle(_ b: CGRect) -> CALayer {
        let container = CALayer()
        container.frame = b
        let points = perimeterPoints(b.insetBy(dx: thickness, dy: thickness), count: 18)
        for (i, p) in points.enumerated() {
            let size: CGFloat = 7
            let dot = CALayer()
            dot.frame = CGRect(x: p.x - size / 2, y: p.y - size / 2, width: size, height: size)
            dot.cornerRadius = size / 2
            dot.backgroundColor = NSColor.white.cgColor
            let twinkle = CAKeyframeAnimation(keyPath: "opacity")
            twinkle.values = [0.12, 1.0, 0.12]
            twinkle.duration = 1.4
            twinkle.beginTime = CACurrentMediaTime() + Double(i) * 0.08
            twinkle.repeatCount = .infinity
            dot.add(twinkle, forKey: "twinkle")
            container.addSublayer(dot)
        }
        return container
    }

    // Evenly spaced points walking clockwise around a rectangle edge.
    private static func perimeterPoints(_ b: CGRect, count: Int) -> [CGPoint] {
        let perim = 2 * (b.width + b.height)
        let step = perim / CGFloat(count)
        return (0..<count).map { pointOnPerimeter(b, distance: CGFloat($0) * step) }
    }

    private static func pointOnPerimeter(_ b: CGRect, distance: CGFloat) -> CGPoint {
        var d = distance.truncatingRemainder(dividingBy: 2 * (b.width + b.height))
        if d < b.width { return CGPoint(x: b.minX + d, y: b.minY) }
        d -= b.width
        if d < b.height { return CGPoint(x: b.maxX, y: b.minY + d) }
        d -= b.height
        if d < b.width { return CGPoint(x: b.maxX - d, y: b.maxY) }
        d -= b.width
        return CGPoint(x: b.minX, y: b.maxY - d)
    }
}
#endif
