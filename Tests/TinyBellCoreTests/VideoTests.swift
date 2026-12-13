import XCTest
@testable import TinyBellCore

// The video call (docs/intercom-protocol.md, "Video"). The consent rules are
// pinned here on the pure model: the child's camera opens only in a live call,
// only through `setCamera`, and no received signal can reach it.

final class VideoSignalTests: XCTestCase {
    private func json(_ s: IntercomSignal) throws -> String {
        String(data: try s.encode(), encoding: .utf8) ?? ""
    }

    func testVideoAndFrameWireFormat() throws {
        // Exactly the shapes the protocol document and the phone page use.
        XCTAssertEqual(try json(.video(true)), #"{"video":{"_0":true}}"#)
        XCTAssertEqual(try json(.video(false)), #"{"video":{"_0":false}}"#)
        XCTAssertEqual(try json(.frame(jpg: "AAAA")), #"{"frame":{"jpg":"AAAA"}}"#)
    }
    func testPhoneMessagesDecode() throws {
        let video = try IntercomSignal.decode(Data(#"{"video":{"_0":false}}"#.utf8))
        XCTAssertEqual(video, .video(false))
        // JSON.stringify leaves "/" alone; Swift may write "\/". Both must read the same.
        let plain = try IntercomSignal.decode(Data(#"{"frame":{"jpg":"/9j/4AAQ"}}"#.utf8))
        let escaped = try IntercomSignal.decode(Data(#"{"frame":{"jpg":"\/9j\/4AAQ"}}"#.utf8))
        XCTAssertEqual(plain, .frame(jpg: "/9j/4AAQ"))
        XCTAssertEqual(escaped, plain)
    }
    func testNewSignalsRoundTrip() throws {
        for s: IntercomSignal in [.video(true), .video(false), .frame(jpg: "QUJD")] {
            XCTAssertEqual(try IntercomSignal.decode(s.encode()), s)
        }
    }
    func testMalformedVideoMessagesAreRejected() {
        for text in [#"{"video":{}}"#, #"{"video":{"_0":"yes"}}"#, #"{"frame":{}}"#, #"{"frame":{"jpg":5}}"#] {
            XCTAssertThrowsError(try IntercomSignal.decode(Data(text.utf8)), text)
        }
    }
    func testAFrameNeverPrintsItsPicture() {
        // main.swift logs every signal it sends and receives; a log must not hold frames.
        let picture = String(repeating: "QUJD", count: 100)
        let text = "\(IntercomSignal.frame(jpg: picture))"
        XCTAssertEqual(text, "frame(400 bytes)")
        XCTAssertFalse(text.contains("QUJD"))
        XCTAssertEqual("\(IntercomSignal.video(true))", "video(true)")
        XCTAssertEqual("\(IntercomSignal.request(from: .parent))", "request(from: parent)")
    }
}

final class VideoConsentTests: XCTestCase {
    func testCameraStartsOff() {
        let s = IntercomSession()
        XCTAssertFalse(s.cameraOn)
        XCTAssertFalse(s.cameraIsOpen)
    }
    func testCameraNeedsALiveCall() {
        var s = IntercomSession()
        XCTAssertFalse(s.setCamera(true))              // idle
        s.request(from: .parent)
        XCTAssertFalse(s.setCamera(true))              // ringing: a video call is not yet a camera
        XCTAssertFalse(s.cameraIsOpen)
        s.decline()
        XCTAssertFalse(s.setCamera(true))              // ended
        XCTAssertFalse(s.cameraIsOpen)
    }
    func testAcceptDoesNotTurnTheCameraOn() {
        var s = IntercomSession()
        s.request(from: .parent)
        s.accept()
        XCTAssertEqual(s.state, .live)
        XCTAssertFalse(s.cameraIsOpen)                 // accepting is not choosing the camera
    }
    func testChildTurnsTheCameraOnAndOffInALiveCall() {
        var s = IntercomSession()
        s.request(from: .parent); s.accept()
        XCTAssertTrue(s.setCamera(true))
        XCTAssertTrue(s.cameraIsOpen)
        XCTAssertTrue(s.setCamera(false))
        XCTAssertFalse(s.cameraIsOpen)
    }
    func testNoReceivedSignalTurnsTheCameraOn() {
        var s = IntercomSession()
        XCTAssertFalse(s.apply(.video(true)))          // idle
        s.apply(.request(from: .parent))
        XCTAssertFalse(s.apply(.video(true)))          // ringing
        s.apply(.accept)
        XCTAssertFalse(s.apply(.video(true)))          // live: the parent's camera is not ours
        XCTAssertFalse(s.apply(.frame(jpg: "QUJD")))
        XCTAssertFalse(s.cameraOn)
        XCTAssertFalse(s.cameraIsOpen)
        XCTAssertEqual(s.state, .live)                 // and the call itself is untouched
    }
    func testReceivedVideoNeverTurnsOffTheChildsCameraEither() {
        var s = IntercomSession()
        s.request(from: .child); s.accept(); s.setCamera(true)
        XCTAssertFalse(s.apply(.video(false)))
        XCTAssertTrue(s.cameraIsOpen)                  // only the child's tap changes it
    }
    func testHangUpClosesTheCamera() {
        var s = IntercomSession()
        s.request(from: .parent); s.accept(); s.setCamera(true)
        XCTAssertTrue(s.hangUp())
        XCTAssertFalse(s.cameraOn)
        XCTAssertFalse(s.cameraIsOpen)
    }
    func testRemoteHangUpClosesTheCamera() {
        // Peer offline and a lost relay link reach the session as a hang up signal.
        var s = IntercomSession()
        s.apply(.request(from: .parent)); s.apply(.accept); s.setCamera(true)
        XCTAssertTrue(s.apply(.hangUp))
        XCTAssertFalse(s.cameraIsOpen)
    }
    func testResetClosesTheCamera() {
        var s = IntercomSession()
        s.request(from: .parent); s.accept(); s.setCamera(true)
        s.reset()
        XCTAssertEqual(s.state, .idle)
        XCTAssertFalse(s.cameraOn)
        s.request(from: .parent); s.accept()           // the next call starts with the camera off
        XCTAssertFalse(s.cameraIsOpen)
    }
    func testCameraAndMicAreIndependent() {
        var s = IntercomSession()
        s.request(from: .parent); s.accept()
        s.setCamera(true)
        XCTAssertFalse(s.micIsOpen)                    // the camera never opens the mic
        s.setTalking(true)
        XCTAssertTrue(s.micIsOpen)
        s.setCamera(false)
        XCTAssertTrue(s.micIsOpen)                     // and turning it off leaves push-to-talk alone
        s.setTalking(false)
        XCTAssertFalse(s.micIsOpen)
    }
    // Any order of any received signals, mixed with the child's own camera taps and
    // hang ups: the camera is never on outside a live call, and received signals alone
    // never turn it on.
    func testRandomSequencesKeepTheCameraInsideALiveCall() {
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(n))
        }
        let received: [IntercomSignal] = [
            .request(from: .parent), .request(from: .child), .accept, .decline, .talk(true), .talk(false),
            .video(true), .video(false), .frame(jpg: "QUJD"), .hangUp,
        ]
        for _ in 0..<300 {
            var s = IntercomSession()
            var tapped = false                         // the child has used their own camera button in this call
            for _ in 0..<40 {
                switch next(14) {
                case 0..<9:
                    let signal = received[next(received.count)]
                    if s.apply(signal), signal == .hangUp || signal == .decline { tapped = false }   // only when it took effect
                case 9:
                    if s.setCamera(true) { tapped = true }
                case 10: s.setCamera(false)
                case 11: s.hangUp(); tapped = false
                case 12: s.reset(); tapped = false
                default: if case .ended = s.state { s.reset(); tapped = false }
                }
                if s.cameraOn { XCTAssertEqual(s.state, .live) }
                if s.cameraIsOpen { XCTAssertTrue(tapped, "the camera opened without the child's own tap") }
            }
        }
    }
    func testTheNewSignalsLeaveTheMicRulesAlone() {
        var s = IntercomSession()
        s.apply(.request(from: .parent)); s.apply(.accept)
        s.apply(.video(true)); s.apply(.frame(jpg: "QUJD"))
        XCTAssertFalse(s.micIsOpen)
        XCTAssertFalse(s.talking)
    }
}

final class VideoFrameTests: XCTestCase {
    private func b64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }

    func testAcceptsAJPEG() {
        let jpeg: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46]
        XCTAssertEqual(VideoFrame.jpeg(fromBase64: b64(jpeg)), Data(jpeg))
    }
    func testRejectsWhatIsNotAJPEG() {
        XCTAssertNil(VideoFrame.jpeg(fromBase64: b64([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])))   // PNG
        XCTAssertNil(VideoFrame.jpeg(fromBase64: b64([0xFF, 0xD8, 0xFF])))                      // no body
        XCTAssertNil(VideoFrame.jpeg(fromBase64: ""))
        XCTAssertNil(VideoFrame.jpeg(fromBase64: "not base64 !!"))
    }
    func testRejectsAPictureThatIsTooBig() {
        let big = [UInt8](repeating: 0xFF, count: VideoFrame.maxJPEGBytes + 1)
        XCTAssertNil(VideoFrame.jpeg(fromBase64: b64([0xFF, 0xD8, 0xFF] + big)))
        let edge = [UInt8](repeating: 0x00, count: VideoFrame.maxJPEGBytes - 3)
        XCTAssertNotNil(VideoFrame.jpeg(fromBase64: b64([0xFF, 0xD8, 0xFF] + edge)))
    }
    func testRejectsTextBeyondTheLimit() {
        XCTAssertNil(VideoFrame.jpeg(fromBase64: String(repeating: "A", count: VideoFrame.maxTextBytes + 4)))
    }
}

final class FramePacerTests: XCTestCase {
    func testFirstPictureAlwaysPasses() {
        var p = FramePacer()
        XCTAssertTrue(p.admit(at: 100.0))
    }
    func testAThirtyFpsCameraYieldsAboutSix() {
        var p = FramePacer()
        var passed = 0
        for k in 0..<90 where p.admit(at: Double(k) / 30) { passed += 1 }   // three seconds
        XCTAssertTrue((17...19).contains(passed), "passed \(passed)")
    }
    func testAFasterCameraIsHeldToTheSameRate() {
        var p = FramePacer()
        var passed = 0
        for k in 0..<180 where p.admit(at: Double(k) / 60) { passed += 1 }
        XCTAssertTrue((17...22).contains(passed), "passed \(passed)")
    }
    func testNothingPassesTooSoon() {
        var p = FramePacer()
        XCTAssertTrue(p.admit(at: 0))
        XCTAssertFalse(p.admit(at: 0.05))
        XCTAssertFalse(p.admit(at: 0.10))
        XCTAssertTrue(p.admit(at: 0.17))
    }
    func testResetStartsAgain() {
        var p = FramePacer()
        XCTAssertTrue(p.admit(at: 5))
        XCTAssertFalse(p.admit(at: 5.01))
        p.reset()
        XCTAssertTrue(p.admit(at: 5.02))
    }
    func testAStampThatIsNotANumberIsNeverUsed() {
        var p = FramePacer()
        XCTAssertFalse(p.admit(at: .nan))
        XCTAssertFalse(p.admit(at: .infinity))
        XCTAssertTrue(p.admit(at: 1))                  // and it did not poison the pacer
        XCTAssertFalse(p.admit(at: 1.05))
    }
    func testAClockThatJumpsBackStartsAgain() {
        var p = FramePacer()
        XCTAssertTrue(p.admit(at: 500))
        XCTAssertTrue(p.admit(at: 3))                  // a new capture session restarted its clock
        XCTAssertFalse(p.admit(at: 3.05))
    }
}
