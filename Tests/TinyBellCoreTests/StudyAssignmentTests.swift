import Foundation
import XCTest
@testable import TinyBellCore

final class StudyAssignmentTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tinybell-study-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func sample(id: String = "lesson-1", gate: Bool = true,
                        requiresWritten: Bool = false, requiresReview: Bool = false,
                        questions: [StudyQuestion]? = nil, minimumCorrect: Int = 1) -> StudyAssignmentSpec {
        StudyAssignmentSpec(id: id, title: "Fractions", body: "Read the example and answer the question.",
                            recipient: .parent1, requiresWritten: requiresWritten,
                            requiresReview: requiresReview, gateEntertainment: gate,
                            questions: questions ?? [StudyQuestion(id: "q1", text: "One half is?",
                                                                  options: ["1/2", "1/3"], correctIndex: 0)],
                            minimumCorrect: minimumCorrect)
    }

    func testFreshStoreAndMonotonicRevisionAcrossSetClearAndSet() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))

        XCTAssertNil(store.childView())
        XCTAssertEqual(store.parentView().revision, 0)
        XCTAssertNil(store.parentView().assignment)
        XCTAssertFalse(store.parentView().blocksEntertainment)

        try store.set(sample(), expectedRevision: 0, at: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(store.childView()?.revision, 1)
        XCTAssertEqual(store.childView()?.phase, .reading)
        XCTAssertTrue(store.parentView().blocksEntertainment)
        try store.clear(id: "lesson-1", revision: 1, at: Date(timeIntervalSince1970: 11))
        XCTAssertNil(store.childView())
        XCTAssertEqual(store.parentView().revision, 2)

        try store.set(sample(id: "lesson-2"), expectedRevision: 2, at: Date(timeIntervalSince1970: 12))
        XCTAssertEqual(store.childView()?.revision, 3)
        XCTAssertEqual(store.childView()?.id, "lesson-2")
    }

    func testChildQuestionPayloadDoesNotEncodeAnswerKeys() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))
        try store.set(sample(), expectedRevision: 0)

        let view = try XCTUnwrap(store.childView())
        XCTAssertEqual(view.questions, [StudyQuestionView(id: "q1", text: "One half is?", options: ["1/2", "1/3"])])
        let encoded = String(decoding: try JSONEncoder().encode(view), as: UTF8.self)
        XCTAssertFalse(encoded.contains("correctIndex"))
        XCTAssertFalse(encoded.contains("correctAnswer"))
        XCTAssertEqual(view.questions[0].options, ["1/2", "1/3"])
    }

    func testQuizScoreRetryThenCompletionAndDoubleAttemptIsStale() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))
        try store.set(sample(minimumCorrect: 1), expectedRevision: 0)
        let first = try XCTUnwrap(store.childView())

        try store.submit(id: first.id, revision: first.revision, written: "", selections: [1],
                         at: Date(timeIntervalSince1970: 100))
        let retry = try XCTUnwrap(store.childView())
        XCTAssertEqual(retry.phase, .retry)
        XCTAssertEqual(retry.attemptCount, 1)
        XCTAssertEqual(retry.lastScore, 0)
        XCTAssertEqual(retry.lastWritten, nil)
        XCTAssertNotNil(retry.feedback)
        XCTAssertEqual(store.parentView().attempts.first?.number, 1)
        XCTAssertEqual(store.parentView().attempts.first?.selections, [1])
        XCTAssertTrue(store.parentView().blocksEntertainment)

        XCTAssertThrowsError(try store.submit(id: first.id, revision: first.revision, written: "",
                                              selections: [0], at: Date(timeIntervalSince1970: 101))) {
            XCTAssertEqual($0 as? StudyAssignmentError, .staleRevision)
        }
        try store.submit(id: retry.id, revision: retry.revision, written: "", selections: [0],
                         at: Date(timeIntervalSince1970: 102))
        let completed = try XCTUnwrap(store.childView())
        XCTAssertEqual(completed.phase, .complete)
        XCTAssertEqual(completed.attemptCount, 2)
        XCTAssertEqual(completed.lastScore, 1)
        XCTAssertFalse(store.parentView().blocksEntertainment)
        XCTAssertEqual(store.parentView().attempts.map(\.score), [0, 1])
        XCTAssertThrowsError(try store.submit(id: completed.id, revision: completed.revision, written: "",
                                              selections: [0], at: Date(timeIntervalSince1970: 103))) {
            XCTAssertEqual($0 as? StudyAssignmentError, .attemptNotAllowed)
        }
    }

    func testParentCanConfirmPreviouslyCompletedWorkWithoutAnAttempt() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("study.json")
        let store = try StudyAssignmentStore(file: file)
        try store.set(sample(requiresWritten: true, requiresReview: true), expectedRevision: 0)
        let view = store.parentView()
        let id = try XCTUnwrap(view.assignment?.id)
        XCTAssertEqual(view.canConfirmOutsideApp, true)
        XCTAssertThrowsError(try store.review(id: id, revision: view.revision, approve: true, feedback: ""))
        XCTAssertThrowsError(try store.review(id: id, revision: 0, approve: true, feedback: "", completedOutsideApp: true))
        let verified = Date(timeIntervalSince1970: 500)
        try store.review(id: id, revision: view.revision, approve: true, feedback: "",
                         completedOutsideApp: true, at: verified)
        let restored = try StudyAssignmentStore(file: file).parentView()
        XCTAssertEqual(restored.phase, .complete)
        XCTAssertTrue(restored.attempts.isEmpty)
        XCTAssertEqual(restored.confirmedOutsideAppAt, 500)
        XCTAssertFalse(restored.blocksEntertainment)
    }

    func testManualWrittenReviewRequiredAndRejectedReviewCanRetry() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))
        try store.set(sample(requiresWritten: true, requiresReview: true, minimumCorrect: 1), expectedRevision: 0)
        let reading = try XCTUnwrap(store.childView())
        XCTAssertTrue(store.parentView().blocksEntertainment)

        XCTAssertThrowsError(try store.submit(id: reading.id, revision: reading.revision,
                                              written: "  ", selections: [0], at: Date(timeIntervalSince1970: 200)))
        XCTAssertEqual(store.childView()?.revision, reading.revision)
        XCTAssertEqual(store.parentView().attempts.count, 0)

        try store.submit(id: reading.id, revision: reading.revision, written: "I understand one half.",
                         selections: [0], at: Date(timeIntervalSince1970: 201))
        let pendingReview = try XCTUnwrap(store.childView())
        XCTAssertEqual(pendingReview.phase, .awaitingReview)
        XCTAssertEqual(pendingReview.lastWritten, "I understand one half.")
        XCTAssertTrue(store.parentView().blocksEntertainment)
        XCTAssertThrowsError(try store.review(id: pendingReview.id, revision: reading.revision,
                                              approve: true, feedback: "", at: Date(timeIntervalSince1970: 202))) {
            XCTAssertEqual($0 as? StudyAssignmentError, .staleRevision)
        }

        try store.review(id: pendingReview.id, revision: pendingReview.revision, approve: false,
                         feedback: "Add one example.", at: Date(timeIntervalSince1970: 203))
        let retry = try XCTUnwrap(store.childView())
        XCTAssertEqual(retry.phase, .retry)
        XCTAssertEqual(retry.feedback, "Add one example.")
        XCTAssertEqual(retry.attemptCount, 1)
        XCTAssertThrowsError(try store.review(id: retry.id, revision: retry.revision, approve: true,
                                              feedback: "", at: Date(timeIntervalSince1970: 204))) {
            XCTAssertEqual($0 as? StudyAssignmentError, .reviewNotReady)
        }

        try store.submit(id: retry.id, revision: retry.revision, written: "Another explanation.",
                         selections: [0], at: Date(timeIntervalSince1970: 205))
        let secondReview = try XCTUnwrap(store.childView())
        try store.review(id: secondReview.id, revision: secondReview.revision, approve: true,
                         feedback: "Looks good.", at: Date(timeIntervalSince1970: 206))
        XCTAssertEqual(store.childView()?.phase, .complete)
        XCTAssertEqual(store.parentView().feedback, "Looks good.")
        XCTAssertFalse(store.parentView().blocksEntertainment)
        XCTAssertEqual(store.parentView().attempts.map(\.number), [1, 2])
    }

    func testGateDependsOnPendingAndAssignmentFlagNotReviewStatusAlone() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))
        try store.set(sample(gate: false, requiresReview: true), expectedRevision: 0)
        XCTAssertFalse(store.parentView().blocksEntertainment)
        let child = try XCTUnwrap(store.childView())
        try store.submit(id: child.id, revision: child.revision, written: "", selections: [0],
                         at: Date(timeIntervalSince1970: 300))
        XCTAssertEqual(store.childView()?.phase, .awaitingReview)
        XCTAssertFalse(store.parentView().blocksEntertainment)
    }

    func testReadOnlyAssignmentCanRequireManualReviewWithoutWrittenAnswer() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))
        let spec = sample(requiresWritten: false, requiresReview: true, questions: [], minimumCorrect: 0)
        try store.set(spec, expectedRevision: 0)
        let child = try XCTUnwrap(store.childView())
        XCTAssertTrue(child.questions.isEmpty)
        try store.submit(id: child.id, revision: child.revision, written: "", selections: [],
                         at: Date(timeIntervalSince1970: 400))
        XCTAssertEqual(store.childView()?.phase, .awaitingReview)
        XCTAssertEqual(store.parentView().attempts.first?.score, 0)
    }

    func testStaleIDsAndInvalidChoicesDoNotMutateTheStore() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))
        try store.set(sample(), expectedRevision: 0)

        XCTAssertThrowsError(try store.submit(id: "other", revision: 1, written: "", selections: [0])) {
            XCTAssertEqual($0 as? StudyAssignmentError, .wrongAssignment)
        }
        XCTAssertThrowsError(try store.set(sample(id: "replacement"), expectedRevision: 0)) {
            XCTAssertEqual($0 as? StudyAssignmentError, .staleRevision)
        }
        XCTAssertThrowsError(try store.submit(id: "lesson-1", revision: 1, written: "", selections: [2]))
        XCTAssertEqual(store.childView()?.revision, 1)
        XCTAssertEqual(store.childView()?.attemptCount, 0)
        XCTAssertEqual(store.parentView().attempts.count, 0)
        XCTAssertThrowsError(try store.review(id: "lesson-1", revision: 1, approve: true, feedback: "")) {
            XCTAssertEqual($0 as? StudyAssignmentError, .reviewNotReady)
        }
        XCTAssertThrowsError(try store.clear(id: "other", revision: 1)) {
            XCTAssertEqual($0 as? StudyAssignmentError, .wrongAssignment)
        }
        XCTAssertThrowsError(try store.clear(id: "lesson-1", revision: 0)) {
            XCTAssertEqual($0 as? StudyAssignmentError, .staleRevision)
        }
        XCTAssertEqual(store.parentView().revision, 1)
    }

    func testValidationRejectsInvalidTextOptionsThresholdAndUnreviewedWrittenWork() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))

        XCTAssertThrowsError(try store.set(sample(id: " "), expectedRevision: 0))
        XCTAssertThrowsError(try store.set(sample(questions: [StudyQuestion(id: "q", text: "?",
                                                                             options: ["same", "same"], correctIndex: 0)]),
                                               expectedRevision: 0))
        XCTAssertThrowsError(try store.set(sample(minimumCorrect: 2), expectedRevision: 0))
        XCTAssertThrowsError(try store.set(sample(minimumCorrect: 0), expectedRevision: 0))
        XCTAssertThrowsError(try store.set(sample(requiresWritten: true, requiresReview: false), expectedRevision: 0))
        XCTAssertThrowsError(try store.set(sample(questions: [], minimumCorrect: 0), expectedRevision: 0))
        XCTAssertThrowsError(try store.set(sample(questions: [StudyQuestion(id: "q", text: "bad\u{0} text",
                                                                             options: ["a", "b"], correctIndex: 0)]),
                                               expectedRevision: 0))
        XCTAssertThrowsError(try store.set(sample(requiresReview: true, questions: [], minimumCorrect: 0)
                                               .withBody(String(repeating: "x", count: 13_000)), expectedRevision: 0))
        XCTAssertEqual(store.parentView().revision, 0)
        XCTAssertNil(store.childView())
    }

    func testDurableReloadUsesPrivateFileAndPreservesCurrentState() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("study.json")
        let store = try StudyAssignmentStore(file: path)
        try store.set(sample(requiresReview: true), expectedRevision: 0, at: Date(timeIntervalSince1970: 500))
        try store.submit(id: "lesson-1", revision: 1, written: "", selections: [0],
                         at: Date(timeIntervalSince1970: 501))

        let permissions = try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let loaded = try StudyAssignmentStore(file: path)
        XCTAssertEqual(loaded.parentView(), store.parentView())
        XCTAssertEqual(loaded.childView(), store.childView())
        XCTAssertEqual(loaded.childView()?.phase, .awaitingReview)
    }

    func testAttemptCountSurvivesHistoryAndPayloadTrimming() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("study.json")
        let store = try StudyAssignmentStore(file: path)
        try store.set(sample(requiresWritten: true, requiresReview: true, minimumCorrect: 1), expectedRevision: 0)
        let maximumWritten = String(repeating: "w", count: 4_000)

        for number in 1...24 {
            let current = try XCTUnwrap(store.childView())
            try store.submit(id: current.id, revision: current.revision, written: maximumWritten,
                             selections: [1], at: Date(timeIntervalSince1970: Double(600 + number)))
        }

        let child = try XCTUnwrap(store.childView())
        let parent = store.parentView()
        XCTAssertEqual(child.attemptCount, 24)
        XCTAssertLessThan(parent.attempts.count, 24)
        XCTAssertLessThanOrEqual(parent.attempts.count, 20)
        XCTAssertEqual(parent.attempts.last?.number, 24)
        XCTAssertEqual(parent.attempts.first?.number, 25 - parent.attempts.count)
        XCTAssertLessThanOrEqual(try Data(contentsOf: path).count, 28 * 1024)
    }

    func testEncodedAssignmentPayloadIsBounded() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try StudyAssignmentStore(file: directory.appendingPathComponent("study.json"))
        let options = (0..<6).map { "option-\($0)-" + String(repeating: "x", count: 500) }
        let questions = (0..<12).map {
            StudyQuestion(id: "q\($0)", text: "Question \($0)", options: options, correctIndex: 0)
        }

        XCTAssertThrowsError(try store.set(sample(questions: questions, minimumCorrect: 1), expectedRevision: 0))
        XCTAssertEqual(store.parentView().revision, 0)
        XCTAssertNil(store.childView())
    }

    func testCorruptArchiveIsNotOverwritten() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("study.json")
        let bad = Data("{ broken study archive".utf8)
        try bad.write(to: path)

        XCTAssertThrowsError(try StudyAssignmentStore(file: path)) {
            XCTAssertEqual($0 as? StudyAssignmentError, .invalidArchive)
        }
        XCTAssertEqual(try Data(contentsOf: path), bad)
    }

    func testFailedFirstWriteLeavesNoAssignmentAndNoFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let blocker = directory.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: blocker)
        let path = blocker.appendingPathComponent("study.json")
        let store = try StudyAssignmentStore(file: path)

        XCTAssertThrowsError(try store.set(sample(), expectedRevision: 0))
        XCTAssertNil(store.childView())
        XCTAssertEqual(store.parentView().revision, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
}

private extension StudyAssignmentSpec {
    func withBody(_ body: String) -> StudyAssignmentSpec {
        StudyAssignmentSpec(id: id, title: title, body: body, recipient: recipient,
                            requiresWritten: requiresWritten, requiresReview: requiresReview,
                            gateEntertainment: gateEntertainment, questions: questions,
                            minimumCorrect: minimumCorrect)
    }
}
