import Foundation

/// The two separate parent conversations supported by tinyBell.
public enum FamilyRecipient: String, Codable, CaseIterable, Equatable, Hashable {
    case parent1
    case parent2

    /// Label used when the child chooses a recipient.
    public var addressLabel: String {
        switch self {
        case .parent1: return "Опікуну 1"
        case .parent2: return "Опікуну 2"
        }
    }

    /// Name shown for this person in a conversation.
    public var displayName: String {
        switch self {
        case .parent1: return "Опікун 1"
        case .parent2: return "Опікун 2"
        }
    }
}

public enum FamilyMessageDirection: String, Codable, Equatable {
    case outgoing
    case incoming
}

/// Delivery facts tinyBell can actually establish. `read` means opened in
/// tinyBell; Telegram delivery never implies that an adult read the message.
public enum FamilyMessageStatus: String, Codable, Equatable, Hashable {
    /// Saved durably on this Mac and still waiting for Telegram delivery.
    case pending
    case deliveredToTelegram
    case deliveredToMac
    case read
    case failed

    public var displayLabel: String {
        switch self {
        case .pending: return "Збережено на Маку · очікує на доставку"
        case .deliveredToTelegram: return "Доставлено в Telegram"
        case .deliveredToMac: return "Доставлено на Мак"
        case .read: return "Прочитано в tinyBell"
        case .failed: return "Помилка"
        }
    }

    fileprivate var canBeEvicted: Bool {
        self == .deliveredToTelegram || self == .read
    }
}

/// One text in a recipient-specific conversation.
public struct FamilyMessage: Codable, Equatable, Identifiable {
    public let id: String
    public let direction: FamilyMessageDirection
    public let recipient: FamilyRecipient
    public let text: String
    public let createdAt: Date
    public let status: FamilyMessageStatus

    public init(id: String,
                direction: FamilyMessageDirection,
                recipient: FamilyRecipient,
                text: String,
                createdAt: Date,
                status: FamilyMessageStatus) {
        self.id = id
        self.direction = direction
        self.recipient = recipient
        self.text = text
        self.createdAt = createdAt
        self.status = status
    }

    fileprivate func withStatus(_ status: FamilyMessageStatus) -> FamilyMessage {
        FamilyMessage(id: id, direction: direction, recipient: recipient,
                      text: text, createdAt: createdAt, status: status)
    }
}

/// A private per-recipient composer draft, kept outside the delivered transcript.
public struct FamilyMessageDraft: Codable, Equatable {
    public let recipient: FamilyRecipient
    public let text: String
    public let updatedAt: Date

    public init(recipient: FamilyRecipient, text: String, updatedAt: Date) {
        self.recipient = recipient
        self.text = text
        self.updatedAt = updatedAt
    }
}

public enum FamilyMessageStoreError: Error, Equatable, LocalizedError {
    case invalidCapacity
    case invalidID
    case blankText
    case textTooLong(limit: Int)
    case duplicateID
    case messageNotFound
    case wrongDirection
    case invalidTransition
    case storeFull(recipient: FamilyRecipient)
    case invalidArchive
    case unsupportedVersion
    case storageFailure
    case ipcPayloadLimitTooSmall

    public var errorDescription: String? {
        switch self {
        case .invalidCapacity: return "The family message store capacity is invalid."
        case .invalidID: return "The family message identifier is invalid."
        case .blankText: return "A message cannot be blank."
        case .textTooLong(let limit): return "A message must be at most \(limit) characters."
        case .duplicateID: return "That message identifier is already used for different content."
        case .messageNotFound: return "The family message was not found."
        case .wrongDirection: return "That message cannot use this delivery action."
        case .invalidTransition: return "That family message status change is not valid."
        case .storeFull(_): return "The family message queue is full; pending messages were preserved."
        case .invalidArchive: return "The saved family message store is invalid and was left untouched."
        case .unsupportedVersion: return "The saved family message store version is not supported."
        case .storageFailure: return "The family message store could not be saved or loaded."
        case .ipcPayloadLimitTooSmall: return "The IPC message limit cannot fit the active family messages."
        }
    }
}

