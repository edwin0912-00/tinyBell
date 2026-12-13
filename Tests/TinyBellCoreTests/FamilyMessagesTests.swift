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
        XCTAssertEqual(FamilyRecipient.mama.rawValue, "mama")
        XCTAssertEqual(FamilyRecipient.mama.addressLabel, "Мамі")
        XCTAssertEqual(FamilyRecipient.mama.displayName, "Мама")
        XCTAssertEqual(FamilyRecipient.edwin.rawValue, "edwin")
        XCTAssertEqual(FamilyRecipient.edwin.addressLabel, "Едвіну")
        XCTAssertEqual(FamilyRecipient.edwin.displayName, "Едвін")
    }

    func testPendingMessageAndDraftSurviveRestart() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        var store = try FamilyMessageStore(fileURL: url)
        try store.saveDraft("Я вдома", for: .mama, at: date)
        try store.saveDraft("Окремий чернетковий текст", for: .edwin, at: date)
        let queued = try store.enqueue(id: "out-1", recipient: .mama, text: "Я вдома", at: date)

        XCTAssertEqual(queued.direction, .outgoing)
        XCTAssertEqual(queued.status, .pending)
        XCTAssertNil(store.draft(for: .mama), "successful local queueing clears the sent draft")
        XCTAssertEqual(store.draft(for: .edwin)?.text, "Окремий чернетковий текст")

        let restarted = try FamilyMessageStore(fileURL: url)
        XCTAssertEqual(restarted.messages(for: .mama), [queued])
        XCTAssertEqual(restarted.messages(for: .mama).first?.status.displayLabel,
                       "Збережено на Маку · очікує на доставку")
        XCTAssertEqual(restarted.draft(for: .edwin)?.text, "Окремий чернетковий текст")
    }

    func testIncomingMessageIsUnreadUntilReadAndDuplicateDeliveryPreservesRead() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        let received = try store.receive(id: "in-1", recipient: .edwin, text: "Як справи?",
                                         at: Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertEqual(received.direction, .incoming)
        XCTAssertEqual(received.status, .deliveredToMac)

        let read = try store.markRead(id: "in-1")
        XCTAssertEqual(read.status, .read)
        XCTAssertEqual(try store.receive(id: "in-1", recipient: .edwin, text: "Як справи?"), read)

        let restarted = try FamilyMessageStore(fileURL: url)
        XCTAssertEqual(restarted.messages(for: .edwin).first?.status, .read)
        XCTAssertEqual(restarted.messages(for: .edwin).first?.status.displayLabel,
                       "Прочитано в tinyBell")
    }

    func testDeliveryFailureRetryAndLateAcknowledgementDoNotRegressStatus() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        _ = try store.enqueue(id: "out-1", recipient: .mama, text: "Привіт")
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
        let first = try store.enqueue(id: "same", recipient: .mama, text: "Тут")
        XCTAssertEqual(try store.enqueue(id: "same", recipient: .mama, text: "Тут"), first)
        XCTAssertEqual(store.allMessages.count, 1)

        XCTAssertThrowsError(try store.enqueue(id: "same", recipient: .mama, text: "Інший текст")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .duplicateID)
        }
        XCTAssertThrowsError(try store.receive(id: "same", recipient: .mama, text: "Тут")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .duplicateID)
        }
        XCTAssertEqual(store.allMessages, [first])
    }

    func testRecipientFilteringKeepsConversationsSeparate() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        _ = try store.enqueue(id: "mama-1", recipient: .mama, text: "Тільки мамі")
        _ = try store.enqueue(id: "edwin-1", recipient: .edwin, text: "Тільки Едвіну")

        XCTAssertEqual(store.messages(for: .mama).map(\.text), ["Тільки мамі"])
        XCTAssertEqual(store.messages(for: .edwin).map(\.text), ["Тільки Едвіну"])
        XCTAssertEqual(store.allMessages.count, 2)
    }

    func testWrongDirectionStatusChangesAreRejected() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        _ = try store.enqueue(id: "out-1", recipient: .mama, text: "Привіт")
        _ = try store.receive(id: "in-1", recipient: .edwin, text: "Відповідь")

        XCTAssertThrowsError(try store.markRead(id: "out-1")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .wrongDirection)
        }
        XCTAssertThrowsError(try store.markDeliveredToTelegram(id: "in-1")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .wrongDirection)
        }
        XCTAssertEqual(store.messages(for: .mama).first?.status, .pending)
        XCTAssertEqual(store.messages(for: .edwin).first?.status, .deliveredToMac)
    }

    func testTextValidationUsesCharacterLimitAndRejectsBlankMessages() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url)
        let atLimit = String(repeating: "я", count: FamilyMessageStore.maxTextCharacters)
        XCTAssertEqual(try store.enqueue(id: "max", recipient: .mama, text: atLimit).text.count, 2_000)
        XCTAssertThrowsError(try store.enqueue(id: "too-long", recipient: .mama,
                                                text: atLimit + "я")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError,
                           .textTooLong(limit: FamilyMessageStore.maxTextCharacters))
        }
        XCTAssertThrowsError(try store.enqueue(id: "blank", recipient: .mama, text: " \n\t ")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .blankText)
        }
        XCTAssertEqual(store.allMessages.count, 1)
    }

    func testPendingAndUnreadMessagesTakePriorityOverSettledHistoryInIPC() throws {
        let url = newURL()
        defer { removeStore(at: url) }
        var store = try FamilyMessageStore(fileURL: url, maxMessagesPerRecipient: 10)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let pending = try store.enqueue(id: "pending", recipient: .mama, text: "Чекає",
                                        at: start)
        let settled = try store.enqueue(id: "settled", recipient: .mama, text: "Старе доставлене",
                                        at: start.addingTimeInterval(1))
        _ = try store.markDeliveredToTelegram(id: settled.id)
        let unread = try store.receive(id: "unread", recipient: .edwin, text: "Нова відповідь",
                                       at: start.addingTimeInterval(2))
        let history = try store.enqueue(id: "history", recipient: .edwin,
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
        _ = try store.enqueue(id: "pending", recipient: .mama, text: "Не втрачати")
        XCTAssertThrowsError(try store.enqueue(id: "blocked", recipient: .mama, text: "Черга повна")) { error in
            XCTAssertEqual(error as? FamilyMessageStoreError, .storeFull(recipient: .mama))
        }
        XCTAssertEqual(store.messages(for: .mama).map(\.id), ["pending"])

        _ = try store.markDeliveredToTelegram(id: "pending")
        _ = try store.enqueue(id: "next", recipient: .mama, text: "Нове")
        XCTAssertEqual(store.messages(for: .mama).map(\.id), ["next"])
    }

    func testFailedPersistenceLeavesInMemoryStateUnchanged() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("family-message-blocker-\(UUID().uuidString)")
        let blockerData = Data("keep this file".utf8)
        try blockerData.write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("messages.json")
        var store = try FamilyMessageStore(fileURL: url)

        XCTAssertThrowsError(try store.enqueue(id: "cannot-save", recipient: .mama, text: "Приватний текст")) { error in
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
        let outgoing = try store.enqueue(id: "out", recipient: .mama, text: "Привіт")
        let incoming = try store.receive(id: "in", recipient: .edwin, text: "Привіт")

        XCTAssertEqual(outgoing.status, .pending)
        XCTAssertEqual(incoming.status, .deliveredToMac)
        XCTAssertNotEqual(outgoing.status, .read)
        XCTAssertNotEqual(incoming.status, .deliveredToTelegram)
    }
}
