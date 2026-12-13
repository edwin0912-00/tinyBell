import Foundation

/// A family reminder is not evidence of a real-world action. Every mark is a
/// self-report, and a parent's daily exception is recorded independently.
public enum RoutineScene: String, Codable, CaseIterable, Equatable {
    case dogWater, dogFood, dogCare, clothes, room, homework, snack, custom
}

public struct RoutineStep: Codable, Equatable {
    public var id: String
    public var title: String
    public var detail: String
    public var seconds: Int
    public var scene: RoutineScene
    public var required: Bool
    public init(id: String, title: String, detail: String, seconds: Int, scene: RoutineScene, required: Bool = true) {
        self.id = id; self.title = title; self.detail = detail; self.seconds = seconds
        self.scene = scene; self.required = required
    }
}

public struct RoutineSession: Codable, Equatable {
    public var id: String
    public var title: String
    /// Monday = 1, Sunday = 7, same convention as the existing Bell schedule.
    public var days: [Int]
    public var dueMinute: Int
    public var steps: [RoutineStep]
}

public struct RoutinePlan: Codable, Equatable {
    public var enabled: Bool
    public var gateEntertainment: Bool
    /// App-only reminder, not a macOS restriction.
    public var browserReminder: Bool? = true
    public var sessions: [RoutineSession]

    public static var starter: RoutinePlan {
        func dog(_ prefix: String) -> [RoutineStep] { [
            .init(id: prefix + "water", title: "Свіжа вода", detail: "Перевір миску й налий свіжої води. Якщо щось не так, поклич дорослого.", seconds: 60, scene: .dogWater),
            .init(id: prefix + "food", title: "Їжа й п'ять хвилин разом", detail: "Запропонуй порцію, узгоджену з батьками. Побудь поруч спокійно п'ять хвилин, не змушуй їсти.", seconds: 300, scene: .dogFood),
            .init(id: prefix + "care", title: "Перевір ліжечко", detail: "Подивись, чи собачці зручно і чисто. Поклич дорослого, якщо їй потрібна допомога.", seconds: 60, scene: .dogCare)
        ] }
        let morning = RoutineSession(id: "morning", title: "Ранковий догляд", days: Array(1...7), dueMinute: 7 * 60, steps: dog("am-"))
        let clothes = RoutineStep(id: "clothes", title: "Переодягнися", detail: "Поклади шкільні речі на місце й переодягнися в домашній одяг.", seconds: 180, scene: .clothes)
        let room = RoutineStep(id: "room", title: "Наведи лад у кімнаті", detail: "Поверни речі на їхні місця і прибери зі столу.", seconds: 300, scene: .room)
        let homework = RoutineStep(id: "homework", title: "Домашні завдання", detail: "Почни з того, що задали в школі. Це мінімальний час, можна працювати й довше.", seconds: 900, scene: .homework)
        let snack = RoutineStep(id: "snack", title: "Перерва для себе", detail: "Перепочинь, якщо хочеш поїж або попий води. Це нагадування, його можна пропустити.", seconds: 0, scene: .snack, required: false)
        let afternoon = RoutineSession(id: "afterschool", title: "Після школи", days: Array(1...5), dueMinute: 16 * 60, steps: [clothes] + dog("pm-") + [room, homework, snack])
        let weekend = RoutineSession(id: "weekend-care", title: "Другий догляд", days: [6, 7], dueMinute: 17 * 60, steps: dog("pm-") + [snack])
        return RoutinePlan(enabled: true, gateEntertainment: true, sessions: [morning, afternoon, weekend])
    }

