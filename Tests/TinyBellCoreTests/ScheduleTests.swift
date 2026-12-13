import XCTest
@testable import TinyBellCore

// Schedule engine and power parsers (docs/features-v2.md).
// Dates: Fri 2026-10-30, Sat 2026-10-31, Sun 2026-11-01, Mon 2026-11-02.
// Madrid fell back from CEST to CET on Sun 2026-10-25.

private let madrid: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Europe/Madrid")!
    return c
}()

private func at(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int = 0) -> Date {
    madrid.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
}

private func due(_ items: [ScheduleItem], _ from: Date, _ to: Date) -> [ScheduleAction] {
    scheduleDue(items, from: from, to: to, calendar: madrid)
}

private let everyDay = Array(1...7)

private func lockItem(id: String = "bed", days: [Int] = everyDay, start: String = "21:00",
                      end: String? = "07:00", text: String = "Спати") -> ScheduleItem {
    ScheduleItem(id: id, kind: "lock", text: text, days: days, start: start, end: end)
}

final class ScheduleEngineTests: XCTestCase {
    func testLockWindowStartAndEnd() {
        let items = [lockItem()]
        // The tick that covers 21:00 locks.
        XCTAssertEqual(due(items, at(2026, 10, 31, 20, 59, 40), at(2026, 10, 31, 21, 0, 10)),
                       [.lock(text: "Спати", id: "bed")])
        // Nothing fires before the start or in the middle of the window.
        XCTAssertEqual(due(items, at(2026, 10, 31, 20, 0), at(2026, 10, 31, 20, 59, 59)), [])
        XCTAssertEqual(due(items, at(2026, 10, 31, 21, 0, 1), at(2026, 10, 31, 23, 0)), [])
        // The tick that covers 07:00 unlocks.
        XCTAssertEqual(due(items, at(2026, 11, 1, 6, 59, 40), at(2026, 11, 1, 7, 0, 10)),
                       [.unlock(id: "bed")])
        XCTAssertEqual(due(items, at(2026, 11, 1, 7, 0, 1), at(2026, 11, 1, 12, 0)), [])
    }

    func testIntervalIsHalfOpen() {
        let items = [lockItem()]
        let start = at(2026, 10, 31, 21, 0)
        // An action exactly at `now` fires ...
        XCTAssertEqual(due(items, at(2026, 10, 31, 20, 0), start), [.lock(text: "Спати", id: "bed")])
        // ... and one exactly at `last` does not (the previous tick fired it).
        XCTAssertEqual(due(items, start, at(2026, 10, 31, 22, 0)), [])
    }

    func testTwoNightsComeOutInOrder() {
        XCTAssertEqual(due([lockItem()], at(2026, 10, 30, 12, 0), at(2026, 11, 1, 12, 0)), [
            .lock(text: "Спати", id: "bed"),    // Fri 21:00
            .unlock(id: "bed"),                  // Sat 07:00
            .lock(text: "Спати", id: "bed"),    // Sat 21:00
            .unlock(id: "bed"),                  // Sun 07:00
        ])
    }

    func testDayFilterMondayToFriday() {
        let items = [lockItem(days: [1, 2, 3, 4, 5], start: "21:00", end: nil)]
        let lock = ScheduleAction.lock(text: "Спати", id: "bed")
        XCTAssertEqual(due(items, at(2026, 10, 30, 20, 0), at(2026, 10, 30, 22, 0)), [lock])   // Fri
        XCTAssertEqual(due(items, at(2026, 10, 31, 20, 0), at(2026, 10, 31, 22, 0)), [])       // Sat
        XCTAssertEqual(due(items, at(2026, 11, 1, 20, 0), at(2026, 11, 1, 22, 0)), [])         // Sun
        XCTAssertEqual(due(items, at(2026, 11, 2, 20, 0), at(2026, 11, 2, 22, 0)), [lock])     // Mon
    }