/// Bounded, durable local state for two independent family conversations.
/// Mutations are committed only after an atomic same-directory file replacement.
public struct FamilyMessageStore {
    public static let maxTextCharacters = 2_000
    public static let defaultMaxMessagesPerRecipient = 20
    /// Leaves space for the rest of DeviceState on tinyBell's line-framed IPC.
    public static let defaultMaxIPCJSONBytes = 48 * 1024

    private static let archiveVersion = 1

    private let fileURL: URL
    private let maxMessagesPerRecipient: Int
    private var storedMessages: [FamilyMessage]
    private var storedDrafts: [FamilyMessageDraft]

    /// Loads the existing archive. A corrupt or unknown archive throws and is
    /// never silently replaced with an empty conversation.
    public init(fileURL: URL,
                maxMessagesPerRecipient: Int = FamilyMessageStore.defaultMaxMessagesPerRecipient) throws {
        guard maxMessagesPerRecipient > 0 else {
            throw FamilyMessageStoreError.invalidCapacity
        }
        self.fileURL = fileURL
        self.maxMessagesPerRecipient = maxMessagesPerRecipient
        self.storedMessages = []
        self.storedDrafts = []

        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let archive: FamilyMessageArchive
        do {
            let data = try Data(contentsOf: fileURL)
            archive = try JSONDecoder().decode(FamilyMessageArchive.self, from: data)
        } catch {
            throw FamilyMessageStoreError.storageFailure
        }
        guard archive.version == Self.archiveVersion else {
            throw FamilyMessageStoreError.unsupportedVersion
        }
        try Self.validate(archive, maxMessagesPerRecipient: maxMessagesPerRecipient)
        storedMessages = archive.messages
        storedDrafts = archive.drafts
    }

    /// All retained messages, oldest first. Use `messages(for:)` when a caller
    /// is preparing an adult-specific response to prevent cross-recipient leaks.
    public var allMessages: [FamilyMessage] {
        Self.chronological(storedMessages)
    }

    /// The selected adult's transcript only.
    public func messages(for recipient: FamilyRecipient) -> [FamilyMessage] {
        Self.chronological(storedMessages.filter { $0.recipient == recipient })
    }

    public func draft(for recipient: FamilyRecipient) -> FamilyMessageDraft? {
        storedDrafts.first { $0.recipient == recipient }
    }

    /// A bounded IPC snapshot which includes pending, failed, and unread
    /// messages before settled history. Whole messages are kept intact; if one
    /// active message cannot fit, the caller gets an explicit error.
    public func messagesForIPC(maxJSONBytes: Int = FamilyMessageStore.defaultMaxIPCJSONBytes) throws -> [FamilyMessage] {
        guard maxJSONBytes > 0 else { throw FamilyMessageStoreError.ipcPayloadLimitTooSmall }
        let ordered = Self.chronological(storedMessages)
        let active = ordered.filter {
            $0.status == .pending || $0.status == .failed || $0.status == .deliveredToMac
        }
        let history = ordered.filter { $0.status == .deliveredToTelegram || $0.status == .read }
        let encoder = JSONEncoder()
        var selected: [FamilyMessage] = []
        for message in active {
            let candidate = [message] + selected
            let encoded: Data
            do {
                encoded = try encoder.encode(candidate)
            } catch {
                throw FamilyMessageStoreError.storageFailure
            }
            guard encoded.count <= maxJSONBytes else {
                if selected.isEmpty { throw FamilyMessageStoreError.ipcPayloadLimitTooSmall }
                break
            }
            selected = candidate
        }
        if selected.count == active.count {
            for message in history.reversed() {
                let candidate = [message] + selected
                let encoded: Data
                do {
                    encoded = try encoder.encode(candidate)
                } catch {
                    throw FamilyMessageStoreError.storageFailure
                }
                guard encoded.count <= maxJSONBytes else { break }
                selected = candidate
            }
        }
        return Self.chronological(selected)
    }

    /// Saves the latest composer text. Empty/whitespace-only input clears the
    /// draft; non-empty drafts use the same limit as messages.
    public mutating func saveDraft(_ text: String,
                                   for recipient: FamilyRecipient,
                                   at date: Date = Date()) throws {
        if Self.isBlank(text) {
            try clearDraft(for: recipient)
            return
        }
        try Self.validateText(text)
        var nextDrafts = storedDrafts.filter { $0.recipient != recipient }
        nextDrafts.append(FamilyMessageDraft(recipient: recipient, text: text, updatedAt: date))
        try commit(messages: storedMessages, drafts: nextDrafts)
    }