    public func validationError() -> String? {
        guard sessions.count <= 8, Set(sessions.map(\.id)).count == sessions.count else { return "Невірні або повторні розділи" }
        func idOK(_ id: String) -> Bool {
            !id.isEmpty && id.utf8.count <= 40 && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
        func textOK(_ text: String, max: Int) -> Bool {
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.count <= max && !text.unicodeScalars.contains { $0.value < 32 && $0.value != 10 }
        }
        for session in sessions {
            guard idOK(session.id), textOK(session.title, max: 64), (0..<1440).contains(session.dueMinute),
                  !session.days.isEmpty, Set(session.days).count == session.days.count,
                  session.days.allSatisfy({ (1...7).contains($0) }), (1...16).contains(session.steps.count),
                  Set(session.steps.map(\.id)).count == session.steps.count else { return "Перевір розділ \(session.title.prefix(32))" }
            for step in session.steps {
                guard idOK(step.id), textOK(step.title, max: 90), textOK(step.detail, max: 400),
                      (0...3600).contains(step.seconds), !step.required || step.seconds >= 10 else { return "Перевір назву або тривалість завдання" }
                // Eating/drinking by the child is never a required, timed condition.
                if step.scene == .snack && (step.required || step.seconds != 0) { return "Перерва для їжі та води завжди необов'язкова" }
            }
        }
        if let bytes = try? JSONEncoder().encode(self), bytes.count > 28_000 { return "Розпорядок завеликий. Скороти описи справ." }
        return nil
    }
}

public struct RoutineTimer: Codable, Equatable {
    public var key: String
    public var startedAt: Double
    public var deadline: Double
}

public struct RoutineDay: Codable, Equatable {
    public var completed: [String: Double] = [:]
    public var active: RoutineTimer? = nil
    public var released: Bool = false
}

public struct RoutineStepView: Codable, Equatable {
    public var key: String
    public var step: RoutineStep
    public var done: Bool
    public var completedAt: Double?
}

public struct RoutineSectionView: Codable, Equatable {
    public var id: String
    public var title: String
    public var dueMinute: Int
    public var due: Bool
    public var steps: [RoutineStepView]
}

public struct RoutineSnapshot: Codable, Equatable {
    public var plan: RoutinePlan
    public var revision: Int
    public var day: String
    public var sections: [RoutineSectionView]
    public var active: RoutineTimer?
    public var current: RoutineStepView?
    public var currentSection: String?
    public var requiredPending: Int
    public var completedCount: Int
    public var dueCount: Int
    public var released: Bool
    public var ready: Bool
    public var now: Double
}

public enum RoutineError: LocalizedError, Equatable {
    case invalidPlan(String), changedPlan, notCurrent, notStarted, tooSoon, unavailable
    public var errorDescription: String? {
        switch self {
        case .invalidPlan(let message): return message
        case .changedPlan: return "Розклад уже змінився. Онови його."
        case .notCurrent: return "Спочатку поточна справа."
        case .notStarted: return "Натисни «Почати» перед завершенням."
        case .tooSoon: return "Таймер ще триває."
        case .unavailable: return "Розпорядок недоступний. Звернися до батьків."
        }
    }
}

public struct RoutineBook: Codable, Equatable {
    public var plan: RoutinePlan
    public private(set) var revision: Int = 0
    public private(set) var days: [String: RoutineDay] = [:]
    public init(plan: RoutinePlan) { self.plan = plan }

