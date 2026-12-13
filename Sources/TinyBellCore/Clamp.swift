import Foundation

/// Clamp a level to the unit range 0...1. NaN maps to 0 so a bad value can
/// never push a device to an undefined state. Volume and brightness both
/// use this before touching hardware.
public func clampUnit(_ x: Double) -> Double {
    if x.isNaN { return 0 }
    return min(1.0, max(0.0, x))
}
