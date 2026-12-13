import XCTest
@testable import TinyBellCore

final class StudyRelayTests: XCTestCase {
    func testStudyIsPrivateEvenInLegacyNoKeyMode() {
        func decide(_ path: String, _ method: String, token: String? = nil) -> RelayRules.APIDecision {
            var headers = ["content-length": "0"]
            if let token = token { headers["x-tinybell-token"] = token }
            return RelayRules.apiDecision(.init(method: method, target: path, version: "HTTP/1.1", headers: headers),
                                          relayToken: "fixture-parent-token", daemonConfigured: true, noKey: true)
        }
        XCTAssertEqual(decide("/api/assignment", "GET"), .reject(status: 403, error: "forbidden"))
        XCTAssertEqual(decide("/api/assignment/cmd", "POST"), .reject(status: 403, error: "forbidden"))
        XCTAssertEqual(decide("/api/assignment", "GET", token: "fixture-parent-token"), .forward(.study, bodyLength: 0))
        XCTAssertEqual(decide("/api/assignment/cmd", "POST", token: "fixture-parent-token"), .forward(.studyCommand, bodyLength: 0))
    }

    func testStudyCommandsAreNotLegacyControlsAndOnlyChildMaySubmit() throws {
        let submit = Command.studySubmit(id: "fixture", revision: 1, written: "Answer", selections: [0])
        let review = Command.studyReview(id: "fixture", revision: 2, approve: true, feedback: "Good")
        let clear = Command.studyClear(id: "fixture", revision: 3)
        XCTAssertTrue(allowsUnprivileged(submit))
        XCTAssertFalse(allowsUnprivileged(review)); XCTAssertFalse(allowsUnprivileged(clear))
        for command in [submit, review, clear] {
            XCTAssertEqual(RelayRules.apiPayloadDecision(route: .command, body: Array(try command.encode())), .reject(status: 403, error: "private-route-required"))
        }
        XCTAssertEqual(RelayRules.apiPayloadDecision(route: .studyCommand, body: Array(try review.encode())), .accept)
        XCTAssertEqual(RelayRules.apiPayloadDecision(route: .studyCommand, body: Array(try clear.encode())), .accept)
        XCTAssertEqual(RelayRules.apiPayloadDecision(route: .studyCommand, body: Array(try submit.encode())), .reject(status: 400, error: "parent-assignment-command-required"))
    }

    func testLegacySnapshotDoesNotExposeAssignmentOrAnswers() throws {
        let data = Array(#"{"online":true,"study":{"lastWritten":"fixture"},"studyError":"fixture","assignment":{"correctIndex":0}}"#.utf8)
        let answer = RelayRules.apiAnswer(route: .state, upstreamStatus: 200, body: data)
        let result = try JSONSerialization.jsonObject(with: Data(answer.body)) as? [String: Any]
        XCTAssertNil(result?["study"]); XCTAssertNil(result?["studyError"]); XCTAssertNil(result?["assignment"])
        XCTAssertEqual(result?["online"] as? Bool, true)
        XCTAssertEqual(RelayRules.apiAnswer(route: .study, upstreamStatus: 200, body: data).body, data)
    }

    func testEntertainmentHoldsAreIndependent() {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let t = calendar.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 4))!
        let ready = RoutineBook(plan: .starter).snapshot(at: t, calendar: calendar)
        XCTAssertTrue(ready.ready)
        XCTAssertEqual(RoutineAccessStatus(snapshot: ready, manualLocked: false, studyBlocks: true, at: t).reason, "study")
        XCTAssertEqual(RoutineAccessStatus(snapshot: ready, manualLocked: true, studyBlocks: false, at: t).reason, "parent-lock")
        XCTAssertFalse(RoutineAccessStatus(snapshot: ready, manualLocked: false, studyAvailable: false, at: t).allowed)
        XCTAssertTrue(RoutineAccessStatus(snapshot: ready, manualLocked: false, studyBlocks: false, at: t).allowed)
    }

    func testTelegramNoticeIsDeduplicatedAndDoesNotContainPrivateAnswer() {
        var watch = RelayRules.StudyReviewWatch()
        let body = Array(#"{"assignment":{"revision":5,"assignment":{"id":"fixture-a","body":"PRIVATE BODY"},"phase":"awaitingReview","attempts":[{"written":"PRIVATE ANSWER"}]}}"#.utf8)
        let notice = watch.observe(body)
        XCTAssertEqual(notice?.kind, .studyReview)
        XCTAssertFalse(notice?.line.contains("PRIVATE") ?? true)
        XCTAssertNil(watch.observe(body))
        XCTAssertNotNil(watch.observe(Array(#"{"assignment":{"revision":7,"assignment":{"id":"fixture-a"},"phase":"awaitingReview"}}"#.utf8)))
    }
}
