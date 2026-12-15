import AppKit
import SwiftUI
import XCTest
@testable import Superkeet

/// AX handles stand in for nodes in a simulated document, web form and menu bar.
private struct WindowFixture: ShowMeAXReading {
    struct State {
        var trusted = true
        var secure = false
        var disabled = false
        var menuAttached = true
        var duplicates = false
        var delayed = false
        var ignoreWrite = false
        var focus: pid_t?
        var text: [pid_t: String] = [3: "original", 4: "second", 5: ""]
        var scroll = 0.4
        var presses: [pid_t] = []
        var writes = 0
        var valueReads = 0
        var traversals = 0
        var window: pid_t = 2
    }

    let state = OSAllocatedUnfairLockBox(State())
    var trusted: Bool { state.value.trusted }
    var observer: ShowMeObserver { ShowMeObserver(pid: 1, reader: self, dispatch: apply) }

    private func id(_ element: AXUIElement) -> pid_t {
        var node: pid_t = 0
        AXUIElementGetPid(element, &node)
        return node
    }

    func apply(_ element: AXUIElement, _ mutation: ShowMeObserver.Mutation, pid: pid_t, revision: UInt64) {
        let node = id(element)
        state.mutate { current in
            current.writes += 1
            guard !current.ignoreWrite else { return }
            switch mutation {
            case .press: current.presses.append(node)
            case .focus: current.focus = node
            case .replace(let text): current.text[node] = text
            case .scroll(let next): current.scroll = next
            }
        }
    }

    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        attributes(element, [name])[name] as AnyObject?
    }

    func attributes(_ element: AXUIElement, _ keys: [String]) -> [String: Any] {
        let node = id(element)
        let snapshot = state.value
        let names: [pid_t: String] = [3: "Name", 4: "Name", 6: "Save", 10: "File", 12: "Export…", 13: "Save Copy"]
        let roles: [pid_t: String] = [2: "AXWindow", 3: "AXTextField", 4: "AXTextField", 5: "AXTextArea",
                                      6: "AXButton", 7: "AXScrollArea", 8: "AXScrollBar", 9: "AXMenuBar",
                                      10: "AXMenuBarItem", 11: "AXMenu", 12: "AXMenuItem", 13: "AXButton"]
        var origin = CGPoint(x: -900, y: node == 10 ? 0 : CGFloat(node * 30))
        var size = node == 2 ? CGSize(width: 700, height: 600) : CGSize(width: 110, height: 22)
        var fields: [String: Any] = ["AXFocusedWindow": AXUIElementCreateApplication(snapshot.window),
                                     "AXWindow": AXUIElementCreateApplication(2), "AXEnabled": !snapshot.disabled,
                                     "AXFocused": snapshot.focus == node, "AXMenuBar": AXUIElementCreateApplication(9)]
        fields["AXPosition"] = AXValueCreate(.cgPoint, &origin)
        fields["AXSize"] = AXValueCreate(.cgSize, &size)
        fields["AXTitle"] = names[node]
        fields["AXRole"] = roles[node]
        if node == 3, snapshot.secure { fields["AXSubrole"] = "AXSecureTextField" }
        if node == 7 { fields["AXVerticalScrollBar"] = AXUIElementCreateApplication(8) }
        if keys.contains("AXValue") {
            state.mutate { $0.valueReads += 1 }
            if node == 8 { fields["AXValue"] = snapshot.scroll } else { fields["AXValue"] = snapshot.text[node] }
        }
        return fields.filter { keys.contains($0.key) }
    }

    func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        let node = id(element)
        if node == 2 { state.mutate { $0.traversals += 1 } }
        let snapshot = state.value
        if node == 2, snapshot.delayed, snapshot.traversals == 1 { return [] }
        let tree: [pid_t: [pid_t]] = [2: [3, 5, 6, 7, 13] + (snapshot.duplicates ? [4] : []),
                                      7: [8], 9: [10], 10: [11], 11: snapshot.menuAttached ? [12] : []]
        return (tree[node] ?? []).prefix(limit).map(AXUIElementCreateApplication)
    }
}

