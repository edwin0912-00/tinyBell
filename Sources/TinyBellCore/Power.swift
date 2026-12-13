import Foundation

// Parsers for the two power facts the daemon reports (docs/features-v2.md):
// battery from `pmset -g batt`, idle time from the IOHIDSystem registry
// entry (`ioreg -r -c IOHIDSystem -d 1`). Pure text in, value out, so the
// formats are pinned by tests and the daemon only runs the tools.

public struct BatteryReading: Equatable {
    public var percent: Int      // 0 ... 100
    public var charging: Bool    // true only while the battery is taking charge
    public init(percent: Int, charging: Bool) { self.percent = percent; self.charging = charging }
}

/// First battery line of `pmset -g batt`, for example
///   -InternalBattery-0 (id=4522083)	78%; charging; 1:05 remaining present: true
/// `charging` is true for "charging" and "finishing charge". "charged"
/// (full on AC), "discharging" and "AC attached; not charging" are false.
/// A Mac with no battery prints no percentage, so the result is nil.
public func parsePmsetBattery(_ text: String) -> BatteryReading? {
    for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
        guard let pct = line.firstIndex(of: "%") else { continue }
        let digits = String(line[..<pct].reversed().prefix(while: { $0 >= "0" && $0 <= "9" }).reversed())
        guard let value = Int(digits) else { continue }
        let parts = line[line.index(after: pct)...]
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        var charging = false
        for part in parts {
            // "discharging" and "not charging" must win over the word "charging".
            if part.hasPrefix("discharging") || part.hasPrefix("not charging") { charging = false; break }
            if part.hasPrefix("charging") || part.hasPrefix("finishing charge") { charging = true }
        }
        return BatteryReading(percent: min(100, max(0, value)), charging: charging)
    }
    return nil
}

/// Whole seconds since the last keyboard or mouse event, from the
/// `"HIDIdleTime" = <nanoseconds>` line of the IOHIDSystem registry entry.
public func parseHIDIdleSeconds(_ text: String) -> Int? {
    guard let key = text.range(of: "\"HIDIdleTime\"") else { return nil }
    var rest = text[key.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
    guard rest.first == "=" else { return nil }
    rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
    let digits = rest.prefix(while: { $0 >= "0" && $0 <= "9" })
    guard let nanoseconds = UInt64(digits) else { return nil }
    return Int(nanoseconds / 1_000_000_000)
}
