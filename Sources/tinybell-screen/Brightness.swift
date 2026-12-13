#if canImport(CoreGraphics)
import Foundation
import CoreGraphics
import TinyBellCore

/// Screen brightness for the child Mac, set on every active display through
/// the private DisplayServices framework (loaded at run time). Intel Macs
/// (the target) accept DisplayServicesSetBrightness directly.
enum Brightness {

    typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    static func set(_ level: Double) {
        let value = Float(clampUnit(level))
        guard let setBrightness = loadSetter() else { return }
        for display in activeDisplays() {
            _ = setBrightness(display, value)
        }
    }

    private static func loadSetter() -> SetFn? {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(path, RTLD_NOW),
              let sym = dlsym(handle, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(sym, to: SetFn.self)
    }

    private static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }
}
#endif