@MainActor
final class WindowActionTests: XCTestCase {
    func testExplicitWindowActionsNeverRunOnPartialSpeechOrInsideDictation() throws {
        let examples: [(String, WindowAction)] = [
            ("Please open the File menu.", .openMenu), ("Choose Export from the File menu", .choose(menu: "File")),
            ("Click the Save button", .press), ("Focus the Name field", .focus),
            ("Fill the Name field with “Ada  Lovelace”.", .fill("Ada  Lovelace")),
            ("Fill Name with One and then open Maps!", .fill("One and then open Maps!")),
            ("Scroll down", .scroll(.down)), ("Scroll to the top", .scroll(.top))
        ]
        let installed = URL(fileURLWithPath: "/fixture/File Menu.app")
        for (phrase, expected) in examples {
            XCTAssertEqual(ShowMeRequest.windowCommand(phrase)?.action, expected)
            XCTAssertNil(ShowMeRequest(typed: phrase).action)
            var detector = SpeculativeStepDetector(environment: .init(resolveApp: { _ in installed }, isRunning: { _ in true }, allows: { _ in true }))
            var launch = SpeculativeIntentDetector(environment: .init(resolveApp: { _ in installed }, installedNames: { [] }, isRunning: { _ in true }))
            let partial = PartialTranscript(text: phrase, isFinal: true, sequence: 1)
            XCTAssertTrue(detector.observe(partial, launchedApp: nil).isEmpty)
            XCTAssertNil(launch.observe(partial))
        }
        for other in ["type scroll up", "open Notes", "show me the Name field", "click Save in Notes",
                      "scroll down in the active tab", "open File menu then click Save", "read this", "click it"] {
            XCTAssertNil(ShowMeRequest.windowCommand(other), other)
        }
        XCTAssertFalse(ShowMeRequest.defersEarlyActions("Type click the save button"))
        XCTAssertFalse(ShowMeRequest.defersEarlyActions("Search for the File menu"))
        XCTAssertEqual(ShowMeRequest(visibleText: "Open File menu").query, "Open File menu")
        XCTAssertFalse(WindowAction.validValue("a\nb"))
        XCTAssertFalse(WindowAction.validValue(String(repeating: "a", count: 501)))
    }

    private func locate(_ phrase: String, using observer: ShowMeObserver) async throws -> (WindowAction, ShowMeControl) {
        try await observer.capture()
        let request = try XCTUnwrap(ShowMeRequest.windowCommand(phrase))
        let matches = try await observer.find(request)
        XCTAssertEqual(matches.count, 1, phrase)
        let refreshed = try await observer.refresh(matches)
        return (try XCTUnwrap(request.action), try XCTUnwrap(refreshed.first))
    }

    func testDocumentFocusFillButtonAndMenuUseExactOriginalHandles() async throws {
        let window = WindowFixture()
        for command in ["Focus the Document field", "Fill Document with Draft", "Click the Save button",
                        "Open the File menu", "Choose Export from File"] {
            let observer = window.observer
            let (operation, control) = try await locate(command, using: observer)
            XCTAssertLessThan(control.frame.minX, 0)
            try await observer.perform(operation, on: control, revision: UserInputActivity.shared.actionRevision)
        }
        XCTAssertEqual(window.state.value.focus, 5)
        XCTAssertEqual(window.state.value.text[5], "Draft")
        XCTAssertEqual(window.state.value.presses, [6, 10, 12])
        XCTAssertEqual(window.state.value.writes, 5)
    }

    func testScrollUsesNormalizedVerticalPositionAndStopsAtEdges() async throws {
        let window = WindowFixture()
        for (phrase, expected) in [("Scroll down", 0.55), ("Scroll up", 0.4), ("Scroll to the bottom", 1), ("Scroll to top", 0)] {
            let observer = window.observer
            let (operation, control) = try await locate(phrase, using: observer)
            try await observer.perform(operation, on: control, revision: UserInputActivity.shared.actionRevision)
            XCTAssertEqual(window.state.value.scroll, expected, accuracy: 0.001)
        }
        let observer = window.observer
        let (operation, control) = try await locate("scroll up", using: observer)
        do {
            try await observer.perform(operation, on: control, revision: UserInputActivity.shared.actionRevision)
            XCTFail("Expected an edge")
        } catch ShowMeError.boundary { }
        XCTAssertEqual(window.state.value.writes, 4)
    }

