import XCTest
@testable import Superkeet

@MainActor
final class ActionSteeringTests: XCTestCase {
    private actor Window: ShowMeObserving, WindowActing {
        var controls: [ShowMeControl]
        private(set) var pressed: [Int] = []

        init(count: Int = 2) {
            controls = (1...count).map { id in
                ShowMeControl(id: id, label: "Private Example", role: "AXButton",
                              frame: CGRect(x: id * 100, y: 20, width: 60, height: 20))
            }
        }

        func capture() {}
        func find(_ request: ShowMeRequest) -> [ShowMeControl] { controls }
        func refresh(_ selected: [ShowMeControl]) -> [ShowMeControl] {
            selected.compactMap { item in controls.first { $0.id == item.id } }
        }
        func perform(_ action: WindowAction, on control: ShowMeControl, revision: UInt64) throws {
            try Task.checkCancellation()
            guard controls.contains(control) else { throw ShowMeError.changed }
            pressed.append(control.id)
        }
        func move() { controls[0].frame.origin.y += 40 }
        func disable() { controls[0].enabled = false }
        func closeMenu() { controls[0].menu = "File" }
    }

    private final class Executor: NativeActionExecuting {
        var calls: [NativeOpenAction] = []
        func execute(_ action: NativeOpenAction) async throws -> String {
            calls.append(action)
            return "done"
        }
    }

    @MainActor
    private final class Fixture {
        let settings = AppSettings.shared
        let enabled = AppSettings.shared.actionsEnabled
        let policy = AppSettings.shared.actionApprovalPolicy
        let logging = AppSettings.shared.actionAuditEnabled
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".log")
        let approvals = ActionApprovalController()
        let executor = Executor()
        let window: Window
        var stopped = 0
        var pid: pid_t = 131313
        lazy var guide = ShowMeController(frontmost: { [weak self] in self?.pid },
                                         makeObserver: { [window] _ in window }, interval: .milliseconds(5))
        lazy var audit = ActionAuditStore(fileURL: file)
        lazy var router = ActionToolRouter(approvals: approvals, audit: audit, nativeExecutor: executor)
        lazy var agent = AgentSessionController(router: router, plannerFactory: { XCTFail("Unexpected planning"); return nil },
            intentRouterFactory: { XCTFail("Unexpected model call"); return nil },
            resolveApp: { name in
                guard let app = ["Notes", "Safari", "TextEdit"].first(where: { $0.lowercased() == name.lowercased() }) else { return nil }
                return URL(fileURLWithPath: "/fixture/\(app).app")
            }, isAppRunning: { _ in true }, audit: audit, isListeningSessionActive: { true }, guidance: guide,
            approvals: approvals, stopListening: { [weak self] in self?.stopped += 1 })

        init(count: Int = 2) {
            window = Window(count: count)
            settings.actionsEnabled = true
            settings.actionApprovalPolicy = .alwaysAsk
            settings.actionAuditEnabled = true
        }

