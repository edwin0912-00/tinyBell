import Foundation
import TinyBellCore

/// Private conversation state, separate from public telemetry and policy locking.
/// Only generic error codes leave this boundary; never log message bodies.
final class FamilyMailbox {
    private let lock = NSLock()
    private var store: FamilyMessageStore?
    private var problem: String?
    private let deliveryProof: String

    init(home: String) {
        deliveryProof = ((try? String(contentsOfFile: home + "/family-delivery-token", encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            store = try FamilyMessageStore(fileURL: URL(fileURLWithPath: home).appendingPathComponent("family-messages.json"))
        } catch { problem = "conversation-unavailable" }
    }

    func apply(_ command: Command) -> (acceptedID: String?, error: String?)? {
        switch command {
        case .familySend, .familyReceive, .familyRead, .familyDraft, .familyDelivered: break
        default: return nil
        }
        lock.lock(); defer { lock.unlock() }
        guard var candidate = store else { problem = "conversation-unavailable"; return (nil, problem) }
        var acceptedID: String?
        do {
            switch command {
            case .familySend(let id, let recipient, let text):
                let message = try candidate.enqueue(id: id, recipient: recipient, text: text, at: Date())
                if message.status == .failed { _ = try candidate.retry(id: id) }
                acceptedID = id
            case .familyReceive(let id, let recipient, let text):
                _ = try candidate.receive(id: id, recipient: recipient, text: text, at: Date())
                acceptedID = id
            case .familyRead(let id):
                _ = try candidate.markRead(id: id)
                acceptedID = id
            case .familyDelivered(let id, let proof):
                guard RelayRules.tokenMatches(proof, expected: deliveryProof) else {
                    return (nil, "delivery-integration-unauthorized")
                }
                _ = try candidate.markDeliveredToTelegram(id: id)
            case .familyDraft(let recipient, let text): try candidate.saveDraft(text, for: recipient, at: Date())
            default: break
            }
            self.store = candidate
            problem = nil
        } catch { problem = "conversation-save-failed" }
        return (acceptedID, problem)
    }

    func attach(to state: inout DeviceState, full: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        state.familyError = problem
        do { state.familyMessages = full ? (store?.allMessages ?? []) : (try store?.messagesForIPC(maxJSONBytes: 40_000) ?? []) }
        catch { state.familyMessages = []; state.familyError = "conversation-snapshot-failed" }
        if let store = store {
            state.familyDrafts = Dictionary(uniqueKeysWithValues: FamilyRecipient.allCases.map {
                ($0.rawValue, store.draft(for: $0)?.text ?? "")
            })
        }
    }
}