    func testIsoWeekdayIsIndependentOfFirstWeekday() {
        for first in [1, 2] {
            var cal = madrid
            cal.firstWeekday = first
            XCTAssertEqual(scheduleIsoWeekday(at(2026, 11, 2, 12, 0), cal), 1)    // Monday
            XCTAssertEqual(scheduleIsoWeekday(at(2026, 10, 31, 12, 0), cal), 6)   // Saturday
            XCTAssertEqual(scheduleIsoWeekday(at(2026, 11, 1, 12, 0), cal), 7)    // Sunday
        }
        // Sunday only, so day 7 and not day 0.
        let sundays = [lockItem(days: [7], start: "10:00", end: nil)]
        XCTAssertEqual(due(sundays, at(2026, 10, 31, 0, 0), at(2026, 10, 31, 23, 59)), [])
        XCTAssertEqual(due(sundays, at(2026, 11, 1, 0, 0), at(2026, 11, 1, 23, 59)),
                       [.lock(text: "Спати", id: "bed")])
    }

    func testRemindersEveryNMinutesInsideWindow() {
        let water = ScheduleItem(id: "w", kind: "message", text: "Water", days: everyDay,
                                 start: "09:00", end: "10:00", everyMinutes: 30)
        let m = ScheduleAction.message("Water")
        // 09:00, 09:30 and 10:00: the end itself is inside the window.
        XCTAssertEqual(due([water], at(2026, 10, 31, 8, 0), at(2026, 10, 31, 11, 0)), [m, m, m])
        XCTAssertEqual(due([water], at(2026, 10, 31, 8, 59, 59), at(2026, 10, 31, 9, 0)), [m])        // start
        XCTAssertEqual(due([water], at(2026, 10, 31, 9, 0), at(2026, 10, 31, 9, 29, 59)), [])         // between
        XCTAssertEqual(due([water], at(2026, 10, 31, 9, 29, 59), at(2026, 10, 31, 9, 30)), [m])       // repeat
        XCTAssertEqual(due([water], at(2026, 10, 31, 9, 59, 59), at(2026, 10, 31, 10, 0)), [m])       // end
        XCTAssertEqual(due([water], at(2026, 10, 31, 10, 0), at(2026, 10, 31, 23, 0)), [])            // after
        XCTAssertEqual(due([water], at(2026, 10, 31, 0, 0), at(2026, 10, 31, 8, 59, 59)), [])         // before
    }

    func testSayItemSpeaksInsteadOfShowing() {
        let eyes = ScheduleItem(id: "e", kind: "say", text: "Rest your eyes", days: everyDay,
                                start: "16:00", end: "17:00", everyMinutes: 20)
        // 16:00, 16:20, 16:40, 17:00
        XCTAssertEqual(due([eyes], at(2026, 10, 31, 15, 0), at(2026, 10, 31, 18, 0)),
                       Array(repeating: ScheduleAction.say("Rest your eyes"), count: 4))
    }

    func testReminderWindowSpanningMidnightBelongsToItsStartDay() {
        let r = ScheduleItem(id: "r", kind: "message", text: "Bed", days: [5],   // Friday
                             start: "23:00", end: "01:00", everyMinutes: 30)
        // Fri 23:00, 23:30, Sat 00:00, 00:30, 01:00
        XCTAssertEqual(due([r], at(2026, 10, 30, 22, 0), at(2026, 10, 31, 3, 0)).count, 5)
        XCTAssertEqual(due([r], at(2026, 10, 30, 23, 45), at(2026, 10, 31, 0, 15)).count, 1)   // 00:00
        XCTAssertEqual(due([r], at(2026, 10, 31, 1, 0), at(2026, 10, 31, 3, 0)).count, 0)      // after 01:00
        XCTAssertEqual(due([r], at(2026, 10, 31, 22, 0), at(2026, 11, 1, 3, 0)).count, 0)      // Saturday night
    }

