import XCTest
@testable import TinyBellCore

final class FamilyIPCTests: XCTestCase {
    func testChildMayComposeAndReadButCannotImpersonateAdultOrDelivery() throws {
        XCTAssertTrue(allowsUnprivileged(.familySend(id: "a", recipient: .mama, text: "Hi")))
        XCTAssertTrue(allowsUnprivileged(.familyRead(id: "a")))
        XCTAssertFalse(allowsUnprivileged(.familyReceive(id: "a", recipient: .edwin, text: "Hi")))
        XCTAssertFalse(allowsUnprivileged(.familyDelivered(id: "a")))
        XCTAssertFalse(allowsUnprivileged(.unlock))
    }

    func testFamilyCommandsRoundTripWithDistinctRecipients() throws {
        for recipient in FamilyRecipient.allCases {
            let command = Command.familySend(id: "one", recipient: recipient, text: "Привіт")
            XCTAssertEqual(try Command.decode(command.encode()), command)
        }
    }
}
