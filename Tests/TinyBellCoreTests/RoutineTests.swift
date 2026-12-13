import XCTest
@testable import TinyBellCore

final class RoutineTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }
    private func day(_ number: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: number, hour: hour, minute: minute, second: second))!
    }
    func testDueSlotsAndWeekendExcludeSchoolTasks() {
        let book = RoutineBook(plan: .starter)
        XCTAssertEqual(book.snapshot(at: day(4, 6), calendar: calendar).requiredPending, 0)
        let morning = book.snapshot(at: day(4, 7), calendar: calendar)
        XCTAssertEqual(morning.requiredPending, 3)
        XCTAssertEqual(morning.current?.step.scene, .dogWater)
        let afternoon = book.snapshot(at: day(4, 16), calendar: calendar)
        XCTAssertEqual(afternoon.requiredPending, 9)
        let weekend = book.snapshot(at: day(5, 17), calendar: calendar)
        XCTAssertEqual(weekend.requiredPending, 6)
        XCTAssertFalse(weekend.sections.flatMap(\.steps).contains { $0.step.scene == .homework })
    }
    func testSequentialTimersMustFinishExplicitlyAndCannotReset() throws {
        var book = RoutineBook(plan: .starter)
        let t = day(4, 7), first = book.snapshot(at: t, calendar: calendar).current!
        XCTAssertThrowsError(try book.start(key: "afterschool-clothes", at: t, calendar: calendar))
        XCTAssertThrowsError(try book.finish(key: first.key, at: t, calendar: calendar))
        try book.start(key: first.key, at: t, calendar: calendar)
        let deadline = book.snapshot(at: t, calendar: calendar).active!.deadline
        try book.start(key: first.key, at: t.addingTimeInterval(10), calendar: calendar)
        XCTAssertEqual(book.snapshot(at: t, calendar: calendar).active?.deadline, deadline)
        XCTAssertThrowsError(try book.finish(key: first.key, at: t.addingTimeInterval(59), calendar: calendar))
        XCTAssertEqual(book.snapshot(at: t.addingTimeInterval(61), calendar: calendar).current?.key, first.key)
        try book.finish(key: first.key, at: t.addingTimeInterval(60), calendar: calendar)
        XCTAssertEqual(book.snapshot(at: t.addingTimeInterval(61), calendar: calendar).current?.step.scene, .dogFood)
        XCTAssertEqual(book.snapshot(at: t.addingTimeInterval(61), calendar: calendar).completedCount, 1)
    }
    func testMorningCompleteDoesNotPreventLaterSecondVisit() throws {
        var book = RoutineBook(plan: .starter)
        var t = day(4, 7)
        while let item = book.snapshot(at: t, calendar: calendar).current {
            try book.start(key: item.key, at: t, calendar: calendar)
            t = t.addingTimeInterval(Double(item.step.seconds))
            try book.finish(key: item.key, at: t, calendar: calendar)
        }
        XCTAssertTrue(book.snapshot(at: t, calendar: calendar).ready)
        XCTAssertFalse(book.snapshot(at: day(4, 16), calendar: calendar).ready)
        XCTAssertFalse(book.snapshot(at: day(5, 7), calendar: calendar).ready)
    }
    func testParentReleaseIsOnlyTodayAndReversible() throws {
        var book = RoutineBook(plan: .starter)
        let t = day(4, 16)
        book.releaseToday(true, at: t, calendar: calendar)
        XCTAssertTrue(book.snapshot(at: t, calendar: calendar).ready)
        XCTAssertFalse(book.snapshot(at: day(5, 17), calendar: calendar).ready)
        book.releaseToday(false, at: t, calendar: calendar)
        XCTAssertFalse(book.snapshot(at: t, calendar: calendar).ready)
    }
    func testPlanValidationAndRevisionPreserveCompletedSteps() throws {
        var book = RoutineBook(plan: .starter)
        let t = day(4, 7)
        let first = book.snapshot(at: t, calendar: calendar).current!
        try book.start(key: first.key, at: t, calendar: calendar)
        try book.finish(key: first.key, at: t.addingTimeInterval(60), calendar: calendar)
        var plan = book.plan
        plan.sessions[0].steps.append(plan.sessions[0].steps[0])
        XCTAssertThrowsError(try book.configure(plan, expectedRevision: 0, at: t, calendar: calendar))
        XCTAssertEqual(book.revision, 0)
        plan = book.plan
        plan.sessions[0].steps[1].seconds = 360
        try book.configure(plan, expectedRevision: 0, at: t, calendar: calendar)
        XCTAssertEqual(book.revision, 1)
        XCTAssertEqual(book.snapshot(at: t.addingTimeInterval(61), calendar: calendar).completedCount, 1)
        XCTAssertThrowsError(try book.configure(plan, expectedRevision: 0, at: t, calendar: calendar))
    }
    func testPersistedTimerAndCompletionAcrossStoreRecreation() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("routine.json"), t = day(4, 7)
        let firstStore = try RoutineStore(file: path)
        let key = firstStore.snapshot(at: t, calendar: calendar).current!.key
        try firstStore.start(key: key, at: t, calendar: calendar)
        let restart = try RoutineStore(file: path)
        XCTAssertEqual(restart.snapshot(at: t, calendar: calendar).active?.key, key)
        XCTAssertThrowsError(try restart.finish(key: key, at: t.addingTimeInterval(30), calendar: calendar))
        try restart.finish(key: key, at: t.addingTimeInterval(60), calendar: calendar)
        XCTAssertEqual(try RoutineStore(file: path).snapshot(at: t.addingTimeInterval(61), calendar: calendar).completedCount, 1)
    }
    func testDisabledPlanAndIndependentManualPolicy() throws {
        var book = RoutineBook(plan: .starter), plan = book.plan
        let t = day(4, 17)
        plan.enabled = false
        try book.configure(plan, expectedRevision: 0, at: t, calendar: calendar)
        let snapshot = book.snapshot(at: t, calendar: calendar)
        XCTAssertTrue(snapshot.ready)
        XCTAssertFalse(RoutineAccessStatus(snapshot: snapshot, manualLocked: true, at: t).allowed)
        XCTAssertTrue(RoutineAccessStatus(snapshot: snapshot, manualLocked: false, at: t).allowed)
        XCTAssertFalse(RoutineAccessStatus(snapshot: snapshot, manualLocked: false, screenAvailable: false, at: t).allowed)
    }
    func testChildCannotEditRoutineOrRelease() {
        XCTAssertTrue(allowsUnprivileged(.routineStart("morning-water")))
        XCTAssertTrue(allowsUnprivileged(.routineFinish("morning-water")))
        XCTAssertFalse(allowsUnprivileged(.routineConfigure(plan: .starter, expectedRevision: 0)))
        XCTAssertFalse(allowsUnprivileged(.routineReleaseToday(true)))
    }
}