        func close() {
            agent.cancel()
            audit.clear()
            settings.actionsEnabled = enabled
            settings.actionApprovalPolicy = policy
            settings.actionAuditEnabled = logging
        }
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else {
            XCTFail("Timed out waiting for the expected state", file: file, line: line)
            throw ActionExecutionError.timedOut
        }
    }

    func testControlsAreWholeUtterancesOutsideDictation() {
        let chrome = URL(fileURLWithPath: "/fixture/Google Chrome.app")
        XCTAssertTrue(AppResolver.matchesInstalledName("Chrome", url: chrome))
        XCTAssertFalse(AppResolver.matchesInstalledName("crown", url: chrome))
        XCTAssertEqual(ActionSteering.parse("Hey, please wait."), .wait)
        XCTAssertEqual(ActionSteering.parse("Stop All!"), .stop)
        XCTAssertEqual(ActionSteering.parse("Actually, use Safari."), .useApp("Safari"))
        XCTAssertEqual(ActionSteering.parse("Use Notes instead"), .useApp("Notes"))
        XCTAssertEqual(ActionSteering.parse("the second one"), .choose(2))
        XCTAssertEqual(ActionSteering.parse("Number 5"), .choose(5))
        XCTAssertEqual(ActionSteering.parse("The other one."), .other)
        XCTAssertEqual(ActionSteering.parse("Click it."), .press)
        for text in ["type “stop”", "write wait", "type actually use Safari", "“click it”", "stop playing",
                     "wait for me", "actually use Safari then open Notes", "click it and open Notes", "search for the other one", "pause music"] {
            XCTAssertNil(ActionSteering.parse(text), text)
        }
    }

    func testClickNeedsOneSelectionAndFreshReviewEvenOnAutoApprove() async throws {
        let f = Fixture()
        defer { f.close() }
        f.settings.actionApprovalPolicy = .autoApprove
        f.agent.handleCommand("Show me the Export button")
        try await wait { f.guide.state.controls.count == 2 }
        let old = f.guide.generation
        f.agent.handleCommand("Click it")
        XCTAssertNil(f.approvals.pending)
        XCTAssertNotNil(f.guide.hint)
        f.agent.handleCommand("The second one")
        try await wait { f.guide.state.controls.map(\.id) == [2] }
        f.agent.handleCommand("Click it", handoff: SpeculativeHandoff(guidanceGeneration: old))
        XCTAssertFalse(f.agent.isRunning)
        f.agent.handleCommand("Click it")
        try await wait { f.approvals.pending != nil }
        let first = try XCTUnwrap(f.approvals.pending)
        XCTAssertEqual(first.tool.observedTarget, "Private Example")
        XCTAssertTrue(first.tool.requiresReview)
        f.agent.handleCommand("The other one")
        try await wait { f.guide.state.controls.map(\.id) == [1] }
        XCTAssertNil(f.approvals.pending)
        f.agent.handleCommand("Press it")
        try await wait { f.approvals.pending != nil }
        let second = try XCTUnwrap(f.approvals.pending)
        f.approvals.resolve(.approve, requestID: first.id)
        XCTAssertEqual(f.approvals.pending?.id, second.id)
        f.agent.handleCommand("Click it")
        XCTAssertEqual(f.approvals.pendingCount, 1)
        f.approvals.resolve(.approve, requestID: second.id)
        try await wait { !f.agent.isRunning }
        let pressed = await f.window.pressed
        XCTAssertEqual(pressed, [1])
        XCTAssertEqual(f.guide.state, .idle)
        XCTAssertTrue(f.executor.calls.isEmpty)
        XCTAssertEqual(f.audit.entries().last?.toolName, "press_control")
        XCTAssertFalse(try String(contentsOf: f.file, encoding: .utf8).contains("Private Example"))
        f.agent.handleCommand("Click it")
        XCTAssertFalse(f.agent.isRunning)
        XCTAssertNil(f.approvals.pending)
    }

    func testAmbiguousCorrectionShowsTheOriginalChoicesAgain() async throws {
        let f = Fixture(count: 3)
        defer { f.close() }
        f.agent.handleCommand("Where is Export?")
        try await wait { f.guide.state.controls.count == 3 }
        f.agent.handleCommand("Number 2")
        try await wait { f.guide.state.controls.map(\.id) == [2] }
        f.agent.handleCommand("The other one")
        try await wait { f.guide.state.controls.count == 3 }
        XCTAssertNotNil(f.guide.hint)
        f.agent.handleCommand("Click it")
        XCTAssertNil(f.approvals.pending)
    }

    func testUnknownReplacementInvalidatesApprovalWithoutLaunchingAnything() async throws {
        let f = Fixture()
        defer { f.close() }
        f.agent.handleCommand("Open Notes")
        try await wait { f.approvals.pending != nil }
        let old = try XCTUnwrap(f.approvals.pending)
        f.agent.handleCommand("Actually use Safary")
        f.approvals.resolve(.approve, requestID: old.id)
        guard case .failed = f.agent.phase else { return XCTFail("Expected an unknown app") }
        XCTAssertNil(f.approvals.pending)
        XCTAssertTrue(f.executor.calls.isEmpty)
    }

    func testTypedReplyIsBoundToTheVisibleQuestionAndCannotStartArbitraryWork() async throws {
        let f = Fixture()
        defer { f.close() }
        f.agent.handleCommand("Show me the Export button")
        try await wait { f.guide.state.controls.count == 2 }
        let question = f.guide.generation
        f.guide.editFollowUp(true, generation: question)
        XCTAssertTrue(ActionHUDWindowController.Visibility(typingFollowUp: f.guide.typingFollowUp, guidance: f.guide.state).wantsKeyboard)
        f.agent.submitGuidanceReply("open Notes", generation: question)
        XCTAssertFalse(f.agent.isRunning)
        XCTAssertNotNil(f.guide.hint)
        f.agent.submitGuidanceReply("the first one", generation: question)
        try await wait { f.guide.state.controls.map(\.id) == [1] }
        XCTAssertFalse(f.guide.typingFollowUp)
        f.agent.submitGuidanceReply("the other one", generation: f.guide.generation)
        try await wait { f.guide.state.controls.map(\.id) == [2] }
        f.agent.submitGuidanceReply("click it", generation: question)
        XCTAssertFalse(f.agent.isRunning)
        f.agent.submitGuidanceReply("click it", generation: f.guide.generation)
        try await wait { f.approvals.pending != nil }
        f.approvals.resolve(.deny)
        try await wait { !f.agent.isRunning }
        let pressed = await f.window.pressed
        XCTAssertTrue(pressed.isEmpty)
    }

    func testPendingPressExpiresOnMovementFocusInputDenialAndSessionExit() async throws {
        for change in ["move", "focus", "input", "deny", "exit", "wait", "stop"] {
            let f = Fixture(count: 1)
            defer { f.close() }
            f.agent.handleCommand("Where is Export?")
            try await wait { f.guide.state.controls.count == 1 }
            f.agent.handleCommand("Click it")
            try await wait { f.approvals.pending != nil }
            let request = try XCTUnwrap(f.approvals.pending)
            switch change {
            case "move": await f.window.move()
            case "focus": f.pid += 1
            case "input":
                UserInputActivity.shared.noteInput()
                f.approvals.resolve(.approve, requestID: request.id)
            case "deny": f.approvals.resolve(.deny, requestID: request.id)
            case "exit": f.agent.forgetCarriedContext()
            default: f.agent.handleCommand(change)
            }
            try await wait { f.approvals.pending == nil && !f.agent.isRunning }
            f.approvals.resolve(.approve, requestID: request.id)
            let pressed = await f.window.pressed
            XCTAssertTrue(pressed.isEmpty, change)
            XCTAssertEqual(f.stopped, change == "stop" ? 1 : 0)
            XCTAssertTrue(f.guide.state.controls.isEmpty, change)
        }
    }

    func testDisabledAndClosedMenuHintsNeverBecomePressTargets() async throws {
        for menu in [true, false] {
            let f = Fixture(count: 1)
            defer { f.close() }
            if menu { await f.window.closeMenu() } else { await f.window.disable() }
            f.agent.handleCommand("Where is Export?")
            try await wait { f.guide.state.controls.count == 1 }
            f.agent.handleCommand("Click it")
            XCTAssertFalse(f.agent.isRunning)
            XCTAssertNil(f.approvals.pending)
            XCTAssertNotNil(f.guide.hint)
        }
    }

    func testCorrectionRedirectsOnlyUnsentURLAndSubsequentCommandsStillQueue() async throws {
        let f = Fixture()
        defer { f.close() }
        f.agent.handleCommand("Open example.com in Chrome")
        try await wait { f.approvals.pending != nil }
        let first = try XCTUnwrap(f.approvals.pending)
        f.agent.handleCommand("Actually use Safari")
        try await wait { f.approvals.pending != nil }
        let replacement = try XCTUnwrap(f.approvals.pending)
        XCTAssertNotEqual(first.id, replacement.id)
        XCTAssertEqual(replacement.tool.toolName, "open_url")
        XCTAssertTrue(replacement.argumentsJSON.contains("Safari"))
        XCTAssertTrue(replacement.argumentsJSON.contains("example.com"))
        f.approvals.resolve(.approve, requestID: first.id)
        XCTAssertTrue(f.executor.calls.isEmpty)
        f.agent.handleCommand("Open Notes")
        XCTAssertEqual(f.agent.queuedCommands, ["Open Notes"])
        f.approvals.resolve(.approve, requestID: replacement.id)
        try await wait { f.approvals.pending?.tool.toolName == "open_app" }
        f.approvals.resolve(.approve)
        try await wait { !f.agent.isRunning }
        XCTAssertEqual(f.executor.calls.count, 2)
        guard case .openURL(let url, "Safari") = f.executor.calls.first else { return XCTFail("Wrong browser") }
        XCTAssertEqual(url.host, "example.com")
        XCTAssertEqual(f.executor.calls.last, .openApp(name: "Notes"))
    }

    func testWaitDiscardsAFullQueueAndCancelsThePendingPlan() async throws {
        let f = Fixture()
        defer { f.close() }
        f.agent.handleCommand("Open Notes then open Safari")
        try await wait { f.approvals.pendingPlan != nil }
        let plan = try XCTUnwrap(f.approvals.pendingPlan)
        for _ in 0..<AgentSessionController.maximumQueuedCommands { f.agent.handleCommand("Open TextEdit") }
        f.agent.handleCommand("Wait")
        f.approvals.resolvePlan(.approveAll, requestID: plan.id)
        XCTAssertNil(f.approvals.pendingPlan)
        XCTAssertTrue(f.approvals.grants.isEmpty)
        XCTAssertTrue(f.agent.queuedCommands.isEmpty)
        XCTAssertFalse(f.agent.isRunning)
        XCTAssertTrue(f.executor.calls.isEmpty)
        XCTAssertEqual(f.stopped, 0)
    }
}
