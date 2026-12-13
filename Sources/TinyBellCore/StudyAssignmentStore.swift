import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum StudyAssignmentError: Error, Equatable, LocalizedError {
    case staleRevision
    case wrongAssignment
    case assignmentNotFound
    case attemptNotAllowed
    case reviewNotReady
    case invalidAssignment(String)
    case invalidSubmission(String)
    case invalidArchive
    case unsupportedVersion
    case payloadTooLarge
    case revisionExhausted
    case storageFailure

    public var errorDescription: String? {
        switch self {
        case .staleRevision: return "The assignment changed. Refresh and try again."
        case .wrongAssignment: return "This action refers to a different assignment."
        case .assignmentNotFound: return "There is no active assignment."
        case .attemptNotAllowed: return "This assignment is not accepting an attempt right now."
        case .reviewNotReady: return "This assignment is not waiting for parent review."
        case .invalidAssignment(let reason): return reason
        case .invalidSubmission(let reason): return reason
        case .invalidArchive: return "The saved study assignment is invalid and was left untouched."
        case .unsupportedVersion: return "The saved study assignment format is not supported."
        case .payloadTooLarge: return "The study assignment data is too large to save safely."
        case .revisionExhausted: return "The study assignment revision limit was reached."
        case .storageFailure: return "The study assignment could not be saved."
        }
    }
}

private struct StudyAssignmentArchive: Codable, Equatable {
    static let currentVersion = 1

    var version: Int
    var revision: Int
    var assignment: StudyAssignmentSpec?
    var phase: StudyPhase?
    var attempts: [StudyAttempt]
    var attemptCount: Int
    var feedback: String?
    var changedAt: Double
    var confirmedOutsideAppAt: Double? = nil

    static var fresh: StudyAssignmentArchive {
        StudyAssignmentArchive(version: currentVersion, revision: 0, assignment: nil, phase: nil,
                               attempts: [], attemptCount: 0, feedback: nil, changedAt: 0)
    }

    func validationError() -> StudyAssignmentError? {
        guard version == Self.currentVersion else { return .unsupportedVersion }
        guard revision >= 0, revision < Int.max, attemptCount >= 0,
              attempts.count <= StudyAssignmentLimits.maxHistory,
              changedAt.isFinite, changedAt >= 0 else { return .invalidArchive }
        if let feedback,
           feedback.utf8.count > StudyAssignmentLimits.maxFeedbackBytes || containsForbiddenControl(feedback) {
            return .invalidArchive
        }

        if let confirmedOutsideAppAt {
            guard phase == .complete, confirmedOutsideAppAt.isFinite,
                  confirmedOutsideAppAt >= 0 else { return .invalidArchive }
        }
        guard let assignment else {
            guard phase == nil, attempts.isEmpty, attemptCount == 0, feedback == nil else { return .invalidArchive }
            return nil
        }
        guard assignment.validationError() == nil, let phase else { return .invalidArchive }
        guard attemptCount == 0 ? attempts.isEmpty : (!attempts.isEmpty && attempts.last?.number == attemptCount) else {
            return .invalidArchive
        }

        var previousNumber = 0
        for attempt in attempts {
            guard attempt.number > previousNumber, attempt.number <= attemptCount,
                  attempt.written.utf8.count <= StudyAssignmentLimits.maxWrittenBytes,
                  !containsForbiddenControl(attempt.written),
                  attempt.selections.count == assignment.questions.count,
                  attempt.selections.enumerated().allSatisfy({ index, choice in
                      assignment.questions[index].options.indices.contains(choice)
                  }),
                  attempt.score == score(attempt.selections, for: assignment),
                  attempt.submittedAt.isFinite, attempt.submittedAt >= 0,
                  !assignment.requiresWritten || !attempt.written.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .invalidArchive
            }
            previousNumber = attempt.number
        }
        if attempts.count > 1 {
            for pair in zip(attempts, attempts.dropFirst()) where pair.1.number != pair.0.number + 1 {
                return .invalidArchive
            }
        }

        switch phase {
        case .reading:
            guard attemptCount == 0 else { return .invalidArchive }
        case .retry:
            guard attemptCount > 0 else { return .invalidArchive }
        case .awaitingReview:
            guard assignment.requiresReview, let latest = attempts.last,
                  latest.score >= assignment.minimumCorrect else { return .invalidArchive }
        case .complete:
            if confirmedOutsideAppAt == nil {
                guard let latest = attempts.last, latest.score >= assignment.minimumCorrect else { return .invalidArchive }
            }
        }
        return nil
    }
}

/// Serialized, atomic store for one visible homework assignment. Mutations
/// publish only after the complete next state has been written successfully.
public final class StudyAssignmentStore {
    private let file: URL
    private let lock = NSLock()
    private var archive: StudyAssignmentArchive

