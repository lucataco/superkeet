import XCTest
@testable import Superkeet

final class EngineStartupPollingTests: XCTestCase {
    func testTheFirstSecondIsPolledCloselyThenItBacksOff() {
        XCTAssertEqual(ParakeetService.startupPollInterval(elapsed: .zero), .milliseconds(20))
        XCTAssertEqual(ParakeetService.startupPollInterval(elapsed: .milliseconds(999)), .milliseconds(20))
        XCTAssertEqual(ParakeetService.startupPollInterval(elapsed: .seconds(1)), .milliseconds(100))
        XCTAssertEqual(ParakeetService.startupPollInterval(elapsed: .seconds(15)), .milliseconds(100))
    }
}
