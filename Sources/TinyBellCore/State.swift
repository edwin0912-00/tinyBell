import Foundation

/// One command the root daemon hands to the user-session screen process
/// (sound, brightness, messages live there). `seq` grows by one per event.
public struct Event: Codable, Equatable {
    public var seq: Int
    public var command: Command
    public init(seq: Int, command: Command) { self.seq = seq; self.command = command }
}

/// The last few events, newest last. The screen runs every event with a seq
/// above the last one it ran, so nothing is lost between two polls.
public struct EventLog: Equatable {
    public private(set) var events: [Event] = []
    public let capacity: Int
    public init(capacity: Int = 16) { self.capacity = capacity }

    public var lastSeq: Int { events.last?.seq ?? 0 }

    public mutating func append(_ command: Command) {
        events.append(Event(seq: lastSeq + 1, command: command))
        if events.count > capacity { events.removeFirst(events.count - capacity) }
    }

    public static func newer(than seq: Int, in events: [Event]) -> [Event] {
        events.filter { $0.seq > seq }
    }
}

// Snapshot the daemon returns for any command and for the phone's /state.
public struct DeviceState: Codable, Equatable {
    public var policyError: String? = nil
    public var routine: RoutineSnapshot? = nil
    public var routineError: String? = nil
    public var study: StudyChildView? = nil
    public var studyError: String? = nil
    public var familyAcceptedID: String? = nil
    public var familyDrafts: [String: String]? = nil
    public var familyMessages: [FamilyMessage]? = nil
    public var familyError: String? = nil
    public var events: [Event]? = nil   // optional so older snapshots still decode
    public var online: Bool
    public var battery: Int          // 0 ... 100, -1 if unknown
    public var locked: Bool
    public var lockText: String?
    public var internetBlocked: Bool
    public var overlayTheme: String?   // raw Theme value; picks the perimeter
    // v2 (docs/features-v2.md); optional so older snapshots still decode
    public var charging: Bool? = nil
    public var idleSeconds: Int? = nil
    public var frontApp: String? = nil
    public var ringSound: String? = nil
    public var night: Bool? = nil
    public var timerEnd: Double? = nil     // unix seconds
    public var timerText: String? = nil
    public var tasks: [TaskItem]? = nil
    public var ask: TimeAsk? = nil
    public var schedule: [ScheduleItem]? = nil
    public var shutdownAt: Double? = nil
    public var familyFilter: Bool? = nil
    public var lastReply: Reply? = nil
    public var usage: [String: Int]? = nil
    public var shotAt: Double? = nil

    public init(online: Bool = true,
                battery: Int = -1,
                locked: Bool = false,
                lockText: String? = nil,
                internetBlocked: Bool = false,
                overlayTheme: String? = nil) {
        self.online = online
        self.battery = battery
        self.locked = locked
        self.lockText = lockText
        self.internetBlocked = internetBlocked
        self.overlayTheme = overlayTheme
    }
}

public struct TaskItem: Codable, Equatable {
    public var text: String
    public var done: Bool
    public init(text: String, done: Bool = false) { self.text = text; self.done = done }
}

public struct TimeAsk: Codable, Equatable {
    public var minutes: Int
    public var at: Double
    public init(minutes: Int, at: Double) { self.minutes = minutes; self.at = at }
}

public struct Reply: Codable, Equatable {
    public var text: String
    public var at: Double
    public init(text: String, at: Double) { self.text = text; self.at = at }
}

public struct ScheduleItem: Codable, Equatable {
    public var id: String
    public var kind: String          // "lock" | "message" | "say"
    public var text: String
    public var days: [Int]           // 1 = Monday ... 7 = Sunday
    public var start: String         // "HH:mm" local time
    public var end: String?          // lock: unlock at end; message/say: window end
    public var everyMinutes: Int?    // message/say: repeat inside the window
    public init(id: String, kind: String, text: String, days: [Int], start: String,
                end: String? = nil, everyMinutes: Int? = nil) {
        self.id = id; self.kind = kind; self.text = text; self.days = days
        self.start = start; self.end = end; self.everyMinutes = everyMinutes
    }
}