    public init(file: URL) throws {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                let data = try Data(contentsOf: file)
                guard data.count <= StudyAssignmentLimits.maxPayloadBytes else { throw StudyAssignmentError.payloadTooLarge }
                let loaded = try JSONDecoder().decode(StudyAssignmentArchive.self, from: data)
                if let problem = loaded.validationError() { throw problem }
                archive = loaded
            } catch let error as StudyAssignmentError {
                throw error
            } catch {
                throw StudyAssignmentError.invalidArchive
            }
        } else {
            archive = .fresh
        }
    }

    public func childView() -> StudyChildView? {
        lock.lock(); defer { lock.unlock() }
        guard let assignment = archive.assignment, let phase = archive.phase else { return nil }
        let latest = archive.attempts.last
        return StudyChildView(id: assignment.id, title: assignment.title, body: assignment.body,
                              recipient: assignment.recipient, revision: archive.revision, phase: phase,
                              requiresWritten: assignment.requiresWritten,
                              requiresReview: assignment.requiresReview,
                              gateEntertainment: assignment.gateEntertainment,
                              questions: assignment.questions.map {
                                  StudyQuestionView(id: $0.id, text: $0.text, options: $0.options)
                              },
                              minimumCorrect: assignment.minimumCorrect,
                              attemptCount: archive.attemptCount, lastScore: latest?.score,
                              feedback: archive.feedback,
                              lastWritten: latest.map { $0.written.isEmpty ? nil : $0.written } ?? nil)
    }

    public func parentView() -> StudyParentView {
        lock.lock(); defer { lock.unlock() }
        var view = StudyParentView(revision: archive.revision, assignment: archive.assignment,
                                   phase: archive.phase, attempts: archive.attempts, feedback: archive.feedback)
        view.canConfirmOutsideApp = archive.phase == .reading || archive.phase == .retry
        view.confirmedOutsideAppAt = archive.confirmedOutsideAppAt
        return view
    }

    public func set(_ spec: StudyAssignmentSpec, expectedRevision: Int, at: Date = Date()) throws {
        guard let problem = spec.validationError() else {
            let timestamp = at.timeIntervalSince1970
            guard validTimestamp(timestamp) else { throw StudyAssignmentError.invalidAssignment("Invalid change time.") }
            try change { next in
                try self.requireRevision(expectedRevision, in: next)
                next.revision = try self.increment(next.revision)
                next.assignment = spec
                next.phase = .reading
                next.attempts = []
                next.attemptCount = 0
                next.feedback = nil
                next.changedAt = timestamp
            }
            return
        }
        throw StudyAssignmentError.invalidAssignment(problem)
    }

    public func submit(id: String, revision: Int, written: String, selections: [Int], at: Date = Date()) throws {
        let timestamp = at.timeIntervalSince1970
        guard validTimestamp(timestamp) else { throw StudyAssignmentError.invalidSubmission("Invalid submission time.") }
        try change { next in
            try self.requireRevision(revision, in: next)
            guard let assignment = next.assignment, assignment.id == id else { throw StudyAssignmentError.wrongAssignment }
            guard let phase = next.phase else { throw StudyAssignmentError.invalidArchive }
            guard phase == .reading || phase == .retry else { throw StudyAssignmentError.attemptNotAllowed }
            guard written.utf8.count <= StudyAssignmentLimits.maxWrittenBytes,
                  !containsForbiddenControl(written) else {
                throw StudyAssignmentError.invalidSubmission("Written work is too long or contains unsupported control characters.")
            }
            guard !assignment.requiresWritten || !written.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StudyAssignmentError.invalidSubmission("Written work is required.")
            }
            guard selections.count == assignment.questions.count,
                  selections.enumerated().allSatisfy({ index, choice in
                      assignment.questions[index].options.indices.contains(choice)
                  }) else {
                throw StudyAssignmentError.invalidSubmission("Choose one valid answer for each question.")
            }
            guard next.attemptCount < Int.max else { throw StudyAssignmentError.revisionExhausted }
            let nextNumber = next.attemptCount + 1
            let result = Self.score(selections, for: assignment)
            next.attempts.append(StudyAttempt(number: nextNumber, written: written, selections: selections,
                                              score: result, submittedAt: timestamp))
            if next.attempts.count > StudyAssignmentLimits.maxHistory {
                next.attempts.removeFirst(next.attempts.count - StudyAssignmentLimits.maxHistory)
            }
            next.attemptCount = nextNumber
            next.revision = try self.increment(next.revision)
            next.changedAt = timestamp
            if result < assignment.minimumCorrect {
                next.phase = .retry
                next.feedback = "Спробуй ще раз: перечитай матеріал і перевір відповіді."
            } else if assignment.requiresReview {
                next.phase = .awaitingReview
                next.feedback = nil
            } else {
                next.phase = .complete
                next.feedback = nil
            }
            // Long histories are trimmed to the most recent bounded entries if
            // needed to keep the encoded archive within the IPC/file budget.
            while try self.encodedSize(of: next) > StudyAssignmentLimits.maxPayloadBytes && next.attempts.count > 1 {
                next.attempts.removeFirst()
            }
        }
    }

    public func review(id: String, revision: Int, approve: Bool, feedback: String,
                       completedOutsideApp: Bool = false, at: Date = Date()) throws {
        let timestamp = at.timeIntervalSince1970
        guard validTimestamp(timestamp) else { throw StudyAssignmentError.invalidSubmission("Invalid review time.") }
        guard feedback.utf8.count <= StudyAssignmentLimits.maxFeedbackBytes,
              !containsForbiddenControl(feedback) else {
            throw StudyAssignmentError.invalidSubmission("Review feedback is too long or contains unsupported control characters.")
        }
        try change { next in
            try self.requireRevision(revision, in: next)
            guard let assignment = next.assignment, assignment.id == id else { throw StudyAssignmentError.wrongAssignment }
            if completedOutsideApp {
                guard approve, next.phase == .reading || next.phase == .retry else { throw StudyAssignmentError.reviewNotReady }
                next.confirmedOutsideAppAt = timestamp
            } else {
                guard assignment.requiresReview, next.phase == .awaitingReview else { throw StudyAssignmentError.reviewNotReady }
            }
            next.phase = approve ? .complete : .retry
            let trimmed = feedback.trimmingCharacters(in: .whitespacesAndNewlines)
            next.feedback = trimmed.isEmpty ? nil : feedback
            next.revision = try self.increment(next.revision)
            next.changedAt = timestamp
        }
    }

    public func clear(id: String, revision: Int, at: Date = Date()) throws {
        let timestamp = at.timeIntervalSince1970
        guard validTimestamp(timestamp) else { throw StudyAssignmentError.invalidSubmission("Invalid clear time.") }
        try change { next in
            try self.requireRevision(revision, in: next)
            guard let assignment = next.assignment else { throw StudyAssignmentError.assignmentNotFound }
            guard assignment.id == id else { throw StudyAssignmentError.wrongAssignment }
            next.revision = try self.increment(next.revision)
            next.assignment = nil
            next.phase = nil
            next.confirmedOutsideAppAt = nil
            next.attempts = []
            next.attemptCount = 0
            next.feedback = nil
            next.changedAt = timestamp
        }
    }

    private func change(_ transform: (inout StudyAssignmentArchive) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var next = archive
        try transform(&next)
        if let problem = next.validationError() { throw problem }
        try persist(next)
        archive = next
    }

    private func requireRevision(_ expected: Int, in current: StudyAssignmentArchive) throws {
        guard expected == current.revision else { throw StudyAssignmentError.staleRevision }
    }

    private func increment(_ revision: Int) throws -> Int {
        guard revision >= 0, revision < Int.max else { throw StudyAssignmentError.revisionExhausted }
        return revision + 1
    }

    private func persist(_ next: StudyAssignmentArchive) throws {
        let data: Data
        do { data = try JSONEncoder().encode(next) } catch { throw StudyAssignmentError.storageFailure }
        guard data.count <= StudyAssignmentLimits.maxPayloadBytes else { throw StudyAssignmentError.payloadTooLarge }

        let directory = file.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { throw StudyAssignmentError.storageFailure }
        let temporary = directory.appendingPathComponent(".study-assignment-\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { throw StudyAssignmentError.storageFailure }
        var shouldRemoveTemporary = true
        var descriptorOpen = true
        defer {
            if descriptorOpen { _ = close(fd) }
            if shouldRemoveTemporary { _ = unlink(temporary.path) }
        }
        guard fchmod(fd, mode_t(0o600)) == 0 else { throw StudyAssignmentError.storageFailure }
        let wroteAllBytes = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            guard let base = bytes.baseAddress else { return data.isEmpty }
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, base.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        guard wroteAllBytes, fsync(fd) == 0 else { throw StudyAssignmentError.storageFailure }
        guard close(fd) == 0 else { throw StudyAssignmentError.storageFailure }
        descriptorOpen = false
        shouldRemoveTemporary = true
        guard rename(temporary.path, file.path) == 0 else { throw StudyAssignmentError.storageFailure }
        shouldRemoveTemporary = false
        let directoryFD = open(directory.path, O_RDONLY)
        if directoryFD >= 0 { _ = fsync(directoryFD); _ = close(directoryFD) }
    }

    private func encodedSize(of value: StudyAssignmentArchive) throws -> Int {
        do { return try JSONEncoder().encode(value).count }
        catch { throw StudyAssignmentError.storageFailure }
    }

    private static func score(_ selections: [Int], for assignment: StudyAssignmentSpec) -> Int {
        zip(selections, assignment.questions).reduce(into: 0) { count, pair in
            if pair.0 == pair.1.correctIndex { count += 1 }
        }
    }
}

private func score(_ selections: [Int], for assignment: StudyAssignmentSpec) -> Int {
    zip(selections, assignment.questions).reduce(into: 0) { count, pair in
        if pair.0 == pair.1.correctIndex { count += 1 }
    }
}

private func containsForbiddenControl(_ value: String) -> Bool {
    value.unicodeScalars.contains { scalar in
        scalar.value == 127 || (scalar.value < 32 && scalar.value != 9 && scalar.value != 10)
    }
}

private func validTimestamp(_ value: Double) -> Bool { value.isFinite && value >= 0 }