    public mutating func clearDraft(for recipient: FamilyRecipient) throws {
        let nextDrafts = storedDrafts.filter { $0.recipient != recipient }
        guard nextDrafts.count != storedDrafts.count else { return }
        try commit(messages: storedMessages, drafts: nextDrafts)
    }

    /// Adds a child message to the durable outgoing queue. Repeating the same
    /// ID and payload is safe and returns the existing message without changing
    /// its delivery status.
    @discardableResult
    public mutating func enqueue(id: String,
                                 recipient: FamilyRecipient,
                                 text: String,
                                 at date: Date = Date()) throws -> FamilyMessage {
        try Self.validateID(id)
        try Self.validateText(text)
        if let existing = storedMessages.first(where: { $0.id == id }) {
            guard existing.direction == .outgoing,
                  existing.recipient == recipient,
                  existing.text == text else {
                throw FamilyMessageStoreError.duplicateID
            }
            return existing
        }

        let message = FamilyMessage(id: id, direction: .outgoing, recipient: recipient,
                                    text: text, createdAt: date, status: .pending)
        var nextMessages = storedMessages + [message]
        try Self.trim(&nextMessages, recipient: recipient, limit: maxMessagesPerRecipient)
        let nextDrafts = storedDrafts.filter {
            !($0.recipient == recipient && $0.text == text)
        }
        try commit(messages: nextMessages, drafts: nextDrafts)
        return message
    }

    /// Stores an adult message addressed to the child. It is locally delivered
    /// but remains unread until `markRead` is called in tinyBell.
    @discardableResult
    public mutating func receive(id: String,
                                 recipient: FamilyRecipient,
                                 text: String,
                                 at date: Date = Date()) throws -> FamilyMessage {
        try Self.validateID(id)
        try Self.validateText(text)
        if let existing = storedMessages.first(where: { $0.id == id }) {
            guard existing.direction == .incoming,
                  existing.recipient == recipient,
                  existing.text == text else {
                throw FamilyMessageStoreError.duplicateID
            }
            return existing
        }

        let message = FamilyMessage(id: id, direction: .incoming, recipient: recipient,
                                    text: text, createdAt: date, status: .deliveredToMac)
        var nextMessages = storedMessages + [message]
        try Self.trim(&nextMessages, recipient: recipient, limit: maxMessagesPerRecipient)
        try commit(messages: nextMessages, drafts: storedDrafts)
        return message
    }

    /// Records Telegram's positive API acknowledgement for an outgoing message.
    @discardableResult
    public mutating func markDeliveredToTelegram(id: String) throws -> FamilyMessage {
        try transition(id: id, allowedDirection: .outgoing, to: .deliveredToTelegram,
                       acceptedFrom: [.pending, .failed, .deliveredToTelegram])
    }

    @discardableResult
    public mutating func markFailed(id: String) throws -> FamilyMessage {
        try transition(id: id, allowedDirection: .outgoing, to: .failed,
                       acceptedFrom: [.pending, .failed])
    }

    @discardableResult
    public mutating func retry(id: String) throws -> FamilyMessage {
        try transition(id: id, allowedDirection: .outgoing, to: .pending,
                       acceptedFrom: [.failed, .pending])
    }

    /// Marks an incoming message as seen in tinyBell. It cannot represent an
    /// adult's Telegram read receipt.
    @discardableResult
    public mutating func markRead(id: String) throws -> FamilyMessage {
        try transition(id: id, allowedDirection: .incoming, to: .read,
                       acceptedFrom: [.deliveredToMac, .read])
    }

    private mutating func transition(id: String,
                                     allowedDirection: FamilyMessageDirection,
                                     to newStatus: FamilyMessageStatus,
                                     acceptedFrom: Set<FamilyMessageStatus>) throws -> FamilyMessage {
        guard let index = storedMessages.firstIndex(where: { $0.id == id }) else {
            throw FamilyMessageStoreError.messageNotFound
        }
        let current = storedMessages[index]
        guard current.direction == allowedDirection else {
            throw FamilyMessageStoreError.wrongDirection
        }
        guard acceptedFrom.contains(current.status) else {
            throw FamilyMessageStoreError.invalidTransition
        }
        guard current.status != newStatus else { return current }
        var nextMessages = storedMessages
        let updated = current.withStatus(newStatus)
        nextMessages[index] = updated
        try commit(messages: nextMessages, drafts: storedDrafts)
        return updated
    }