    public static func dayKey(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    public func snapshot(at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> RoutineSnapshot {
        let day = Self.dayKey(date, calendar: calendar), entry = days[day] ?? RoutineDay()
        let weekday = (calendar.component(.weekday, from: date) + 5) % 7 + 1
        let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        let sessions = plan.sessions.filter { $0.days.contains(weekday) }.sorted { a, b in
            a.dueMinute == b.dueMinute ? a.id < b.id : a.dueMinute < b.dueMinute
        }
        let sections = sessions.map { session in
            RoutineSectionView(id: session.id, title: session.title, dueMinute: session.dueMinute,
                               due: plan.enabled && minute >= session.dueMinute,
                               steps: session.steps.map { step in
                let key = session.id + "/" + step.id
                return RoutineStepView(key: key, step: step, done: entry.completed[key] != nil, completedAt: entry.completed[key])
            })
        }
        let due = sections.filter(\.due).flatMap(\.steps)
        let requiredPending = due.filter { !$0.done && $0.step.required }.count
        let section = sections.first { $0.due && $0.steps.contains { !$0.done } }
        let current = section?.steps.first { !$0.done }
        let active = entry.active.flatMap { $0.key == current?.key ? $0 : nil }
        return RoutineSnapshot(plan: plan, revision: revision, day: day, sections: sections, active: active,
                               current: current, currentSection: section?.title, requiredPending: requiredPending,
                               completedCount: due.filter(\.done).count, dueCount: due.count, released: entry.released,
                               ready: !plan.enabled || !plan.gateEntertainment || requiredPending == 0 || entry.released,
                               now: date.timeIntervalSince1970)
    }

    private mutating func changeDay(at date: Date, calendar: Calendar, _ body: (inout RoutineDay) -> Void) {
        let key = Self.dayKey(date, calendar: calendar)
        var day = days[key] ?? RoutineDay()
        body(&day); days[key] = day
        let older = days.keys.sorted().dropLast(31)
        for old in older { days.removeValue(forKey: old) }
    }

    public mutating func start(key: String, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws {
        let view = snapshot(at: date, calendar: calendar)
        guard let current = view.current, current.key == key else { throw RoutineError.notCurrent }
        if view.active != nil { return } // a repeat click does not reset a timer
        changeDay(at: date, calendar: calendar) { day in
            day.active = RoutineTimer(key: key, startedAt: date.timeIntervalSince1970,
                                      deadline: date.timeIntervalSince1970 + Double(current.step.seconds))
        }
    }

    public mutating func finish(key: String, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws {
        let view = snapshot(at: date, calendar: calendar)
        guard view.current?.key == key else { throw RoutineError.notCurrent }
        guard let timer = view.active, timer.key == key else { throw RoutineError.notStarted }
        guard date.timeIntervalSince1970 >= timer.deadline else { throw RoutineError.tooSoon }
        changeDay(at: date, calendar: calendar) { day in
            day.completed[key] = date.timeIntervalSince1970; day.active = nil
        }
    }

    public mutating func releaseToday(_ release: Bool, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) {
        changeDay(at: date, calendar: calendar) { $0.released = release }
    }

    public mutating func configure(_ next: RoutinePlan, expectedRevision: Int, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws {
        guard revision == expectedRevision else { throw RoutineError.changedPlan }
        if let reason = next.validationError() { throw RoutineError.invalidPlan(reason) }
        guard next != plan else { return }
        let oldCurrent = snapshot(at: date, calendar: calendar).current
        plan = next; revision += 1
        let newCurrent = snapshot(at: date, calendar: calendar).current
        if oldCurrent != newCurrent {
            changeDay(at: date, calendar: calendar) { $0.active = nil }
        }
    }

    public func validationError() -> String? {
        if let reason = plan.validationError() { return reason }
        guard revision >= 0, revision < Int.max, days.count <= 31 else { return "Невірний журнал справ" }
        for (id, day) in days {
            guard id.count == 10, day.completed.count <= 256,
                  day.completed.allSatisfy({ $0.key.count <= 81 && $0.value.isFinite && $0.value >= 0 }) else { return "Невірні позначки справ" }
            if let t = day.active, !(t.key.count <= 81 && t.startedAt.isFinite && t.deadline.isFinite && t.startedAt >= 0 && t.deadline >= t.startedAt && t.deadline - t.startedAt <= 3600) {
                return "Невірний таймер"
            }
        }
        return nil
    }
}

/// Minimal local contract for an optional companion media app. No task history, identifiers or tokens.
public struct RoutineAccessStatus: Codable, Equatable {
    public var schema = 1
    public var allowed: Bool
    public var reason: String
    public var generatedAt: Double
    public var validUntil: Double
    public init(snapshot: RoutineSnapshot?, manualLocked: Bool, screenAvailable: Bool = true,
                studyBlocks: Bool = false, studyAvailable: Bool = true, at date: Date = Date()) {
        generatedAt = date.timeIntervalSince1970; validUntil = generatedAt + 15
        allowed = !manualLocked && screenAvailable && studyAvailable && !studyBlocks && snapshot?.ready == true
        reason = manualLocked ? "parent-lock" : (snapshot == nil || !screenAvailable || !studyAvailable) ? "unavailable" : studyBlocks ? "study" : allowed ? "ready" : "routine"
    }
}
