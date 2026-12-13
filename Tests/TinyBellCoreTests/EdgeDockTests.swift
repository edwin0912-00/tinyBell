import XCTest
#if canImport(CoreGraphics)
import CoreGraphics
#endif
@testable import TinyBellCore
final class EdgeDockTests: XCTestCase {
    func testRightAndLeftKeepPanelInsideVisibleFrame() {
        let a = CGRect(x: 100, y: 60, width: 1440, height: 820)
        let r = EdgeDock.frame(size: CGSize(width: 42, height: 66), in: a, side: .right, centerY: -500)
        XCTAssertEqual(r.maxX, a.maxX); XCTAssertEqual(r.minY, a.minY)
        let l = EdgeDock.frame(size: CGSize(width: 288, height: 400), in: a, side: .left, centerY: 4000)
        XCTAssertEqual(l.minX, a.minX); XCTAssertEqual(l.maxY, a.maxY)
        XCTAssertEqual(EdgeDock.nearest(to: r, in: a), .right)
        XCTAssertEqual(EdgeDock.nearest(to: l, in: a), .left)
    }
    func testIdleEdgeHandleDisappearsAndExpandedCardFolds() {
        XCTAssertFalse(EdgeDock.visible(collapsed: true, covered: false, pointerNear: false, briefHint: false))
        XCTAssertTrue(EdgeDock.visible(collapsed: true, covered: false, pointerNear: true, briefHint: false))
        XCTAssertTrue(EdgeDock.visible(collapsed: false, covered: false, pointerNear: false, briefHint: false))
        XCTAssertFalse(EdgeDock.visible(collapsed: false, covered: true, pointerNear: true, briefHint: true))
        XCTAssertTrue(EdgeDock.shouldFold(collapsed: false, pointerInside: false, idleSeconds: 7))
        XCTAssertFalse(EdgeDock.shouldFold(collapsed: false, pointerInside: true, idleSeconds: 50))
    }
    func testBrowserReminderRecognizesRegisteredBrowsersAndExcludesConfiguredCompanionApps() {
        XCTAssertTrue(BrowserReminderRule.matches(bundleID: "com.apple.Safari"))
        XCTAssertTrue(BrowserReminderRule.matches(bundleID: "com.google.Chrome.beta"))
        XCTAssertTrue(BrowserReminderRule.matches(bundleID: "other.browser", registeredBrowsers: ["other.browser"]))
        XCTAssertFalse(BrowserReminderRule.matches(bundleID: "com.example.media",
                                                   registeredBrowsers: ["com.example.media"],
                                                   excludedBundleIDs: ["COM.EXAMPLE.MEDIA"]))
        XCTAssertFalse(BrowserReminderRule.matches(bundleID: "com.apple.finder"))
    }
}
