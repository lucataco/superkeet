import XCTest
@testable import Superkeet

final class InteractionRiskTests: XCTestCase {
    func testDestructiveHintOnInteractionsAlwaysRequiresReview() {
        for name in ["click", "double_click", "right_click", "type_text", "press_key", "hotkey", "scroll", "drag", "set_value"] {
            XCTAssertEqual(MCPToolRiskClassifier.risk(for: MCPToolAnnotations(destructiveHint: true), name: name), .destructive, name)
            XCTAssertTrue(ActionApprovalPolicy.autoApprove.requiresApproval(for: .destructive), name)
            XCTAssertTrue(ActionApprovalPolicy.readOnlyAuto.requiresApproval(for: .mutating), name)
        }
    }

    func testDestructiveHintStillWinsForRealDeletions() {
        for name in ["kill_app", "delete_file", "close_window", "run_process", ""] {
            XCTAssertEqual(MCPToolRiskClassifier.risk(for: MCPToolAnnotations(destructiveHint: true), name: name), .destructive, name)
        }
    }

    func testReadOnlyHintCannotOverrideDestructiveActions() {
        XCTAssertEqual(MCPToolRiskClassifier.risk(for: MCPToolAnnotations(readOnlyHint: true, destructiveHint: true), name: "click"), .destructive)
        for name in ["send_message", "purchase", "delete_file", "grant_access"] {
            XCTAssertEqual(MCPToolRiskClassifier.risk(for: .init(readOnlyHint: true), name: name), .destructive)
        }
    }
}