    func testMessageWithoutEndFiresOnce() {
        // No end means no window, so everyMinutes has nothing to repeat inside.
        let m = ScheduleItem(id: "m", kind: "message", text: "Dinner", days: [6],
                             start: "19:30", end: nil, everyMinutes: 10)
        XCTAssertEqual(due([m], at(2026, 10, 31, 0, 0), at(2026, 10, 31, 23, 59)), [.message("Dinner")])
        // An end equal to the start is also no window.
        let same = ScheduleItem(id: "s", kind: "say", text: "Now", days: [6],
                                start: "19:30", end: "19:30", everyMinutes: 10)
        XCTAssertEqual(due([same], at(2026, 10, 31, 0, 0), at(2026, 10, 31, 23, 59)), [.say("Now")])
    }

    func testLockWithoutEndOnlyLocks() {
        let items = [lockItem(end: nil)]
        XCTAssertEqual(due(items, at(2026, 10, 31, 0, 0), at(2026, 11, 1, 23, 0)).count, 2)   // two locks, no unlock
        XCTAssertFalse(due(items, at(2026, 10, 31, 0, 0), at(2026, 11, 1, 23, 0)).contains(.unlock(id: "bed")))
    }

    func testMidnightSpanningLockWindow() {
        let friday = lockItem(id: "fri", days: [5], start: "22:00", end: "06:00", text: "Sleep")
        // Lock Fri 22:00, unlock Sat 06:00 even though Saturday is not in `days`.
        XCTAssertEqual(due([friday], at(2026, 10, 30, 21, 0), at(2026, 10, 31, 7, 0)),
                       [.lock(text: "Sleep", id: "fri"), .unlock(id: "fri")])
        // The tick that straddles midnight has nothing to do.
        XCTAssertEqual(due([friday], at(2026, 10, 30, 23, 59, 50), at(2026, 10, 31, 0, 0, 10)), [])
        // The unlock still fires on its own tick, on Saturday.
        XCTAssertEqual(due([friday], at(2026, 10, 31, 5, 59, 50), at(2026, 10, 31, 6, 0, 10)),
                       [.unlock(id: "fri")])
        // Saturday night starts no window; Thursday night's would end on a Friday that has none.
        XCTAssertEqual(due([friday], at(2026, 10, 31, 21, 0), at(2026, 11, 1, 7, 0)), [])
        XCTAssertEqual(due([friday], at(2026, 10, 29, 21, 0), at(2026, 10, 30, 7, 0)), [])
    }

    func testNoDoubleFireAcrossTicks() {
        let items = [
            lockItem(),
            ScheduleItem(id: "w", kind: "message", text: "Water", days: everyDay,
                         start: "18:00", end: "19:00", everyMinutes: 15),
            ScheduleItem(id: "s", kind: "say", text: "Lunch", days: everyDay, start: "12:00"),
        ]
        let begin = at(2026, 10, 31, 0, 0), finish = at(2026, 11, 1, 0, 0)
        let expected: [ScheduleAction] =
            [.unlock(id: "bed"), .say("Lunch")]                       // 07:00, 12:00
            + Array(repeating: .message("Water"), count: 5)           // 18:00 18:15 18:30 18:45 19:00
            + [.lock(text: "Спати", id: "bed")]                       // 21:00
        XCTAssertEqual(due(items, begin, finish), expected)
        // Walking the same day tick by tick fires each action once, however the ticks are spaced.
        for stride in [30.0, 29.7, 61.0, 900.0, 1800.0] {
            var got: [ScheduleAction] = []
            var last = begin
            while last < finish {
                let now = min(last.addingTimeInterval(stride), finish)
                got += due(items, last, now)
                last = now
            }
            XCTAssertEqual(got, expected, "tick every \(stride) s")
        }
    }

    func testTouchingWindowsUnlockBeforeLock() {
        let a = lockItem(id: "a", start: "20:00", end: "21:00", text: "A")
        let b = lockItem(id: "b", start: "21:00", end: "22:00", text: "B")
        // Same instant, items listed the other way round: the unlock still comes first.
        XCTAssertEqual(due([b, a], at(2026, 10, 31, 20, 59, 59), at(2026, 10, 31, 21, 0, 1)),
                       [.unlock(id: "a"), .lock(text: "B", id: "b")])
    }

