import XCTest
@testable import TinyBellCore

final class CommandTests: XCTestCase {
    func testMessageRoundTrip() throws {
        let c = Command.message(text: "Come to dinner")
        XCTAssertEqual(try Command.decode(c.encode()), c)
    }
    func testBrightnessRoundTrip() throws {
        let c = Command.brightness(0.4)
        XCTAssertEqual(try Command.decode(c.encode()), c)
    }
    func testStatusRoundTrip() throws {
        XCTAssertEqual(try Command.decode(Command.status.encode()), .status)
    }
}

final class StateTests: XCTestCase {
    func testDefaults() {
        let s = DeviceState()
        XCTAssertTrue(s.online)
        XCTAssertEqual(s.battery, -1)
        XCTAssertFalse(s.locked)
        XCTAssertNil(s.lockText)
    }
    func testRoundTrip() throws {
        let s = DeviceState(online: true, battery: 80, locked: true, lockText: "Stop", internetBlocked: true, overlayTheme: "bedtime")
        let back = try JSONDecoder().decode(DeviceState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
    }
}

final class PresetTests: XCTestCase {
    func testLoadTwoPresets() throws {
        let json = """
        [
          {"name":"Dinner","commands":[{"lock":{"text":"Come eat"}},{"mute":{"_0":true}}]},
          {"name":"Bedtime","commands":[{"blockInternet":{"_0":true}}]}
        ]
        """
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("presets-\(UUID()).json")
        try json.data(using: .utf8)!.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let presets = try Preset.load(from: url)
        XCTAssertEqual(presets.map { $0.name }, ["Dinner", "Bedtime"])
        XCTAssertEqual(presets[0].commands.count, 2)
        XCTAssertEqual(presets[1].commands, [Command.blockInternet(true)])
    }
}

final class OverlayStateTests: XCTestCase {
    func testStartsHidden() {
        XCTAssertEqual(OverlayState().screen, .hidden)
    }
    func testLockThenUnlock() {
        var s = OverlayState()
        XCTAssertTrue(s.apply(.lock(text: "Dinner time")))
        XCTAssertEqual(s.screen, .locked(text: "Dinner time"))
        XCTAssertTrue(s.isLocked)
        XCTAssertTrue(s.apply(.unlock))
        XCTAssertEqual(s.screen, .hidden)
        XCTAssertFalse(s.isLocked)
    }
    func testMessageShowsAndChildCanDismiss() {
        var s = OverlayState()
        XCTAssertTrue(s.apply(.message(text: "Ask an adult")))
        XCTAssertEqual(s.screen, .message(text: "Ask an adult"))
        XCTAssertTrue(s.childDismiss())
        XCTAssertEqual(s.screen, .hidden)
    }
    func testLockOutranksMessageAndChildCannotDismiss() {
        var s = OverlayState()
        s.apply(.lock(text: "Locked"))
        XCTAssertFalse(s.apply(.message(text: "ignored while locked")))
        XCTAssertEqual(s.screen, .locked(text: "Locked"))
        XCTAssertFalse(s.childDismiss())
        XCTAssertTrue(s.isLocked)
    }
    func testRingDoesNotChangeOverlay() {
        var s = OverlayState()
        s.apply(.message(text: "hi"))
        XCTAssertFalse(s.apply(.ring))
        XCTAssertEqual(s.screen, .message(text: "hi"))
    }
    func testSyncLockFromDaemonSnapshot() {
        var s = OverlayState()
        XCTAssertTrue(s.syncLock(from: DeviceState(locked: true, lockText: "Bedtime")))
        XCTAssertEqual(s.screen, .locked(text: "Bedtime"))
        // A daemon snapshot with no lock text still locks.
        XCTAssertTrue(s.syncLock(from: DeviceState(locked: true, lockText: nil)))
        XCTAssertEqual(s.screen, .locked(text: ""))
        XCTAssertTrue(s.syncLock(from: DeviceState(locked: false)))
        XCTAssertEqual(s.screen, .hidden)
    }
    func testSyncLockLeavesMessageAlone() {
        var s = OverlayState()
        s.apply(.message(text: "Ask an adult"))
        XCTAssertFalse(s.syncLock(from: DeviceState(locked: false)))
        XCTAssertEqual(s.screen, .message(text: "Ask an adult"))
    }
}

final class IntercomSessionTests: XCTestCase {
    func testStartsIdleMicClosed() {
        let s = IntercomSession()
        XCTAssertEqual(s.state, .idle)
        XCTAssertFalse(s.talking)
        XCTAssertFalse(s.micIsOpen)
    }
    func testFullAcceptedFlow() {
        var s = IntercomSession()
        XCTAssertTrue(s.request(from: .parent))
        XCTAssertEqual(s.state, .ringing(from: .parent))
        XCTAssertFalse(s.micIsOpen)              // ringing never opens the mic
        XCTAssertTrue(s.accept())
        XCTAssertEqual(s.state, .live)
        XCTAssertTrue(s.setTalking(true))
        XCTAssertTrue(s.micIsOpen)               // open only after accept + PTT
        XCTAssertTrue(s.setTalking(false))
        XCTAssertFalse(s.micIsOpen)
        XCTAssertTrue(s.hangUp())
        XCTAssertEqual(s.state, .ended)
        XCTAssertFalse(s.micIsOpen)
    }
    func testDeclineNeverGoesLiveOrOpensMic() {
        var s = IntercomSession()
        s.request(from: .parent)
        XCTAssertTrue(s.decline())
        XCTAssertEqual(s.state, .ended)
        XCTAssertFalse(s.setTalking(true))       // cannot talk after decline
        XCTAssertFalse(s.micIsOpen)
    }
    func testTalkingIgnoredWhenNotLive() {
        var s = IntercomSession()
        XCTAssertFalse(s.setTalking(true))       // idle
        XCTAssertFalse(s.micIsOpen)
        s.request(from: .child)
        XCTAssertFalse(s.setTalking(true))       // ringing
        XCTAssertFalse(s.micIsOpen)
    }
    func testHangUpClosesMic() {
        var s = IntercomSession()
        s.request(from: .child); s.accept(); s.setTalking(true)
        XCTAssertTrue(s.micIsOpen)
        s.hangUp()
        XCTAssertFalse(s.micIsOpen)              // hang up always closes the mic
        XCTAssertFalse(s.talking)
    }
    func testResetReturnsToIdle() {
        var s = IntercomSession()
        s.request(from: .parent); s.accept(); s.hangUp()
        s.reset()
        XCTAssertEqual(s.state, .idle)
    }
    func testCannotRequestWhileLive() {
        var s = IntercomSession()
        s.request(from: .parent); s.accept()
        XCTAssertFalse(s.request(from: .child))  // no new call over a live one
        XCTAssertEqual(s.state, .live)
    }
}

final class IntercomSignalTests: XCTestCase {
    func testEachSignalRoundTrips() throws {
        let signals: [IntercomSignal] = [
            .request(from: .parent), .request(from: .child),
            .accept, .decline, .talk(true), .talk(false), .hangUp,
        ]
        for s in signals {
            XCTAssertEqual(try IntercomSignal.decode(s.encode()), s)
        }
    }
    func testApplyDrivesTheAcceptedFlow() {
        var s = IntercomSession()
        XCTAssertTrue(s.apply(.request(from: .parent)))
        XCTAssertEqual(s.state, .ringing(from: .parent))
        XCTAssertTrue(s.apply(.accept))
        XCTAssertEqual(s.state, .live)
        XCTAssertTrue(s.apply(.talk(true)))
        XCTAssertTrue(s.micIsOpen)                 // mic opens only after accept + talk
        XCTAssertTrue(s.apply(.hangUp))
        XCTAssertFalse(s.micIsOpen)
    }
    func testApplyTalkInIdleNeverOpensMic() {
        var s = IntercomSession()
        XCTAssertFalse(s.apply(.talk(true)))       // a stray talk signal is ignored
        XCTAssertFalse(s.micIsOpen)
        s.apply(.request(from: .child))
        XCTAssertFalse(s.apply(.talk(true)))       // and ignored while only ringing
        XCTAssertFalse(s.micIsOpen)
    }
    func testApplyDeclineClosesTheCall() {
        var s = IntercomSession()
        s.apply(.request(from: .parent))
        XCTAssertTrue(s.apply(.decline))
        XCTAssertEqual(s.state, .ended)
        XCTAssertFalse(s.micIsOpen)
    }
}

final class PerimeterTests: XCTestCase {
    func testThemeMapMatchesOwnerApproved() {
        XCTAssertEqual(Theme.bedtime.perimeter, .neon)
        XCTAssertEqual(Theme.dinner.perimeter, .chase)
        XCTAssertEqual(Theme.message.perimeter, .sparkle)
        XCTAssertEqual(Theme.read.perimeter, .ants)
        XCTAssertEqual(Theme.stop.perimeter, .fire)
        XCTAssertEqual(Theme.ring.perimeter, .rainbow)
        XCTAssertEqual(Theme.unlock.perimeter, .sparkle)
        XCTAssertEqual(Theme.plain.perimeter, .none)
    }
    func testEveryThemeHasAStyle() {
        for theme in Theme.allCases {
            XCTAssertNotNil(PerimeterStyle(rawValue: theme.perimeter.rawValue))
        }
    }
    func testResolvePrefersNamedTheme() {
        XCTAssertEqual(PerimeterStyle.resolve(screen: .locked(text: "x"), theme: "dinner"), .chase)
    }
    func testResolveFallsBackByScreen() {
        XCTAssertEqual(PerimeterStyle.resolve(screen: .locked(text: "x"), theme: nil), .neon)
        XCTAssertEqual(PerimeterStyle.resolve(screen: .message(text: "x"), theme: nil), .sparkle)
        XCTAssertEqual(PerimeterStyle.resolve(screen: .hidden, theme: nil), .none)
    }
    func testResolveIgnoresUnknownTheme() {
        XCTAssertEqual(PerimeterStyle.resolve(screen: .message(text: "x"), theme: "bogus"), .sparkle)
    }
}

final class ClampTests: XCTestCase {
    func testClampUnitInRange() {
        XCTAssertEqual(clampUnit(0.5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(clampUnit(0.0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(clampUnit(1.0), 1.0, accuracy: 1e-9)
    }
    func testClampUnitBelowAndAbove() {
        XCTAssertEqual(clampUnit(-0.3), 0.0, accuracy: 1e-9)
        XCTAssertEqual(clampUnit(1.7), 1.0, accuracy: 1e-9)
    }
    func testClampUnitNaNBecomesZero() {
        XCTAssertEqual(clampUnit(Double.nan), 0.0, accuracy: 1e-9)
    }
}

final class EventLogTests: XCTestCase {
    func testSeqGrowsAndNewerFilters() {
        var log = EventLog()
        log.append(.ring); log.append(.volume(0.5)); log.append(.message(text: "hi"))
        XCTAssertEqual(log.events.map { $0.seq }, [1, 2, 3])
        XCTAssertEqual(EventLog.newer(than: 1, in: log.events).map { $0.command }, [.volume(0.5), .message(text: "hi")])
        XCTAssertTrue(EventLog.newer(than: 3, in: log.events).isEmpty)
    }
    func testCapacityKeepsNewestAndSeq() {
        var log = EventLog(capacity: 2)
        for _ in 0..<5 { log.append(.ring) }
        XCTAssertEqual(log.events.map { $0.seq }, [4, 5])
        XCTAssertEqual(log.lastSeq, 5)
    }
    func testOldSnapshotWithoutEventsDecodes() throws {
        let old = #"{"online":true,"battery":-1,"locked":false,"internetBlocked":false}"#
        XCTAssertNil(try JSONDecoder().decode(DeviceState.self, from: Data(old.utf8)).events)
    }
}

final class HTTPTests: XCTestCase {
    let raw = "POST /cmd?x=1 HTTP/1.1\r\nHost: a\r\nX-TinyBell-Token: abc\r\nContent-Length: 13\r\n\r\n{\"unlock\":{}}"
    func testParsesHeadPathAndBody() {
        let r = parseHTTPRequest(Data(raw.utf8))
        XCTAssertEqual(r?.method, "POST")
        XCTAssertEqual(r?.path, "/cmd")
        XCTAssertEqual(r?.headers["x-tinybell-token"], "abc")
        XCTAssertEqual(r?.body, Data("{\"unlock\":{}}".utf8))
    }
    func testIncompleteBodyWaits() {
        let short = "POST /cmd HTTP/1.1\r\nContent-Length: 50\r\n\r\n{}"
        XCTAssertNil(parseHTTPRequest(Data(short.utf8)))
    }
    func testTokenCheck() {
        let r = parseHTTPRequest(Data(raw.utf8))!
        XCTAssertTrue(tokenMatches(r, "abc"))
        XCTAssertFalse(tokenMatches(r, "abd"))
        XCTAssertFalse(tokenMatches(r, ""))          // no token file = deny all
    }
    func testUnlockBodyDecodes() throws {
        XCTAssertEqual(try Command.decode(Data("{\"unlock\":{}}".utf8)), .unlock)
    }
}

final class IPCTests: XCTestCase {
    func testUnprivilegedPeerMayOnlyReadStatus() {
        XCTAssertTrue(allowsUnprivileged(.status))
        XCTAssertFalse(allowsUnprivileged(.unlock))
        XCTAssertFalse(allowsUnprivileged(.lock(text: "x")))
        XCTAssertFalse(allowsUnprivileged(.blockInternet(false)))
    }
    func testStatusRoundTripOverSocket() throws {
        let path = NSTemporaryDirectory() + "tb-\(UUID().uuidString.prefix(8)).sock"
        let server = IPCServer(path: path)
        let expected = DeviceState(online: true, battery: 55, locked: false)
        server.onCommand = { _ in expected }
        try server.start()
        let t = Thread { server.acceptOnce() }
        t.start()
        // Give the accept loop a moment to block on accept().
        var reply: DeviceState?
        for _ in 0..<50 {
            if let r = try? IPCClient(path: path).send(.status) { reply = r; break }
            usleep(20_000)
        }
        server.stop()
        XCTAssertEqual(reply, expected)
    }
}