    func testRejectsChangedFieldScrollbarMenuWindowAndPermissionBeforeDispatch() async throws {
        for change in ["value", "scroll", "menu", "secure", "window", "permission", "disabled"] {
            let window = WindowFixture()
            let observer = window.observer
            let command = change == "scroll" ? "Scroll down" : change == "menu" ? "Choose Export from File" : "Fill Name with Ada"
            let (operation, control) = try await locate(command, using: observer)
            window.state.mutate {
                switch change {
                case "value": $0.text[3] = "external edit"
                case "scroll": $0.scroll = 0.2
                case "menu": $0.menuAttached = false
                case "secure": $0.secure = true
                case "window": $0.window = 23
                case "permission": $0.trusted = false
                default: $0.disabled = true
                }
            }
            do {
                try await observer.perform(operation, on: control, revision: UserInputActivity.shared.actionRevision)
                XCTFail("Expected refusal for \(change)")
            } catch is ShowMeError { }
            XCTAssertEqual(window.state.value.writes, 0)
        }
    }

    func testSecureFieldsAreNeverReadAndUnconfirmedWritesAreNeverRetried() async throws {
        let window = WindowFixture()
        let observer = window.observer
        try await observer.capture()
        window.state.mutate { $0.secure = true }
        let controls = try await observer.find(XCTUnwrap(ShowMeRequest.windowCommand("Fill Name with Ada")))
        XCTAssertTrue(controls.isEmpty)
        XCTAssertEqual(window.state.value.valueReads, 0)
        window.state.mutate { $0.secure = false; $0.ignoreWrite = true }
        let (operation, control) = try await locate("Fill Name with Ada", using: observer)
        do {
            try await observer.perform(operation, on: control, revision: UserInputActivity.shared.actionRevision)
            XCTFail("The field did not change")
        } catch ShowMeError.unconfirmed { }
        XCTAssertEqual(window.state.value.writes, 1)
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = ContinuousClock.now + .seconds(4)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else {
            XCTFail("Expected fixture state", file: file, line: line)
            throw ActionExecutionError.timedOut
        }
    }

    func testWebFormDelayedDuplicateLabelsAndCorrectionRequireFreshReviewAndKeepAuditPrivate() async throws {
        let window = WindowFixture()
        window.state.mutate { $0.duplicates = true; $0.delayed = true }
        let guide = ShowMeController(frontmost: { 1 }, makeObserver: { _ in window.observer }, interval: .milliseconds(10))
        let approvals = ActionApprovalController()
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let audit = ActionAuditStore(fileURL: path)
        let settings = AppSettings.shared
        let saved = (settings.actionsEnabled, settings.actionApprovalPolicy, settings.actionAuditEnabled)
        settings.actionsEnabled = true
        settings.actionApprovalPolicy = .autoApprove
        settings.actionAuditEnabled = true
        let agent = AgentSessionController(router: ActionToolRouter(approvals: approvals, audit: audit),
                                           plannerFactory: { XCTFail("Unexpected planner"); return nil },
                                           audit: audit, guidance: guide, approvals: approvals)
        defer {
            agent.cancel()
            audit.clear()
            (settings.actionsEnabled, settings.actionApprovalPolicy, settings.actionAuditEnabled) = saved
        }
        agent.handleCommand("Fill the Name field with Private Example")
        try await wait { guide.state.controls.count == 2 }
        XCTAssertNil(approvals.pending)
        XCTAssertEqual(window.state.value.valueReads, 0)
        agent.handleCommand("the second one")
        try await wait { approvals.pending != nil }
        let pending = try XCTUnwrap(approvals.pending)
        XCTAssertEqual(pending.replacementText, "Private Example")
        XCTAssertEqual(pending.argumentsJSON, "{}")
        XCTAssertTrue(pending.tool.requiresReview)
        agent.handleCommand("the other one")
        try await wait { approvals.pending != nil && approvals.pending?.id != pending.id }
        approvals.resolve(.approve, requestID: pending.id)
        XCTAssertEqual(window.state.value.writes, 0)
        approvals.resolve(.approve)
        try await wait { !agent.isRunning }
        XCTAssertEqual(window.state.value.text[3], "Private Example")
        XCTAssertEqual(window.state.value.text[4], "second")
        XCTAssertEqual(window.state.value.writes, 1)
        XCTAssertTrue(window.state.value.presses.isEmpty)
        XCTAssertEqual(audit.entries().last?.toolName, "fill_field")
        XCTAssertFalse(try String(contentsOf: path, encoding: .utf8).contains("Private Example"))

        agent.handleCommand("Focus the Name field")
        agent.handleCommand("Scroll up")
        agent.handleCommand("Click the Save button")
        XCTAssertEqual(agent.queuedCommands, ["Scroll up", "Click the Save button"])
        try await wait { guide.state.controls.count == 2 }
        guide.dismiss()
        try await wait { approvals.pending?.tool.toolName == "scroll_area" }
        approvals.resolve(.deny)
        try await wait { approvals.pending?.tool.toolName == "press_control" }
        approvals.resolve(.deny)
        try await wait { !agent.isRunning }
        XCTAssertTrue(agent.queuedCommands.isEmpty)

        agent.beginShowMeEntry()
        try await wait { guide.state == .entry }
        guide.submitAction("scroll down")
        try await wait { approvals.pending?.tool.toolName == "scroll_area" }
        agent.handleCommand("wait")
        XCTAssertNil(approvals.pending)
        XCTAssertEqual(window.state.value.writes, 1)
    }

