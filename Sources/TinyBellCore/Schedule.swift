import Foundation

// Pure schedule engine (docs/features-v2.md). The daemon calls scheduleDue
// every 30 s with the previous call's `now` as `last`; nothing here touches
// the clock, the disk or the device, so every rule is unit-tested.

/// One thing the daemon must do because a schedule item came due.
public enum ScheduleAction: Equatable {
    case lock(text: String, id: String)
    case unlock(id: String)
    case message(String)
    case say(String)
}

/// A stale `last` (first run, a clock jump) must not replay months of
/// reminders, so scheduleDue never looks back further than this.
let scheduleLookback: TimeInterval = 7 * 24 * 60 * 60

/// Actions whose time falls in the half-open interval (last, now], oldest
/// first. Passing each call's `now` as the next call's `last` fires every
/// action exactly once, however the ticks are spaced.
///
/// - `lock` fires `.lock` at `start` and `.unlock` at `end`. With no `end`
///   it only locks.
/// - `message` and `say` fire at `start`. With `end` and `everyMinutes` they
///   repeat every N minutes; the last fire is at `end` or before it. With no
///   `end` there is no window, so they fire once.
/// - `days` names the day a window STARTS on (1 = Monday ... 7 = Sunday).
///   An `end` that is not later than `start` falls on the next day, so a
///   22:00-06:00 window that began on Friday unlocks on Saturday morning.
///   An `end` equal to `start` counts as no `end`.
/// - Malformed items (bad "HH:mm", unknown kind, no days) are ignored.
/// - Actions at the same instant come unlock, lock, message, say, so two
///   windows that touch never leave the Mac unlocked.
public func scheduleDue(_ items: [ScheduleItem], from last: Date, to now: Date,
                        calendar: Calendar) -> [ScheduleAction] {
    guard now > last, !items.isEmpty else { return [] }
    let from = max(last, now.addingTimeInterval(-scheduleLookback))

    struct Hit {
        var at: Date
        var rank: Int
        var index: Int
        var action: ScheduleAction
    }
    var hits: [Hit] = []
    func inRange(_ t: Date) -> Bool { t > from && t <= now }

    // A window starts on `day` and may end on the next day, so the day
    // before `from` can still own an end that falls inside (from, now].
    guard var day = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: from)) else { return [] }
    let lastDay = calendar.startOfDay(for: now)

    while day <= lastDay {
        let weekday = scheduleIsoWeekday(day, calendar)
        for (index, item) in items.enumerated() where item.days.contains(weekday) {
            guard let (start, end) = scheduleWindow(item, on: day, calendar) else { continue }
            switch item.kind {
            case "lock":
                if inRange(start) {
                    hits.append(Hit(at: start, rank: 1, index: index, action: .lock(text: item.text, id: item.id)))
                }
                if let end = end, inRange(end) {
                    hits.append(Hit(at: end, rank: 0, index: index, action: .unlock(id: item.id)))
                }
            case "message", "say":
                let say = item.kind == "say"
                let rank = say ? 3 : 2
                func action() -> ScheduleAction { say ? .say(item.text) : .message(item.text) }
                guard let end = end, let every = item.everyMinutes, every > 0 else {
                    if inRange(start) { hits.append(Hit(at: start, rank: rank, index: index, action: action())) }
                    break
                }
                let step = TimeInterval(every) * 60
                // First fire strictly after `from`.
                var k = start > from ? 0 : Int((from.timeIntervalSince(start) / step).rounded(.down)) + 1
                while true {
                    let t = start.addingTimeInterval(Double(k) * step)
                    if t > now || t > end { break }
                    hits.append(Hit(at: t, rank: rank, index: index, action: action()))
                    k += 1
                }
            default:
                break
            }
        }
        guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
        day = next
    }

    hits.sort { ($0.at, $0.rank, $0.index) < ($1.at, $1.rank, $1.index) }
    return hits.map { $0.action }
}

/// Lock items whose window is open at `now`: it started at or before `now`
/// and ends after it. The daemon keeps the lock only in memory, so after a
/// restart or reboot inside a window it calls this to lock again. A lock with
/// no usable `end` has no window (nothing would ever close it) and is not
/// listed. Each item appears once, in item order, as `.lock`.
public func scheduleOpenLocks(_ items: [ScheduleItem], at now: Date, calendar: Calendar) -> [ScheduleAction] {
    let today = calendar.startOfDay(for: now)
    // A window is shorter than a day, so one that began yesterday may still be open.
    guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today) else { return [] }
    var open: [ScheduleAction] = []
    for item in items where item.kind == "lock" {
        var day = yesterday
        while day <= today {
            if item.days.contains(scheduleIsoWeekday(day, calendar)),
               let (start, end) = scheduleWindow(item, on: day, calendar),
               let close = end, start <= now, now < close {
                open.append(.lock(text: item.text, id: item.id))
                break
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
    }
    return open
}

/// The window `item` opens on `day`. `end` is nil when the item has none, when
/// it is malformed, or when it equals `start`. Nil when `start` is malformed.
func scheduleWindow(_ item: ScheduleItem, on day: Date, _ calendar: Calendar) -> (start: Date, end: Date?)? {
    guard let s = scheduleMinutes(item.start),
          let start = scheduleInstant(day, minutes: s, calendar) else { return nil }
    var end: Date?
    if let e = item.end, let em = scheduleMinutes(e), em != s {
        let endDay = em > s ? day : calendar.date(byAdding: .day, value: 1, to: day)
        end = endDay.flatMap { scheduleInstant($0, minutes: em, calendar) }
    }
    return (start, end)
}

/// "HH:mm" (also "H:mm") to minutes after midnight. Nil when malformed.
func scheduleMinutes(_ clock: String) -> Int? {
    let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return nil }
    func number(_ s: Substring, max: Int) -> Int? {
        guard (1...2).contains(s.count), s.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let n = Int(s), n <= max else { return nil }
        return n
    }
    guard let h = number(parts[0], max: 23), let m = number(parts[1], max: 59) else { return nil }
    return h * 60 + m
}

/// 1 = Monday ... 7 = Sunday, whatever the calendar's firstWeekday is.
func scheduleIsoWeekday(_ day: Date, _ calendar: Calendar) -> Int {
    (calendar.component(.weekday, from: day) + 5) % 7 + 1   // .weekday: 1 = Sunday
}

/// Local wall-clock time `minutes` after midnight on the calendar day of `day`.
func scheduleInstant(_ day: Date, minutes: Int, _ calendar: Calendar) -> Date? {
    var c = calendar.dateComponents([.year, .month, .day], from: day)
    c.hour = minutes / 60
    c.minute = minutes % 60
    c.second = 0
    return calendar.date(from: c)
}