    func testMalformedItemsAreIgnored() {
        let junk = [
            lockItem(id: "1", start: "25:00", end: "07:00"),
            lockItem(id: "2", start: "21:60", end: "07:00"),
            lockItem(id: "3", start: "nine", end: nil),
            lockItem(id: "4", start: "", end: nil),
            lockItem(id: "5", days: [], start: "21:00", end: nil),
            lockItem(id: "6", days: [0, 8, -1], start: "12:00", end: nil),
            ScheduleItem(id: "7", kind: "dance", text: "x", days: everyDay, start: "12:00"),
            ScheduleItem(id: "8", kind: "message", text: "x", days: everyDay, start: "12:00", end: "13:00", everyMinutes: 0),
        ]
        let got = due(junk, at(2026, 10, 31, 0, 0), at(2026, 11, 1, 0, 0))
        // Only item 8 fires, once: a zero interval means no repeat.
        XCTAssertEqual(got, [.message("x")])
        // A bad `end` still locks; it just never unlocks.
        XCTAssertEqual(due([lockItem(end: "later")], at(2026, 10, 31, 20, 0), at(2026, 11, 1, 12, 0)),
                       [.lock(text: "Спати", id: "bed")])
    }

    func testClockMinutesParsing() {
        XCTAssertEqual(scheduleMinutes("00:00"), 0)
        XCTAssertEqual(scheduleMinutes("7:05"), 7 * 60 + 5)
        XCTAssertEqual(scheduleMinutes("23:59"), 23 * 60 + 59)
        for bad in ["24:00", "12:60", "12", "12:5:0", "ab:cd", "-1:00", "+1:00", "123:00", "1:234", ":", ""] {
            XCTAssertNil(scheduleMinutes(bad), bad)
        }
    }

    func testNowNotAfterLastReturnsNothing() {
        let items = [lockItem()]
        XCTAssertEqual(due(items, at(2026, 10, 31, 22, 0), at(2026, 10, 31, 21, 0)), [])   // clock stepped back
        XCTAssertEqual(due(items, at(2026, 10, 31, 21, 0), at(2026, 10, 31, 21, 0)), [])
        XCTAssertEqual(due([], at(2026, 10, 31, 0, 0), at(2026, 11, 1, 0, 0)), [])
    }

    func testHugeGapLooksBackAtMostAWeek() {
        let daily = [lockItem(start: "21:00", end: nil)]
        let now = at(2026, 10, 31, 12, 0)
        // Oct 24 ... Oct 30 at 21:00 is 7 locks, not one per day since 1970.
        XCTAssertEqual(due(daily, Date(timeIntervalSince1970: 0), now).count, 7)
    }

    func testDaylightSavingChangeKeepsTheWallClock() {
        // Sun 2026-10-25 is 25 hours long in Madrid.
        let daily = [lockItem(id: "d", start: "21:00", end: "07:00")]
        let locks = due(daily, at(2026, 10, 24, 0, 0), at(2026, 10, 27, 0, 0)).filter {
            if case .lock = $0 { return true } else { return false }
        }
        XCTAssertEqual(locks.count, 3)   // Sat, Sun, Mon at 21:00
        // The unlock that ends Saturday's window is at local 07:00 on the long Sunday.
        XCTAssertEqual(due(daily, at(2026, 10, 25, 6, 59), at(2026, 10, 25, 7, 0)), [.unlock(id: "d")])
        XCTAssertEqual(due(daily, at(2026, 10, 25, 7, 0), at(2026, 10, 25, 7, 1)), [])
    }
}

final class ScheduleOpenLocksTests: XCTestCase {
    private func open(_ items: [ScheduleItem], _ now: Date) -> [ScheduleAction] {
        scheduleOpenLocks(items, at: now, calendar: madrid)
    }