    func testVisualLookupNeedsExplicitModeAndNeverDispatches() async throws {
        actor Canvas: ShowMeObserving, WindowActing, WindowTextFinding {
            var scans = 0
            func capture() {}
            func find(_ request: ShowMeRequest) -> [ShowMeControl] { [] }
            func refresh(_ controls: [ShowMeControl]) -> [ShowMeControl] { controls }
            func perform(_ action: WindowAction, on control: ShowMeControl, revision: UInt64) { XCTFail("Pressed a text hint") }
            func findText(_ request: ShowMeRequest) throws -> [ShowMeControl] {
                scans += 1
                if scans == 1 { throw ShowMeError.captureDenied }
                return [ShowMeControl(id: 1, label: request.query, role: "VisualText", frame: CGRect(x: 0, y: 0, width: 40, height: 20))]
            }
        }
        let canvas = Canvas()
        let guide = ShowMeController(frontmost: { 1 }, makeObserver: { _ in canvas })
        defer { guide.dismiss() }
        guide.begin(ShowMeRequest(typed: "Export"))
        try await wait { if case .message = guide.state { return true }; return false }
        let count = await canvas.scans
        XCTAssertEqual(count, 0)
        guide.begin()
        try await wait { guide.state == .entry }
        guide.submitVisual("Export")
        try await wait { guide.state == .message(ShowMeError.captureDenied.localizedDescription) }
        guide.begin()
        try await wait { guide.state == .entry }
        guide.submitVisual("Export")
        try await wait { guide.state.controls.count == 1 }
        XCTAssertNil(guide.prepareAction(.press, expectedPID: nil))
    }

    func testVisualTextOnCustomCanvasIsReadOnlyAndMapsToSecondaryDisplay() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SUPERKEET_RENDER_HUD"] == "1", "Opt in to local Vision recognition")
        let canvas = Text("Export").font(.system(size: 52, weight: .bold)).foregroundStyle(.black)
            .frame(width: 500, height: 200, alignment: .topLeading).padding(30).background(.white)
        let renderer = ImageRenderer(content: canvas)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.cgImage)
        let bounds = CGRect(x: -900, y: -320, width: 560, height: 260)
        let controls = try await WindowTextFinder.matches(ShowMeRequest(typed: "Export"), image: image, bounds: bounds)
        let match = try XCTUnwrap(controls.first)
        XCTAssertTrue(match.isVisualHint)
        XCTAssertFalse(match.canRequestPress)
        XCTAssertFalse(WindowAction.press.accepts(match))
        XCTAssertTrue(bounds.contains(match.frame))
        XCTAssertLessThan(match.frame.midY, bounds.midY)
        XCTAssertLessThan(match.frame.midX, bounds.midX)
    }
}