    private mutating func commit(messages: [FamilyMessage], drafts: [FamilyMessageDraft]) throws {
        try Self.persist(messages: messages, drafts: drafts, to: fileURL)
        storedMessages = messages
        storedDrafts = drafts
    }

    private static func persist(messages: [FamilyMessage], drafts: [FamilyMessageDraft], to fileURL: URL) throws {
        let archive = FamilyMessageArchive(version: archiveVersion,
                                           messages: chronological(messages),
                                           drafts: drafts.sorted { $0.recipient.rawValue < $1.recipient.rawValue })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do {
            data = try encoder.encode(archive)
        } catch {
            throw FamilyMessageStoreError.storageFailure
        }

        let manager = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        let temporaryURL = directory.appendingPathComponent(".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: temporaryURL, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporaryURL.path)
            if manager.fileExists(atPath: fileURL.path) {
                _ = try manager.replaceItemAt(fileURL, withItemAt: temporaryURL,
                                              backupItemName: nil, options: [])
            } else {
                try manager.moveItem(at: temporaryURL, to: fileURL)
            }
        } catch {
            try? manager.removeItem(at: temporaryURL)
            throw FamilyMessageStoreError.storageFailure
        }
    }

    private static func validate(_ archive: FamilyMessageArchive,
                                 maxMessagesPerRecipient: Int) throws {
        var ids = Set<String>()
        var counts: [FamilyRecipient: Int] = [:]
        for message in archive.messages {
            try validateID(message.id)
            try validateText(message.text)
            guard ids.insert(message.id).inserted,
                  status(message.status, fits: message.direction) else {
                throw FamilyMessageStoreError.invalidArchive
            }
            counts[message.recipient, default: 0] += 1
        }
        guard FamilyRecipient.allCases.allSatisfy({ (counts[$0] ?? 0) <= maxMessagesPerRecipient }) else {
            throw FamilyMessageStoreError.invalidArchive
        }

        var draftedRecipients = Set<FamilyRecipient>()
        for draft in archive.drafts {
            try validateText(draft.text)
            guard draftedRecipients.insert(draft.recipient).inserted else {
                throw FamilyMessageStoreError.invalidArchive
            }
        }
    }

    private static func status(_ status: FamilyMessageStatus, fits direction: FamilyMessageDirection) -> Bool {
        switch (direction, status) {
        case (.outgoing, .pending), (.outgoing, .deliveredToTelegram), (.outgoing, .failed),
             (.incoming, .deliveredToMac), (.incoming, .read): return true
        default: return false
        }
    }

    private static func trim(_ messages: inout [FamilyMessage],
                             recipient: FamilyRecipient,
                             limit: Int) throws {
        while messages.filter({ $0.recipient == recipient }).count > limit {
            let evictable = messages.enumerated()
                .filter { $0.element.recipient == recipient && $0.element.status.canBeEvicted }
                .min { lhs, rhs in
                    if lhs.element.createdAt != rhs.element.createdAt {
                        return lhs.element.createdAt < rhs.element.createdAt
                    }
                    return lhs.element.id < rhs.element.id
                }
            guard let index = evictable?.offset else {
                throw FamilyMessageStoreError.storeFull(recipient: recipient)
            }
            messages.remove(at: index)
        }
    }

    private static func chronological(_ messages: [FamilyMessage]) -> [FamilyMessage] {
        messages.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id < $1.id
        }
    }

    private static func validateID(_ id: String) throws {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == id, id.utf8.count <= 128 else {
            throw FamilyMessageStoreError.invalidID
        }
    }

    private static func validateText(_ text: String) throws {
        guard !isBlank(text) else { throw FamilyMessageStoreError.blankText }
        guard text.count <= maxTextCharacters else {
            throw FamilyMessageStoreError.textTooLong(limit: maxTextCharacters)
        }
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private struct FamilyMessageArchive: Codable {
    let version: Int
    let messages: [FamilyMessage]
    let drafts: [FamilyMessageDraft]
}
