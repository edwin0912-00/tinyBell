import Foundation
import XCTest
@testable import TinyBellCore

final class PolicyStoreTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tinybell-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func lockedPolicy(_ date: Date) -> PersistedPolicy {
        PersistedPolicy(manualLock: PolicyLock(text: "Dinner", actor: "authorized-parent",
                                               changedAt: date.timeIntervalSince1970),
                        timerEnd: date.addingTimeInterval(900).timeIntervalSince1970,
                        timerText: "Time ended",
                        schedule: [ScheduleItem(id: "bed", kind: "lock", text: "Sleep",
                                                days: [1, 2, 3, 4, 5, 6, 7], start: "21:00", end: "07:00")],
                        scheduleHolders: ["bed"])
    }

    func testSaveAndReloadPreservesManualTimerAndScheduleOwnership() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = PolicyStore(directoryURL: directory)

        let saved = try store.save(lockedPolicy(now), at: now)
        XCTAssertEqual(saved.revision, 1)
        XCTAssertEqual(saved.manualLock?.actor, "authorized-parent")
        XCTAssertEqual(saved.timerEnd, now.addingTimeInterval(900).timeIntervalSince1970)
        XCTAssertEqual(saved.scheduleHolders, ["bed"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("policy.json").path)[.posixPermissions] as? NSNumber, 0o600)

        let relaunched = PolicyStore(directoryURL: directory)
        guard case .existing(let restored) = relaunched.load() else {
            return XCTFail("expected the committed policy to load")
        }
        XCTAssertEqual(restored, saved)
    }

    func testMissingPolicyFilesAfterInitializationRequireRecovery() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = PolicyStore(directoryURL: directory)
        _ = try store.save(lockedPolicy(now), at: now)
        _ = try store.save(lockedPolicy(now.addingTimeInterval(1)), at: now.addingTimeInterval(1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("policy.initialized").path))

        try FileManager.default.removeItem(at: directory.appendingPathComponent("policy.json"))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("policy.json.bak"))

        let relaunched = PolicyStore(directoryURL: directory)
        guard case .recoveryRequired = relaunched.load() else {
            return XCTFail("initialized policy with both copies missing must not be treated as fresh")
        }
        XCTAssertThrowsError(try relaunched.save(PersistedPolicy()))
    }

    func testValidBackupRecoversCorruptPrimary() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = PolicyStore(directoryURL: directory)
        let first = try store.save(lockedPolicy(now), at: now)
        _ = try store.save(PersistedPolicy(), at: now.addingTimeInterval(1))

        try Data("{ broken".utf8).write(to: directory.appendingPathComponent("policy.json"))
        let relaunched = PolicyStore(directoryURL: directory)
        guard case .recovered(let restored) = relaunched.load() else {
            return XCTFail("expected validated backup recovery")
        }
        XCTAssertEqual(restored.manualLock, first.manualLock)
        XCTAssertEqual(restored.timerEnd, first.timerEnd)
        XCTAssertEqual(restored.scheduleHolders, first.scheduleHolders)
        XCTAssertEqual(restored.revision, first.revision + 1)
        let promoted = try Data(contentsOf: directory.appendingPathComponent("policy.json"))
        XCTAssertEqual(try JSONDecoder().decode(PersistedPolicy.self, from: promoted), restored)
    }

    func testUnlockedBackupRecoversLockedForParentReview() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = PolicyStore(directoryURL: directory)
        _ = try store.save(PersistedPolicy(), at: now)
        _ = try store.save(PersistedPolicy(manualLock: PolicyLock(text: "Parent lock", actor: "authorized-parent",
                                                                  changedAt: now.timeIntervalSince1970)),
                           at: now.addingTimeInterval(1))
        try Data("{ broken".utf8).write(to: directory.appendingPathComponent("policy.json"))

        guard case .recovered(let restored) = PolicyStore(directoryURL: directory).load() else {
            return XCTFail("expected backup recovery")
        }
        XCTAssertEqual(restored.manualLock?.actor, "policy-recovery")
        XCTAssertTrue(restored.manualLock?.text.contains("parent review") == true)
    }

    func testTwoCorruptCopiesRequireExplicitRecovery() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("bad primary".utf8).write(to: directory.appendingPathComponent("policy.json"))
        try Data("bad backup".utf8).write(to: directory.appendingPathComponent("policy.json.bak"))

        let store = PolicyStore(directoryURL: directory)
        guard case .recoveryRequired = store.load() else {
            return XCTFail("corrupt policy must fail closed")
        }
        XCTAssertThrowsError(try store.save(PersistedPolicy()))
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("policy.json"), encoding: .utf8), "bad primary")
        let recovered = try store.recoverToLockedPolicy(at: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(recovered.manualLock?.actor, "local-administrator")
        guard case .existing(let reloaded) = store.load() else {
            return XCTFail("explicit local recovery should restore a readable locked policy")
        }
        XCTAssertEqual(reloaded, recovered)
        XCTAssertFalse((try FileManager.default.contentsOfDirectory(atPath: directory.path))
            .filter { $0.contains(".corrupt-") }.isEmpty)
    }

    func testWriteFailureDoesNotAdvanceCommittedRevision() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocker = root.appendingPathComponent("not-a-directory")
        try Data("file".utf8).write(to: blocker)
        let store = PolicyStore(directoryURL: blocker.appendingPathComponent("state"))

        XCTAssertThrowsError(try store.save(PersistedPolicy(manualLock: PolicyLock(text: "Dinner",
                                                                                     actor: "authorized-parent",
                                                                                     changedAt: 1))))
        guard case .fresh = store.load() else { return XCTFail("failed first save must not create policy") }
    }

    func testManualLockAndTimerLockAreDistinctFromScheduleOwner() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let record = PersistedPolicy(manualLock: PolicyLock(text: "Parent lock", actor: "authorized-parent",
                                                            changedAt: now.timeIntervalSince1970),
                                     timerLock: PolicyLock(text: "Timer ended", actor: "timer",
                                                           changedAt: now.timeIntervalSince1970),
                                     schedule: [ScheduleItem(id: "school", kind: "lock", text: "School",
                                                             days: [1], start: "08:00", end: "09:00")],
                                     scheduleHolders: ["school"])
        let saved = try PolicyStore(directoryURL: directory).save(record, at: now)

        guard case .existing(let restored) = PolicyStore(directoryURL: directory).load() else {
            return XCTFail("expected policy to reload")
        }
        XCTAssertNotNil(restored.manualLock)
        XCTAssertNotNil(restored.timerLock)
        XCTAssertEqual(restored.scheduleHolders, ["school"])
        XCTAssertEqual(restored, saved)
    }
}