    func testWindowIsOpenBetweenStartAndEnd() {
        let bed = ScheduleAction.lock(text: "Спати", id: "bed")
        let items = [lockItem()]
        XCTAssertEqual(open(items, at(2026, 10, 31, 20, 59, 59)), [])          // not yet
        XCTAssertEqual(open(items, at(2026, 10, 31, 21, 0)), [bed])            // the start itself is inside
        XCTAssertEqual(open(items, at(2026, 10, 31, 23, 30)), [bed])           // same evening
        XCTAssertEqual(open(items, at(2026, 11, 1, 3, 0)), [bed])              // after midnight: began yesterday
        XCTAssertEqual(open(items, at(2026, 11, 1, 6, 59, 59)), [bed])
        XCTAssertEqual(open(items, at(2026, 11, 1, 7, 0)), [])                 // the end itself is outside
        XCTAssertEqual(open(items, at(2026, 11, 1, 12, 0)), [])
    }

    func testDaysNameTheStartDay() {
        let friday = lockItem(id: "fri", days: [5], start: "22:00", end: "06:00", text: "Sleep")
        XCTAssertEqual(open([friday], at(2026, 10, 31, 3, 0)), [.lock(text: "Sleep", id: "fri")])   // Sat 03:00
        XCTAssertEqual(open([friday], at(2026, 11, 1, 3, 0)), [])                                   // Sun 03:00
        XCTAssertEqual(open([friday], at(2026, 10, 30, 3, 0)), [])                                  // Fri 03:00 (Thursday's night)
        XCTAssertEqual(open([friday], at(2026, 10, 30, 23, 0)), [.lock(text: "Sleep", id: "fri")])  // Fri 23:00
    }

    func testOnlyLocksWithAnEndHaveAWindow() {
        let items = [
            lockItem(id: "no-end", end: nil),
            lockItem(id: "bad-end", end: "later"),
            lockItem(id: "same", start: "21:00", end: "21:00"),
            ScheduleItem(id: "msg", kind: "message", text: "x", days: everyDay, start: "21:00", end: "23:00"),
            lockItem(id: "ok", end: "23:00", text: "ok"),
        ]
        XCTAssertEqual(open(items, at(2026, 10, 31, 22, 0)), [.lock(text: "ok", id: "ok")])
    }

    func testTwoOpenWindowsAreBothListedOnce() {
        let items = [lockItem(id: "a", start: "20:00", end: "23:00", text: "A"),
                     lockItem(id: "b", start: "21:00", end: "22:00", text: "B")]
        XCTAssertEqual(open(items, at(2026, 10, 31, 21, 30)),
                       [.lock(text: "A", id: "a"), .lock(text: "B", id: "b")])
        XCTAssertEqual(open(items, at(2026, 10, 31, 22, 30)), [.lock(text: "A", id: "a")])
    }

    func testAgreesWithTheEdgeEngine() {
        // Walking a week minute by minute, an item is "open" exactly while its last edge was a lock.
        let items = [lockItem(id: "n", days: [1, 2, 3, 4, 5], start: "21:30", end: "06:45"),
                     lockItem(id: "w", days: [6, 7], start: "23:00", end: "08:00")]
        let begin = at(2026, 10, 26, 0, 0), finish = at(2026, 11, 2, 0, 0)
        var locked = Set<String>()
        var last = begin.addingTimeInterval(-24 * 3600)   // a day of history so windows already open at `begin` are known
        for step in 0...((7 * 24 * 60)) {
            let now = begin.addingTimeInterval(Double(step) * 60)
            for action in due(items, last, now) {
                if case .lock(_, let id) = action { locked.insert(id) }
                if case .unlock(let id) = action { locked.remove(id) }
            }
            last = now
            let ids = Set(open(items, now).compactMap { action -> String? in
                if case .lock(_, let id) = action { return id } else { return nil }
            })
            XCTAssertEqual(ids, locked, "at \(now)")
            if now >= finish { break }
        }
    }
}

final class PowerParserTests: XCTestCase {
    private func batt(_ line: String, source: String = "AC Power") -> String {
        "Now drawing from '\(source)'\n -InternalBattery-0 (id=22151267)\t\(line)\n"
    }

