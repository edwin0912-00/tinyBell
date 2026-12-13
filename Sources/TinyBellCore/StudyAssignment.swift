import Foundation

/// The exact lifecycle exposed by the local homework assignment.
public enum StudyPhase: String, Codable, Equatable {
    case reading
    case retry
    case awaitingReview
    case complete
}

/// A question including the private answer key. Child views use
/// `StudyQuestionView`, which deliberately has no correct-answer field.
public struct StudyQuestion: Codable, Equatable {
    public var id: String
    public var text: String
    public var options: [String]
    public var correctIndex: Int

    public init(id: String, text: String, options: [String], correctIndex: Int) {
        self.id = id
        self.text = text
        self.options = options
        self.correctIndex = correctIndex
    }
}

/// Safe question payload for the child panel: answer keys never cross this
/// model boundary.
public struct StudyQuestionView: Codable, Equatable {
    public var id: String
    public var text: String
    public var options: [String]

    public init(id: String, text: String, options: [String]) {
        self.id = id
        self.text = text
        self.options = options
    }
}

/// Parent-authored assignment, including answer keys held only by tinyBell's
/// parent-side model/store.
public struct StudyAssignmentSpec: Codable, Equatable {
    public var id: String
    public var title: String
    public var body: String
    public var recipient: FamilyRecipient
    public var requiresWritten: Bool
    public var requiresReview: Bool
    public var gateEntertainment: Bool
    public var questions: [StudyQuestion]
    public var minimumCorrect: Int

    public init(id: String, title: String, body: String, recipient: FamilyRecipient,
                requiresWritten: Bool, requiresReview: Bool, gateEntertainment: Bool,
                questions: [StudyQuestion], minimumCorrect: Int) {
        self.id = id
        self.title = title
        self.body = body
        self.recipient = recipient
        self.requiresWritten = requiresWritten
        self.requiresReview = requiresReview
        self.gateEntertainment = gateEntertainment
        self.questions = questions
        self.minimumCorrect = minimumCorrect
    }

    /// Returns a concise reason when this parent-authored assignment is unsafe
    /// or too large to persist and expose over TinyBell's local IPC.
    public func validationError() -> String? {
        func validID(_ value: String) -> Bool {
            !value.isEmpty && value.utf8.count <= 80 && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
        func validText(_ value: String, maxBytes: Int, allowBlank: Bool = false) -> Bool {
            if !allowBlank && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
            guard value.utf8.count <= maxBytes else { return false }
            return !value.unicodeScalars.contains { scalar in
                scalar.value == 127 || (scalar.value < 32 && scalar.value != 9 && scalar.value != 10)
            }
        }

        guard validID(id) else { return "Assignment id is invalid." }
        guard validText(title, maxBytes: 512), validText(body, maxBytes: 12_000) else {
            return "Assignment title or reading text is invalid or too long."
        }
        guard !requiresWritten || requiresReview else {
            return "Written work always requires parent review."
        }
        guard questions.count <= 12, Set(questions.map(\.id)).count == questions.count else {
            return "The assignment has too many or duplicate questions."
        }
        for question in questions {
            guard validID(question.id), validText(question.text, maxBytes: 1_000),
                  (2...6).contains(question.options.count),
                  Set(question.options).count == question.options.count,
                  question.options.allSatisfy({ validText($0, maxBytes: 512) }),
                  question.options.indices.contains(question.correctIndex) else {
                return "A question or answer option is invalid."
            }
        }
        if questions.isEmpty {
            guard requiresReview, minimumCorrect == 0 else {
                return "An assignment without a quiz must use manual parent review and a zero quiz threshold."
            }
        } else {
            guard (1...questions.count).contains(minimumCorrect) else {
                return "The quiz threshold must be between one and the number of questions."
            }
        }
        guard let data = try? JSONEncoder().encode(self),
              data.count <= StudyAssignmentLimits.maxSpecBytes else {
            return "The assignment is too large to save safely."
        }
        return nil
    }
}

/// One submitted attempt. Answers are persisted in the parent-side ledger.
public struct StudyAttempt: Codable, Equatable {
    public var number: Int
    public var written: String
    public var selections: [Int]
    public var score: Int
    public var submittedAt: Double

    public init(number: Int, written: String, selections: [Int], score: Int, submittedAt: Double) {
        self.number = number
        self.written = written
        self.selections = selections
        self.score = score
        self.submittedAt = submittedAt
    }
}

/// Information safe for the child UI. It contains no answer key.
public struct StudyChildView: Codable, Equatable {
    public var id: String
    public var title: String
    public var body: String
    public var recipient: FamilyRecipient
    public var revision: Int
    public var phase: StudyPhase
    public var requiresWritten: Bool
    public var requiresReview: Bool
    public var gateEntertainment: Bool
    public var questions: [StudyQuestionView]
    public var minimumCorrect: Int
    public var attemptCount: Int
    public var lastScore: Int?
    public var feedback: String?
    public var lastWritten: String?

    public init(id: String, title: String, body: String, recipient: FamilyRecipient, revision: Int,
                phase: StudyPhase, requiresWritten: Bool, requiresReview: Bool, gateEntertainment: Bool,
                questions: [StudyQuestionView], minimumCorrect: Int, attemptCount: Int,
                lastScore: Int?, feedback: String?, lastWritten: String?) {
        self.id = id
        self.title = title
        self.body = body
        self.recipient = recipient
        self.revision = revision
        self.phase = phase
        self.requiresWritten = requiresWritten
        self.requiresReview = requiresReview
        self.gateEntertainment = gateEntertainment
        self.questions = questions
        self.minimumCorrect = minimumCorrect
        self.attemptCount = attemptCount
        self.lastScore = lastScore
        self.feedback = feedback
        self.lastWritten = lastWritten
    }
}

/// Parent-side view with the full spec and bounded attempt history.
public struct StudyParentView: Codable, Equatable {
    public var canConfirmOutsideApp: Bool? = nil
    public var confirmedOutsideAppAt: Double? = nil
    public var revision: Int
    public var assignment: StudyAssignmentSpec?
    public var phase: StudyPhase?
    public var attempts: [StudyAttempt]
    public var feedback: String?

    public init(revision: Int, assignment: StudyAssignmentSpec?, phase: StudyPhase?,
                attempts: [StudyAttempt], feedback: String?) {
        self.revision = revision
        self.assignment = assignment
        self.phase = phase
        self.attempts = attempts
        self.feedback = feedback
    }

    /// A gate applies only while a gated assignment is pending.
    public var blocksEntertainment: Bool {
        guard assignment?.gateEntertainment == true, let phase else { return false }
        return phase != .complete
    }
}

/// Shared size bounds for the assignment and its durable attempt ledger.
enum StudyAssignmentLimits {
    static let maxPayloadBytes = 28 * 1024
    static let maxWrittenBytes = 4_000
    static let maxFeedbackBytes = 1_000
    static let maxHistory = 20
    // Reserve room for one maximum written response, feedback, and JSON keys.
    static let maxSpecBytes = maxPayloadBytes - maxWrittenBytes - maxFeedbackBytes - 512
}
