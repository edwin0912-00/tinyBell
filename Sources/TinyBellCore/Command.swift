import Foundation

// Commands sent from the phone to the daemon. Open control only:
// no microphone capture, no keystroke logging - those are out of scope.
public enum Command: Codable, Equatable {
    case ring
    case message(text: String)
    case lock(text: String)
    case unlock
    case brightness(Double)   // 0.0 ... 1.0
    case volume(Double)       // 0.0 ... 1.0
    case mute(Bool)
    case blockInternet(Bool)
    case exportHistory
    case applyPreset(String)
    case status
    // v2 (docs/features-v2.md)
    case pauseMedia
    case say(text: String)
    case confetti(kind: String, text: String)
    case setTheme(String)
    case setRingSound(String)
    case closeApp(String)
    case night(Bool)
    case sleepMac
    case wakeDisplay
    case shutdown(restart: Bool)
    case cancelShutdown
    case timer(minutes: Int, text: String)
    case cancelTimer
    case playVoice(id: String)
    case setTasks([String])
    case taskDone(Int)
    // Separate daily routine; only the local child may report a timed action.
    case routineConfigure(plan: RoutinePlan, expectedRevision: Int)
    case routineScreenStatus
    case routineStart(String)
    case routineFinish(String)
    case routineReleaseToday(Bool)
    // Visible educational assignment. Parent set/review/clear are private;
    // the local child submits their own response and quiz choices.
    case studySet(spec: StudyAssignmentSpec, expectedRevision: Int)
    case studySubmit(id: String, revision: Int, written: String, selections: [Int])
    case studyReview(id: String, revision: Int, approve: Bool, feedback: String, completedOutsideApp: Bool? = nil)
    case studyClear(id: String, revision: Int)
    case askTime(minutes: Int)
    case answerAsk(approve: Bool)
    case presence(app: String)
    case usage([String: Int])
    case reply(String)
    case setSchedule([ScheduleItem])
    case familyFilter(Bool)
    case screenshot
    // Local child requests; parent delivery/receive commands are root-only IPC.
    case familySend(id: String, recipient: FamilyRecipient, text: String)
    case familyReceive(id: String, recipient: FamilyRecipient, text: String)
    case familyDraft(recipient: FamilyRecipient, text: String)
    case familyRead(id: String)
    case familyDelivered(id: String, proof: String = "")

    public func encode() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decode(_ data: Data) throws -> Command {
        try JSONDecoder().decode(Command.self, from: data)
    }
}