    func testChargedOnAC() {
        XCTAssertEqual(parsePmsetBattery(batt("100%; charged; 0:00 remaining present: true")),
                       BatteryReading(percent: 100, charging: false))
    }
    func testCharging() {
        XCTAssertEqual(parsePmsetBattery(batt("78%; charging; 1:05 remaining present: true")),
                       BatteryReading(percent: 78, charging: true))
        XCTAssertEqual(parsePmsetBattery(batt("43%; charging; (no estimate) present: true")),
                       BatteryReading(percent: 43, charging: true))
    }
    func testFinishingChargeCountsAsCharging() {
        XCTAssertEqual(parsePmsetBattery(batt("99%; finishing charge; 0:08 remaining present: true")),
                       BatteryReading(percent: 99, charging: true))
    }
    func testDischargingIsNotCharging() {
        // "discharging" contains the word "charging".
        XCTAssertEqual(parsePmsetBattery(batt("64%; discharging; 3:21 remaining present: true", source: "Battery Power")),
                       BatteryReading(percent: 64, charging: false))
        XCTAssertEqual(parsePmsetBattery(batt("64%; discharging; (no estimate) present: true", source: "Battery Power")),
                       BatteryReading(percent: 64, charging: false))
    }
    func testPluggedInButHeldBackIsNotCharging() {
        // "not charging" contains the word "charging" too.
        XCTAssertEqual(parsePmsetBattery(batt("80%; AC attached; not charging present: true")),
                       BatteryReading(percent: 80, charging: false))
    }
    func testSingleDigitAndZeroPercent() {
        XCTAssertEqual(parsePmsetBattery(batt("5%; discharging; 0:20 remaining present: true"))?.percent, 5)
        XCTAssertEqual(parsePmsetBattery(batt("0%; discharging; 0:00 remaining present: true"))?.percent, 0)
    }
    func testMacWithoutBatteryHasNoReading() {
        XCTAssertNil(parsePmsetBattery("Now drawing from 'AC Power'\n"))
        XCTAssertNil(parsePmsetBattery(""))
        XCTAssertNil(parsePmsetBattery("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t; charged;\n"))
    }
    func testWindowsLineEndingsAndCase() {
        XCTAssertEqual(parsePmsetBattery("x\r\n -InternalBattery-0 (id=1)\t55%; Charging; 1:00 remaining\r\n"),
                       BatteryReading(percent: 55, charging: true))
    }

    func testIdleFromSmallIoregOutput() {
        let out = """
        +-o IOHIDSystem  <class IOHIDSystem, id 0x100000b1c, registered, matched, active, busy 0 (297 ms), retain 17>
            {
              "IOClass" = "IOHIDSystem"
              "HIDIdleTime" = 527984646958
              "HIDScrollCountIgnoreMomentumScrolls" = Yes
            }
        """
        XCTAssertEqual(parseHIDIdleSeconds(out), 527)
    }
    func testIdleFromFullIoregTree() {
        XCTAssertEqual(parseHIDIdleSeconds("    | | |   \"HIDIdleTime\" = 514024154541\n"), 514)
    }
    func testIdleRoundsDownAndAcceptsZero() {
        XCTAssertEqual(parseHIDIdleSeconds("\"HIDIdleTime\" = 0"), 0)
        XCTAssertEqual(parseHIDIdleSeconds("\"HIDIdleTime\" = 999999999"), 0)
        XCTAssertEqual(parseHIDIdleSeconds("\"HIDIdleTime\" = 1999999999"), 1)
        XCTAssertEqual(parseHIDIdleSeconds("\"HIDIdleTime\"=3000000000\n"), 3)
    }
    func testIdleMissingOrMalformedIsNil() {
        XCTAssertNil(parseHIDIdleSeconds(""))
        XCTAssertNil(parseHIDIdleSeconds("\"IOClass\" = \"IOHIDSystem\"\n"))
        XCTAssertNil(parseHIDIdleSeconds("\"HIDIdleTime\" = abc"))
        XCTAssertNil(parseHIDIdleSeconds("\"HIDIdleTime\" 12"))
        XCTAssertNil(parseHIDIdleSeconds("\"HIDIdleTime\" = 99999999999999999999999"))
    }
}
