import XCTest
@testable import Superkeet

final class AccessibilityGrantRecoveryTests: XCTestCase {
    func testResetIsOfferedOnlyAfterAVisitToSettingsThatDidNotHelp() {
        var tracker = StaleGrantTracker()
        tracker.noteReturned(granted: false)
        XCTAssertFalse(tracker.offersReset, "never sent to System Settings yet")

        tracker.noteOpenedSettings()
        XCTAssertFalse(tracker.offersReset, "still there")
        tracker.noteReturned(granted: false)
        XCTAssertTrue(tracker.offersReset)
    }

    func testAGrantOrAResetStartsOver() {
        var tracker = StaleGrantTracker()
        tracker.noteOpenedSettings()
        tracker.noteReturned(granted: false)
        tracker.noteReturned(granted: true)
        XCTAssertEqual(tracker, StaleGrantTracker())

        tracker.noteOpenedSettings()
        tracker.noteReturned(granted: false)
        tracker.noteReset()
        XCTAssertFalse(tracker.offersReset)
        tracker.noteReturned(granted: false)
        XCTAssertFalse(tracker.offersReset, "a reset needs a new visit before it is offered again")
    }

    func testResetTouchesOnlySuperkeetsAccessibilityEntry() throws {
        var launched: [(URL, [String])] = []
        try AccessibilityGrantReset.run(bundleIdentifier: "com.superkeet.app") { executable, arguments in
            launched.append((executable, arguments))
            return 0
        }
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.0.path, "/usr/bin/tccutil")
        XCTAssertEqual(launched.first?.1, ["reset", "Accessibility", "com.superkeet.app"])
    }

    func testResetFailuresAreReportedAndNothingRunsWithoutABundleIdentifier() {
        for missing in [nil, ""] as [String?] {
            XCTAssertThrowsError(try AccessibilityGrantReset.run(bundleIdentifier: missing) { _, _ in
                XCTFail("must not launch without a bundle identifier")
                return 0
            }) { XCTAssertEqual($0 as? AccessibilityGrantResetError, .noBundleIdentifier) }
        }
        XCTAssertThrowsError(try AccessibilityGrantReset.run(bundleIdentifier: "com.superkeet.app") { _, _ in 70 }) {
            XCTAssertEqual($0 as? AccessibilityGrantResetError, .failed(status: 70))
        }
        XCTAssertThrowsError(try AccessibilityGrantReset.run(bundleIdentifier: "com.superkeet.app") { _, _ in
            throw CocoaError(.fileNoSuchFile)
        }) { error in
            guard case .couldNotRun = error as? AccessibilityGrantResetError else { return XCTFail("\(error)") }
        }
    }
}
