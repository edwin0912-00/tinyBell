import XCTest
@testable import TinyBellCore

final class FamilyMessageStoreTests: XCTestCase {
    private func newURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("family-messages-\(UUID().uuidString).json")
    }

    private func removeStore(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    func testRecipientLabelsAndRawValuesAreStable() {
        XCTAssertEqual(FamilyRecipient.parent1.rawValue, "parent1")
        XCTAssertEqual(FamilyRecipient.parent1.addressLabel, "Опікуну 1")
        XCTAssertEqual(FamilyRecipient.parent1.displayName, "Опікун 1")
        XCTAssertEqual(FamilyRecipient.parent2.rawValue, "parent2")
        XCTAssertEqual(FamilyRecipient.parent2.addressLabel, "Опікуну 2")
        XCTAssertEqual(FamilyRecipient.parent2.displayName, "Опікун 2")
    }

    func testPendingMessageAndDraftSurviveRestart() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var store = try FamilyMessageStore(fileURL: url)
        try store.saveDraft("Я вдома", for: .parent1, at: date)
        try store.saveDraft("Окремий чернетковий текст", for: .parent2, at: date)
        let queued = try store.enqueue(id: "out-1", recipient: .parent1, text: "Я вдома", at: date)

        XCTAssertEqual(queued.direction, .outgoing)
        XCTAssertEqual(queued.status, .pending)
        XCTAssertNil(store.draft(for: .parent1), "successful local queueing clears the sent draft")
        XCTAssertEqual(store.draft(for: .parent2)?.text, "Окремий чернетковий текст")

        let restarted = try FamilyMessageStore(fileURL: url)
        XCTAssertEqual(restarted.messages(for: .parent1), [queued])
        XCTAssertEqual(restarted.messages(for: .parent1).first?.status.displayLabel,
                       "Збережено на Маку · очікує на доставку")
        XCTAssertEqual(restarted.draft(for: .parent2)?.text, "Окремий чернетковий текст")
    }

    func testIncomingMessageIsUnreadUntilReadAndDuplicateDeliveryPreservesRead() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        let received = try store.receive(id: "in-1", recipient: .parent2, text: "Як справи?",
                                         at: Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertEqual(received.direction, .incoming)
        XCTAssertEqual(received.status, .deliveredToMac)

        let read = try store.markRead(id: "in-1")
        XCTAssertEqual(read.status, .read)
        XCTAssertEqual(try store.receive(id: "in-1", recipient: .parent2, text: "Як справи?"), read)

        let restarted = try FamilyMessageStore(fileURL: url)
        XCTAssertEqual(restarted.messages(for: .parent2).first?.status, .read)
        XCTAssertEqual(restarted.messages(for: .parent2).first?.status.displayLabel,
                       "Прочитано в tinyBell")
    }

    func testDeliveryFailureRetryAndLateAcknowledgementDoNotRegressStatus() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        _ = try store.enqueue(id: "out-1", recipient: .parent1, text: "Привіт")
        XCTAssertEqual(try store.markFailed(id: "out-1").status, .failed)
        XCTAssertEqual(try store.retry(id: "out-1").status, .pending)
        XCTAssertEqual(try store.markDeliveredToTelegram(id: "out-1").status, .deliveredToTelegram)
        XCTAssertEqual(try store.markDeliveredToTelegram(id: "out-1").status, .deliveredToTelegram)
        XCTAssertThrowsError(try store.markFailed(id: "out-1")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .invalidTransition)
        }
    }

    func testDuplicateIDIsIdempotentOnlyForSameDirectionRecipientAndText() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        let first = try store.enqueue(id: "same", recipient: .parent1, text: "Тут")
        XCTAssertEqual(try store.enqueue(id: "same", recipient: .parent1, text: "Тут"), first)
        XCTAssertEqual(store.allMessages.count, 1)

        XCTAssertThrowsError(try store.enqueue(id: "same", recipient: .parent1, text: "Інший текст")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .duplicateID)
        }
        XCTAssertThrowsError(try store.receive(id: "same", recipient: .parent1, text: "Тут")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .duplicateID)
        }
        XCTAssertEqual(store.allMessages, [first])
    }

    func testRecipientFilteringKeepsConversationsSeparate() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        _ = try store.enqueue(id: "parent1-1", recipient: .parent1, text: "Тільки опікуну 1")
        _ = try store.enqueue(id: "parent2-1", recipient: .parent2, text: "Тільки Опікуну 2")

        XCTAssertEqual(store.messages(for: .parent1).map(\.text), ["Тільки опікуну 1"])
        XCTAssertEqual(store.messages(for: .parent2).map(\.text), ["Тільки Опікуну 2"])
        XCTAssertEqual(store.allMessages.count, 2)
    }

    func testWrongDirectionStatusChangesAreRejected() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        _ = try store.enqueue(id: "out-1", recipient: .parent1, text: "Привіт")
        _ = try store.receive(id: "in-1", recipient: .parent2, text: "Відповідь")

        XCTAssertThrowsError(try store.markRead(id: "out-1")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .wrongDirection)
        }
        XCTAssertThrowsError(try store.markDeliveredToTelegram(id: "in-1")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .wrongDirection)
        }
        XCTAssertEqual(store.messages(for: .parent1).first?.status, .pending)
        XCTAssertEqual(store.messages(for: .parent2).first?.status, .deliveredToMac)
    }

    func testTextValidationUsesCharacterLimitAndRejectsBlankMessages() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        let atLimit = String(repeating: "я", count: FamilyMessageStore.maxTextCharacters)
        XCTAssertEqual(try store.enqueue(id: "max", recipient: .parent1, text: atLimit).text.count, 2_000)
        XCTAssertThrowsError(try store.enqueue(id: "too-long", recipient: .parent1,
                                                text: atLimit + "я")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError,
                           .textTooLong(limit: FamilyMessageStore.maxTextCharacters))
        }
        XCTAssertThrowsError(try store.enqueue(id: "blank", recipient: .parent1, text: " \n\t ")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .blankText)
        }
        XCTAssertEqual(store.allMessages.count, 1)
    }

    func testPendingAndUnreadMessagesTakePriorityOverSettledHistoryInIPC() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url, maxMessagesPerRecipient: 10)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let pending = try store.enqueue(id: "pending", recipient: .parent1, text: "Чекає",
                                        at: start)
        let settled = try store.enqueue(id: "settled", recipient: .parent1, text: "Старе доставлене",
                                        at: start.addingTimeInterval(1))
        _ = try store.markDeliveredToTelegram(id: settled.id)
        let unread = try store.receive(id: "unread", recipient: .parent2, text: "Нова відповідь",
                                       at: start.addingTimeInterval(2))
        let history = try store.enqueue(id: "history", recipient: .parent2,
                                        text: String(repeating: "x", count: 300),
                                        at: start.addingTimeInterval(3))
        _ = try store.markDeliveredToTelegram(id: history.id)

        let expectedActive = [pending, unread]
        let activeBytes = try JSONEncoder().encode(expectedActive).count
        let snapshot = try store.messagesForIPC(maxJSONBytes: activeBytes)

        XCTAssertEqual(snapshot, expectedActive)
        XCTAssertFalse(snapshot.contains { $0.id == "settled" || $0.id == "history" })
    }

    func testCapacityPreservesPendingMessagesAndEvictsOnlySettledHistory() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url, maxMessagesPerRecipient: 1)
        _ = try store.enqueue(id: "pending", recipient: .parent1, text: "Не втрачати")
        XCTAssertThrowsError(try store.enqueue(id: "blocked", recipient: .parent1, text: "Черга повна")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .storeFull(recipient: .parent1))
        }
        XCTAssertEqual(store.messages(for: .parent1).map(\.id), ["pending"])

        _ = try store.markDeliveredToTelegram(id: "pending")
        _ = try store.enqueue(id: "next", recipient: .parent1, text: "Нове")
        XCTAssertEqual(store.messages(for: .parent1).map(\.id), ["next"])
    }

    func testFailedPersistenceLeavesInMemoryStateUnchanged() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("family-message-blocker-\(UUID().uuidString)")
        let blockerData = Data("keep this file".utf8)
        try blockerData.write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("messages.json")
        var store = try FamilyMessageStore(fileURL: url)

        XCTAssertThrowsError(try store.enqueue(id: "cannot-save", recipient: .parent1, text: "Приватний текст")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .storageFailure)
        }
        XCTAssertTrue(store.allMessages.isEmpty)
        XCTAssertEqual(try Data(contentsOf: root), blockerData)
    }

    func testCorruptArchiveIsReportedAndNotOverwritten() throws {
        let url = newURL()
        let corrupt = Data("not-json".utf8)
        try corrupt.write(to: url)
        defer { removeStore(at: url) }

        XCTAssertThrowsError(try FamilyMessageStore(fileURL: url)) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .storageFailure)
        }
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    func testUnreadAndOutgoingDeliveryAreTheOnlyTruthfulReadStates() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        let outgoing = try store.enqueue(id: "out", recipient: .parent1, text: "Привіт")
        let incoming = try store.receive(id: "in", recipient: .parent2, text: "Привіт")

        XCTAssertEqual(outgoing.status, .pending)
        XCTAssertEqual(incoming.status, .deliveredToMac)
        XCTAssertNotEqual(outgoing.status, .read)
        XCTAssertNotEqual(incoming.status, .deliveredToTelegram)
    }
}
