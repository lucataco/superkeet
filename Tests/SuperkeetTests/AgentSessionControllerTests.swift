import XCTest
@testable import Superkeet

@MainActor
final class AgentSessionControllerTests: XCTestCase {

    final class FakeRouter: ActionRouting {
        var specs: [ActionToolSpec]
        var failure: Error?
        var firstCallFailure: Error?
        var preparationFailure: Error?
        var outputs: [String: String] = [:]
        var planDecision: ActionPlanApprovalDecision?
        var executionGates: [ActionTestGate<String>] = []
        private(set) var executed: [String] = []
        private(set) var arguments: [String] = []
        private(set) var dictated: [Bool] = []
        private(set) var prepareCount = 0
        private(set) var plans: [ActionPlanApprovalRequest] = []
        private(set) var cancelledApprovals = 0

        init(specs: [ActionToolSpec], failure: Error? = nil) {
            self.specs = specs
            self.failure = failure
        }

        func prepareTools() async throws -> [ActionToolSpec] {
            prepareCount += 1
            if let preparationFailure { throw preparationFailure }
            return specs
        }

        func requestPlanApproval(_ plan: ActionPlanApprovalRequest) async -> ActionPlanApprovalDecision {
            plans.append(plan)
            return planDecision ?? .stepByStep
        }

        func execute(spec: ActionToolSpec, argumentsJSON: String) async throws -> String {
            try await execute(spec: spec, argumentsJSON: argumentsJSON, dictated: false)
        }

        func execute(spec: ActionToolSpec, argumentsJSON: String, dictated: Bool) async throws -> String {
            executed.append(spec.toolName)
            arguments.append(argumentsJSON)
            self.dictated.append(dictated)
            if let failure { throw failure }
            if let firstCallFailure {
                self.firstCallFailure = nil
                throw firstCallFailure
            }
            if executed.count <= executionGates.count { return try await executionGates[executed.count - 1].wait() }
            return outputs[spec.toolName] ?? "tool-output"
        }

        func cancelPendingApprovals() { cancelledApprovals += 1 }
    }

    final class FakePlanner: ActionPlanning {
        let calls: Int
        let result: String
        let arguments: (Int) -> String
        private(set) var invoked = false
        private(set) var offeredTools: [ActionToolSpec] = []
        private(set) var tasks: [String] = []
        var startGate: ActionTestGate<Void>?

        init(
            calls: Int = 1,
            result: String = "done",
            arguments: @escaping (Int) -> String = { "{\"n\":\($0)}" }
        ) {
            self.calls = calls
            self.result = result
            self.arguments = arguments
        }

        func run(
            task: String,
            tools: [ActionToolSpec],
            maxSteps: Int,
            execute: @escaping @Sendable (ActionToolSpec, String) async throws -> String,
            onEvent: @escaping @Sendable (ActionPlanEvent) -> Void
        ) async throws -> String {
            invoked = true
            offeredTools = tools
            tasks.append(task)
            if let startGate { try await startGate.wait() }
            let spec = tools.first { $0.serverID != NativeOpenAction.serverID } ?? tools[0]
            for index in 0..<calls {
                _ = try await execute(spec, arguments(index))
            }
            onEvent(.message(result))
            return result
        }
    }

    final class RecoveringPlanner: ActionPlanning {
        func run(
            task: String,
            tools: [ActionToolSpec],
            maxSteps: Int,
            execute: @escaping @Sendable (ActionToolSpec, String) async throws -> String,
            onEvent: @escaping @Sendable (ActionPlanEvent) -> Void
        ) async throws -> String {
            let spec = tools.first { $0.serverID != NativeOpenAction.serverID } ?? tools[0]
            do {
                _ = try await execute(spec, "{\"n\":0}")
            } catch {
                _ = try await execute(spec, "{\"n\":1}")
            }
            return "The page is about cats."
        }
    }

    final class SequencePlanner: ActionPlanning {
        let sequence: [(tool: String, arguments: String)]
        private(set) var offeredTools: [ActionToolSpec] = []

        init(_ sequence: [(tool: String, arguments: String)]) {
            self.sequence = sequence
        }

        func run(
            task: String,
            tools: [ActionToolSpec],
            maxSteps: Int,
            execute: @escaping @Sendable (ActionToolSpec, String) async throws -> String,
            onEvent: @escaping @Sendable (ActionPlanEvent) -> Void
        ) async throws -> String {
            offeredTools = tools
            for step in sequence {
                guard let spec = tools.first(where: { $0.toolName == step.tool }) else {
                    throw ActionExecutionError.noTools
                }
                _ = try await execute(spec, step.arguments)
            }
            return "done"
        }
    }

    final class ContextualPlanner: ContextualActionPlanning {
        struct Call: Equatable {
            let task: String
            let context: ActionPlanContext?
        }

        private(set) var calls: [Call] = []
        var results: [String] = []

        func run(
            task: String, tools: [ActionToolSpec], maxSteps: Int,
            execute: @escaping @Sendable (ActionToolSpec, String) async throws -> String,
            onEvent: @escaping @Sendable (ActionPlanEvent) -> Void
        ) async throws -> String {
            calls.append(Call(task: task, context: nil))
            return results.isEmpty ? "planned \(task)" : results.removeFirst()
        }

        func run(
            step: ActionPlanStep, tools: [ActionToolSpec], maxSteps: Int,
            execute: @escaping @Sendable (ActionToolSpec, String) async throws -> String,
            onEvent: @escaping @Sendable (ActionPlanEvent) -> Void
        ) async throws -> String {
            calls.append(Call(task: step.task, context: step.context))
            return results.isEmpty ? "planned \(step.task)" : results.removeFirst()
        }
    }

    final class HangingPlanner: ActionPlanning {
        private(set) var cancelled = false

        func run(
            task: String,
            tools: [ActionToolSpec],
            maxSteps: Int,
            execute: @escaping @Sendable (ActionToolSpec, String) async throws -> String,
            onEvent: @escaping @Sendable (ActionPlanEvent) -> Void
        ) async throws -> String {
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                cancelled = true
                throw error
            }
            return "unreachable"
        }
    }

    private func makeSpec(name: String = "echo", risk: ActionToolRisk = .readOnly) -> ActionToolSpec {
        ActionToolSpec(descriptor: MCPToolDescriptor(
            serverID: UUID(),
            serverName: "test",
            name: name,
            title: nil,
            description: "Echo tool",
            risk: risk,
            inputSchemaJSON: "{}"
        ))
    }

    private func waitUntilFinished(_ controller: AgentSessionController, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while controller.phase.isActive && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 2) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for fixture state")
        throw ActionExecutionError.timedOut
    }

    func testCommandsQueueWhilePlanningAndRunningThenExecuteInFIFOOrderWithFreshBudgets() async throws {
        let settings = AppSettings.shared
        let maxSteps = settings.actionMaxSteps
        settings.actionMaxSteps = 1
        defer { settings.actionMaxSteps = maxSteps }
        let gates = (0..<3).map { _ in ActionTestGate<String>() }
        let planning = ActionTestGate<Void>()
        let router = FakeRouter(specs: [makeSpec()])
        router.executionGates = gates
        let planner = FakePlanner()
        planner.startGate = planning
        let controller = AgentSessionController(settings: settings, router: router, plannerFactory: { planner })
        defer {
            controller.cancel()
            planning.resolve(.success(()))
            for gate in gates { gate.resolve(.success("cleanup")) }
        }

        controller.handleCommand("first task")
        try await waitFor { planning.entered }
        XCTAssertEqual(controller.phase, .planning)
        controller.handleCommand(" \nsecond task\t ")
        XCTAssertEqual(controller.queuedCommands, ["second task"])
        XCTAssertEqual(controller.commandText, "first task")
        XCTAssertEqual(planner.tasks, ["first task"])
        XCTAssertTrue(router.executed.isEmpty)

        planner.startGate = nil
        planning.resolve(.success(()))
        try await waitFor { gates[0].entered }
        XCTAssertEqual(controller.phase, .running)
        controller.handleCommand("third task")
        XCTAssertEqual(controller.queuedCommands, ["second task", "third task"])

        gates[0].resolve(.success("first output"))
        try await waitFor { gates[1].entered }
        XCTAssertEqual(controller.commandText, "second task")
        XCTAssertEqual(controller.queuedCommands, ["third task"])
        XCTAssertEqual(router.cancelledApprovals, 1)
        XCTAssertEqual(controller.stepIndex, 1)
        XCTAssertTrue(settings.isActionSessionActive)

        gates[1].resolve(.success("second output"))
        try await waitFor { gates[2].entered }
        XCTAssertEqual(controller.commandText, "third task")
        XCTAssertTrue(controller.queuedCommands.isEmpty)
        XCTAssertEqual(router.cancelledApprovals, 2)
        gates[2].resolve(.success("third output"))
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertEqual(planner.tasks, ["first task", "second task", "third task"])
        XCTAssertEqual(router.executed, ["echo", "echo", "echo"], "Each command has its own result cache and step budget.")
        XCTAssertEqual(controller.stepIndex, 1)
        XCTAssertEqual(router.cancelledApprovals, 3)
    }

    func testQueueCapsWaitingCommandsIgnoresEmptyInputAndKeepsRepeatedCommands() async throws {
        let gate = ActionTestGate<String>()
        let router = FakeRouter(specs: [makeSpec()])
        router.executionGates = [gate]
        let planner = FakePlanner()
        let controller = AgentSessionController(router: router, plannerFactory: { planner })
        defer { controller.cancel(); gate.resolve(.success("cleanup")) }
        controller.handleCommand("first task")
        try await waitFor { gate.entered }
        controller.handleCommand(" \n\t ")
        XCTAssertTrue(controller.queuedCommands.isEmpty)
        let waiting = ["second task", "second task", "third task"]
        XCTAssertEqual(AgentSessionController.maximumQueuedCommands, waiting.count)
        for command in waiting { controller.handleCommand(command) }
        controller.handleCommand("overflow task")
        XCTAssertEqual(controller.queuedCommands, waiting)
        XCTAssertTrue(controller.activityLog.contains { $0.contains("queue full") && $0.contains("overflow task") })

        gate.resolve(.success("first output"))
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertEqual(planner.tasks, ["first task"] + waiting)
        XCTAssertEqual(router.executed.count, 4)
        XCTAssertTrue(controller.queuedCommands.isEmpty)
    }

    func testCancelClearsTheQueueAndLateCompletionCannotReviveIt() async throws {
        let gates = (0..<2).map { _ in ActionTestGate<String>() }
        let router = FakeRouter(specs: [makeSpec()])
        router.executionGates = gates
        let planner = FakePlanner()
        let controller = AgentSessionController(router: router, plannerFactory: { planner })
        defer {
            controller.cancel()
            for gate in gates { gate.resolve(.success("cleanup")) }
        }
        controller.handleCommand("first task")
        try await waitFor { gates[0].entered }
        controller.handleCommand("discard this task")
        controller.handleCommand("discard that task")
        XCTAssertEqual(controller.queuedCommands.count, 2)
        controller.cancel()
        XCTAssertEqual(controller.phase, .cancelled)
        XCTAssertTrue(controller.queuedCommands.isEmpty)
        XCTAssertFalse(AppSettings.shared.isActionSessionActive)

        controller.handleCommand("replacement task")
        try await waitFor { gates[1].entered }
        gates[0].resolve(.success("late output"))
        try await waitFor { gates[0].completed }
        XCTAssertTrue(gates[0].wasCancelled)
        XCTAssertEqual(controller.commandText, "replacement task")
        XCTAssertEqual(controller.phase, .running)
        gates[1].resolve(.success("replacement output"))
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertEqual(planner.tasks, ["first task", "replacement task"])
        XCTAssertEqual(router.executed.count, 2)
        XCTAssertTrue(controller.queuedCommands.isEmpty)
    }

    func testQueuedCommandAdoptsItsSpeculativeLaunchWithoutOpeningAgain() async throws {
        let gate = ActionTestGate<String>()
        let router = FakeRouter(specs: [makeSpec()])
        router.executionGates = [gate]
        let planner = FakePlanner()
        let controller = AgentSessionController(router: router, plannerFactory: { planner },
                                                resolveApp: { [self] in fixtureResolver($0) })
        defer { controller.cancel(); gate.resolve(.success("cleanup")) }
        controller.handleCommand("first task")
        try await waitFor { gate.entered }
        let launch = speculativeLaunch()
        controller.handleCommand("open Notes", speculative: launch)
        let result = await launch.result()
        XCTAssertEqual(result.launched?.name, "Notes", "Instant App Launch can finish while the command is waiting.")
        XCTAssertEqual(controller.commandText, "first task")
        XCTAssertEqual(controller.queuedCommands, ["open Notes"])

        gate.resolve(.success("first output"))
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("Opened Notes (pid 77, com.fixture.notes). Its window is on screen."))
        XCTAssertEqual(controller.commandText, "open Notes")
        XCTAssertEqual(router.executed, ["echo"], "The queued command reuses its own early launch.")
        XCTAssertEqual(planner.tasks, ["first task"])
        XCTAssertEqual(controller.stepIndex, 0)
        XCTAssertTrue(controller.activityLog.contains("Opened Notes while you were speaking"))
        XCTAssertTrue(controller.activityLog.contains("Reused Open App"))
        XCTAssertTrue(controller.queuedCommands.isEmpty)
    }

    func testFailedCommandAdvancesTheQueueAndKeepsItsRuntimeIssueVisible() async throws {
        let settings = AppSettings.shared
        let originalIssue = settings.runtimeIssue
        defer { settings.runtimeIssue = originalIssue }
        let gates = (0..<2).map { _ in ActionTestGate<String>() }
        let router = FakeRouter(specs: [makeSpec()])
        router.executionGates = gates
        let planner = FakePlanner()
        let controller = AgentSessionController(settings: settings, router: router, plannerFactory: { planner })
        defer {
            controller.cancel()
            for gate in gates { gate.resolve(.success("cleanup")) }
        }
        controller.handleCommand("first task")
        try await waitFor { gates[0].entered }
        controller.handleCommand("second task")
        let failure = NativeOpenActionError.openFailed("fixture failure")
        gates[0].resolve(.failure(failure))
        try await waitFor { gates[1].entered }
        let issue = "Actions Mode: \(failure.localizedDescription)"
        XCTAssertEqual(controller.commandText, "second task")
        XCTAssertEqual(controller.phase, .running)
        XCTAssertEqual(settings.runtimeIssue, issue)

        gates[1].resolve(.success("second output"))
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertEqual(settings.runtimeIssue, issue)
        XCTAssertEqual(planner.tasks, ["first task", "second task"])
        XCTAssertTrue(controller.queuedCommands.isEmpty)
        controller.reset()
        XCTAssertNil(settings.runtimeIssue)
    }

    func testDeadlineAdvancesTheQueueAndLateToolResultsCannotChangeTheNextRun() async throws {
        let settings = AppSettings.shared
        let originalDeadline = settings.actionRunDeadlineSeconds
        let originalIssue = settings.runtimeIssue
        settings.actionRunDeadlineSeconds = 1
        defer { settings.actionRunDeadlineSeconds = originalDeadline; settings.runtimeIssue = originalIssue }
        let gates = (0..<2).map { _ in ActionTestGate<String>() }
        let router = FakeRouter(specs: [makeSpec()])
        router.executionGates = gates
        let planner = FakePlanner()
        let controller = AgentSessionController(settings: settings, router: router, plannerFactory: { planner })
        defer {
            controller.cancel()
            for gate in gates { gate.resolve(.success("cleanup")) }
        }
        controller.handleCommand("stalled task")
        try await waitFor { gates[0].entered }
        controller.handleCommand("next task")
        try await waitFor({ gates[1].entered }, timeout: 3)
        XCTAssertEqual(controller.commandText, "next task")
        XCTAssertEqual(controller.phase, .running)
        XCTAssertTrue(controller.queuedCommands.isEmpty)
        XCTAssertTrue(settings.runtimeIssue?.contains("did not finish within 1 seconds") == true)

        gates[0].resolve(.success("late output"))
        try await waitFor { gates[0].completed }
        XCTAssertTrue(gates[0].wasCancelled)
        XCTAssertEqual(controller.commandText, "next task")
        XCTAssertEqual(controller.phase, .running)
        gates[1].resolve(.success("next output"))
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertEqual(planner.tasks, ["stalled task", "next task"])
    }

    func testPhaseIsActiveOnlyWhilePlanningOrRunning() {
        XCTAssertTrue(AgentSessionController.Phase.planning.isActive)
        XCTAssertTrue(AgentSessionController.Phase.running.isActive)
        XCTAssertFalse(AgentSessionController.Phase.idle.isActive)
        XCTAssertFalse(AgentSessionController.Phase.finished("done").isActive)
        XCTAssertFalse(AgentSessionController.Phase.failed("nope").isActive)
        XCTAssertFalse(AgentSessionController.Phase.cancelled.isActive)
    }

    func testPhaseIsOutcomeOnlyWhenFinishedOrFailed() {
        XCTAssertTrue(AgentSessionController.Phase.finished("done").isOutcome)
        XCTAssertTrue(AgentSessionController.Phase.failed("nope").isOutcome)
        XCTAssertFalse(AgentSessionController.Phase.idle.isOutcome)
        XCTAssertFalse(AgentSessionController.Phase.planning.isOutcome)
        XCTAssertFalse(AgentSessionController.Phase.running.isOutcome)
        XCTAssertFalse(AgentSessionController.Phase.cancelled.isOutcome)
    }

    func testPhaseShowsHUDWhileWorkingAndOnOutcome() {
        XCTAssertTrue(AgentSessionController.Phase.planning.showsHUD)
        XCTAssertTrue(AgentSessionController.Phase.running.showsHUD)
        XCTAssertTrue(AgentSessionController.Phase.finished("done").showsHUD)
        XCTAssertTrue(AgentSessionController.Phase.failed("nope").showsHUD)
        XCTAssertFalse(AgentSessionController.Phase.idle.showsHUD)
        XCTAssertFalse(AgentSessionController.Phase.cancelled.showsHUD)
    }

    func testReturningToAnEarlierAppReactivatesIt() async {
        let router = FakeRouter(specs: [])
        let controller = AgentSessionController(router: router, resolveApp: {
            URL(fileURLWithPath: "/fixture/\($0).app")
        }, frontmostApp: { "Safari" })
        controller.handleCommand("Open Notes then open Safari then switch to Notes")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["open_app", "open_app", "open_app"])
    }

    func testPlannerWithoutToolEvidenceGetsNoCheckmarkWithInventory() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = FakePlanner(calls: 0, result: "I couldn't do that.")
        let controller = AgentSessionController(router: router, plannerFactory: { planner })
        controller.handleCommand("Summarize this document")
        await waitUntilFinished(controller)
        XCTAssertTrue(controller.checklist.lines.isEmpty)
        XCTAssertEqual(controller.checklist.replies, ["I couldn't do that."])
    }

    func testRunsCommandToCompletion() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = FakePlanner(calls: 1)
        let controller = AgentSessionController(
            settings: .shared,
            router: router,
            plannerFactory: { planner }
        )

        controller.handleCommand("do the thing")
        await waitUntilFinished(controller)

        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertEqual(router.executed, ["echo"])
        XCTAssertTrue(planner.invoked)
    }

    func testFailsWhenPlannerUnavailable() async {
        let router = FakeRouter(specs: [makeSpec()])
        let controller = AgentSessionController(
            settings: .shared,
            router: router,
            plannerFactory: { nil }
        )

        controller.handleCommand("do the thing")
        await waitUntilFinished(controller)

        XCTAssertEqual(controller.phase, .failed(ActionExecutionError.unavailable.localizedDescription))
    }

    func testWithoutServersThePlannerStillGetsTheBuiltInActions() async {
        // "I need the calculator" matches no native route, and used to stop at a setup error
        // although open_app was all it needed.
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        router.outputs["open_app"] = "Opened Calculator (pid 7, com.apple.calculator). Its window is on screen."
        let planner = SequencePlanner([("open_app", #"{"name":"Calculator"}"#)])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })

        controller.handleCommand("I need the calculator")
        await waitUntilFinished(controller)

        XCTAssertEqual(planner.offeredTools, NativeOpenAction.tools)
        XCTAssertEqual(router.executed, ["open_app"])
        XCTAssertEqual(controller.phase, .finished("done"))
    }

    func testAPlannerThatAnswersWithoutActingShowsItsWordsAndWhatWouldDoMore() async {
        for missing in [ActionExecutionError.noMCPServersEnabled, .noTools] {
            let router = FakeRouter(specs: [])
            router.preparationFailure = missing
            let planner = FakePlanner(calls: 0, result: "I can’t click buttons.")
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })

            controller.handleCommand("click Save in Notes")
            await waitUntilFinished(controller)

            XCTAssertTrue(planner.invoked, "\(missing)")
            XCTAssertTrue(router.executed.isEmpty)
            let reply = "I can’t click buttons. " + BuiltInActionsReply.hint
            XCTAssertEqual(controller.phase, .finished(reply), "\(missing)")
            XCTAssertTrue(controller.checklist.lines.isEmpty, "Nothing was done, so nothing is ticked off.")
            XCTAssertEqual(controller.checklist.replies, [reply])
        }
    }

    func testAnEmptyPlannerReplyStillSaysSomething() {
        XCTAssertEqual(BuiltInActionsReply.text(for: "  \n"), "I couldn’t do that. " + BuiltInActionsReply.hint)
    }

    final class FakeIntentRouter: IntentRouting {
        var readings: [String: RoutedIntent] = [:]
        private(set) var asked: [String] = []
        private(set) var apps: [String?] = []
        private(set) var prewarmed = 0

        func route(_ clause: String, currentApp: String?) async -> RoutedIntent? {
            asked.append(clause)
            apps.append(currentApp)
            return readings[clause]
        }

        func prewarm() { prewarmed += 1 }
    }

    private func routedController(_ intentRouter: FakeIntentRouter, router: FakeRouter, planner: any ActionPlanning,
                                  frontmost: String? = "TextEdit") -> AgentSessionController {
        AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                               intentRouterFactory: { intentRouter },
                               resolveApp: { [self] in fixtureResolver($0) }, isAppRunning: { _ in true },
                               frontmostApp: { frontmost })
    }

    func testStandaloneHoldDoesNotCallEitherModel() async {
        let reader = FakeIntentRouter()
        let planner = FakePlanner(calls: 0)
        let controller = routedController(reader, router: FakeRouter(specs: []), planner: planner)
        controller.handleCommand("Uh, hold on.")
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("Nothing to do."))
        XCTAssertTrue(reader.asked.isEmpty)
        XCTAssertFalse(planner.invoked)
        XCTAssertNil(ActionSteering.parse("type hold on"))
    }

    func testScreenAndActiveTabRequestsSkipTheNativeIntentModel() async {
        for text in ["click Save in Notes", "scroll down in the active tab", "read this", "inspect the window",
                     "summarize this page", "play my playlist", "what time is it in Tokyo?", "in the active Chrome tab find updates"] {
            let reader = FakeIntentRouter()
            reader.readings[text] = RoutedIntent(kind: .nothing)
            let planner = FakePlanner(calls: 0)
            let controller = routedController(reader, router: FakeRouter(specs: [makeSpec()]), planner: planner)
            controller.handleCommand(text)
            await waitUntilFinished(controller)
            XCTAssertTrue(reader.asked.isEmpty, text)
            XCTAssertTrue(planner.invoked, text)
        }
    }

    func testEarlyReadingOnlyClassifiesAndReusesExactFinalWordingAndTarget() async throws {
        let settings = AppSettings.shared
        let saved = settings.actionIntentRouter
        defer { settings.actionIntentRouter = saved }
        settings.actionIntentRouter = .onDevice
        let text = "I need my notes"
        let reader = FakeIntentRouter()
        reader.readings[text] = RoutedIntent(kind: .openApp, argument: "notes")
        let router = FakeRouter(specs: [])
        let controller = routedController(reader, router: router, planner: FakePlanner(calls: 0))
        XCTAssertNil(controller.prepareReading("click the blue button"))
        XCTAssertNil(controller.prepareReading("open Notes"))
        XCTAssertNil(controller.prepareReading("do the thing then open Notes"))
        let reading = try XCTUnwrap(controller.prepareReading(text))
        _ = await reading.task.value
        XCTAssertTrue(router.executed.isEmpty)
        controller.handleCommand(text, handoff: SpeculativeHandoff(reading: reading))
        await waitUntilFinished(controller)
        XCTAssertEqual(reader.asked, [text])
        XCTAssertEqual(router.executed, ["open_app"])

        let stale = try XCTUnwrap(controller.prepareReading(text))
        _ = await stale.task.value
        let other = routedController(reader, router: router, planner: FakePlanner(calls: 0), frontmost: "Safari")
        other.handleCommand(text, handoff: SpeculativeHandoff(reading: stale))
        await waitUntilFinished(other)
        XCTAssertEqual(reader.apps.last, "Safari")
        XCTAssertEqual(reader.asked.count, 3)
        let changed = try XCTUnwrap(controller.prepareReading(text))
        _ = await changed.task.value
        controller.handleCommand("do the thing", handoff: SpeculativeHandoff(reading: changed))
        await waitUntilFinished(controller)
        XCTAssertEqual(reader.asked.last, "do the thing")
        XCTAssertEqual(router.executed, ["open_app", "open_app"])
        settings.actionIntentRouter = .decisionModel
        XCTAssertNil(controller.prepareReading(text), "Unfinished speech stays out of the decision model.")
    }

    func testALooselyWordedCommandRunsAsABuiltInActionWithoutThePlanner() async {
        let router = FakeRouter(specs: [])
        router.outputs["open_app"] = "Opened Notes (pid 7, com.apple.Notes). Its window is on screen."
        let planner = FakePlanner(calls: 0)
        let reader = FakeIntentRouter()
        reader.readings["I need my notes"] = RoutedIntent(kind: .openApp, argument: "notes")
        let controller = routedController(reader, router: router, planner: planner)

        controller.handleCommand("I need my notes")
        await waitUntilFinished(controller)

        XCTAssertEqual(reader.asked, ["I need my notes"])
        XCTAssertEqual(reader.apps, ["TextEdit"], "The router is told which app is in front.")
        XCTAssertFalse(planner.invoked)
        XCTAssertEqual(router.executed, ["open_app"])
        XCTAssertEqual(router.arguments, [#"{"name":"Notes"}"#])
        XCTAssertEqual(router.dictated, [true], "It runs on the speaker's words, like a native route.")
        XCTAssertEqual(controller.checklist.lines.map(\.title), ["Opened Notes"])
    }

    func testTypingARouterDidNotHearGoesToThePlannerInstead() async {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let planner = FakePlanner(calls: 0, result: "I’m not sure what to type.")
        let reader = FakeIntentRouter()
        reader.readings["give me something fresh"] = RoutedIntent(kind: .typeText, argument: "New Document")
        let controller = routedController(reader, router: router, planner: planner)

        controller.handleCommand("give me something fresh")
        await waitUntilFinished(controller)

        XCTAssertTrue(planner.invoked, "Nobody said “New Document”, so nothing is typed on the router's word.")
        XCTAssertTrue(router.executed.isEmpty)
    }

    func testARouterThatCannotTellLeavesTheClauseToThePlanner() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = FakePlanner(calls: 1)
        let reader = FakeIntentRouter()
        let controller = routedController(reader, router: router, planner: planner)

        controller.handleCommand("do the thing")
        await waitUntilFinished(controller)

        XCTAssertEqual(reader.asked, ["do the thing"])
        XCTAssertTrue(planner.invoked)
    }

    func testAClauseReadAsNothingRunsNothing() async {
        let router = FakeRouter(specs: [])
        let planner = FakePlanner(calls: 0)
        let reader = FakeIntentRouter()
        reader.readings["hold on someone is at the door"] = RoutedIntent(kind: .nothing)
        let controller = routedController(reader, router: router, planner: planner)

        controller.handleCommand("hold on someone is at the door")
        await waitUntilFinished(controller)

        XCTAssertFalse(planner.invoked)
        XCTAssertTrue(router.executed.isEmpty)
        XCTAssertEqual(controller.phase, .finished("Nothing to do."))
        XCTAssertTrue(controller.checklist.lines.isEmpty)
    }

    func testTheRouterIsNotAskedAboutAClauseANativeRouteRecognises() async {
        let router = FakeRouter(specs: [])
        let planner = FakePlanner(calls: 0)
        let reader = FakeIntentRouter()
        let controller = routedController(reader, router: router, planner: planner)

        controller.handleCommand("open Notes")
        await waitUntilFinished(controller)

        XCTAssertTrue(reader.asked.isEmpty)
        XCTAssertEqual(router.executed, ["open_app"])
    }

    func testPrewarmLoadsThePlannerAndTheRouterOncePerInterval() {
        let reader = FakeIntentRouter()
        let controller = routedController(reader, router: FakeRouter(specs: []), planner: FakePlanner(calls: 0))
        let start = ContinuousClock.now
        controller.prewarmPlanner(now: start)
        controller.prewarmPlanner(now: start + .seconds(10))
        XCTAssertEqual(reader.prewarmed, 1, "A listening session starts a take for every command.")
        controller.prewarmPlanner(now: start + AgentSessionController.plannerPrewarmInterval)
        XCTAssertEqual(reader.prewarmed, 2)
    }

    func testAnActiveTabRequestStillNeedsItsServer() async {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let planner = FakePlanner(calls: 0)
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })

        controller.handleCommand("In the current Chrome tab, find the DNS records")
        await waitUntilFinished(controller)

        XCTAssertFalse(planner.invoked)
        XCTAssertEqual(controller.phase, .failed(ActionExecutionError.noMCPServersEnabled.localizedDescription))
    }

    private func fixtureResolver(_ name: String) -> URL? {
        let apps = ["Notes", "Discord", "Helium"].map { URL(fileURLWithPath: "/fixture/Applications/\($0).app") }
        return AppResolver(directories: [URL(fileURLWithPath: "/fixture/Applications")], applicationsInDirectory: { _ in apps })
            .resolve(name)
    }

    private func chromeResolver(_ name: String) -> URL? {
        let apps = ["Notes", "Google Chrome"].map { URL(fileURLWithPath: "/fixture/Applications/\($0).app") }
        return AppResolver(directories: [URL(fileURLWithPath: "/fixture/Applications")], applicationsInDirectory: { _ in apps })
            .resolve(name)
    }

    private func speculativeLaunch(
        app: String = "Notes", launched: Bool = true, disagreement: Bool = false, delay: Duration = .zero
    ) -> SpeculativeLaunch {
        let url = URL(fileURLWithPath: "/fixture/Applications/\(app).app")
        let commit = SpeculativeCommit(
            action: .launch(SpeculativeApp(spokenName: app.lowercased(), url: url)),
            clause: "open \(app.lowercased())", sequence: 3, reason: .stable(count: 2)
        )
        return SpeculativeLaunch(commit: commit, disagreement: disagreement, outcome: Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            if launched {
                return .success(NativeLaunchedApp(name: app, bundleIdentifier: "com.fixture.\(app.lowercased())",
                                                  processIdentifier: 77, windowReady: true))
            }
            return .failure(NativeOpenActionError.openFailed("Launch refused"))
        })
    }

    func testSimpleOpenReusesTheSpeculativeLaunchInsteadOfOpeningAgain() async {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open the notes app", speculative: speculativeLaunch(delay: .milliseconds(50)))
        await waitUntilFinished(controller)

        XCTAssertTrue(router.executed.isEmpty, "The app is already open; no second launch and no approval.")
        XCTAssertEqual(controller.phase, .finished("Opened Notes (pid 77, com.fixture.notes). Its window is on screen."))
        XCTAssertEqual(controller.activityLog.first, "Opened Notes while you were speaking")
        XCTAssertTrue(controller.activityLog.contains("Reused Open App"))
        XCTAssertEqual(controller.stepIndex, 0, "Reuse does not consume the step budget.")
    }

    func testPlannerOpenAppCallForTheSameAppIsReused() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = SequencePlanner([("open_app", #"{"name":"Notes"}"#), ("echo", "{}")])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                resolveApp: { [self] in fixtureResolver($0) }, frontmostApp: { "Notes" })
        controller.handleCommand("open the notes app and summarize my latest note", speculative: speculativeLaunch())
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed, ["echo"], "Only the step the launch did not cover runs.")
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertTrue(controller.activityLog.contains("Already done: Notes opened while you were speaking"))
        XCTAssertTrue(controller.activityLog.contains("Reused Open App"), "A planner call to open the same app is satisfied by the early launch.")
    }

    func testTargetCommandRunsAsTwoNativeStepsWithoutAnyPlanner() async throws {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        router.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: "com.apple.Notes", processIdentifier: 91, windowReady: true).summary
        router.outputs["press_shortcut"] = "Pressed ⌘N in Notes (pid 91)."
        var plannerCreated = false
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { plannerCreated = true; return nil },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open the notes app and create a new note")
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed, ["open_app", "press_shortcut"])
        XCTAssertEqual(router.dictated, [true, true], "Both steps come straight from the user's words.")
        XCTAssertEqual(try NativeOpenAction.decode(toolName: "press_shortcut", argumentsJSON: XCTUnwrap(router.arguments.last)),
                       .pressShortcut(app: "Notes", shortcut: try XCTUnwrap(KeyboardShortcut(keys: ["cmd", "n"]))))
        XCTAssertFalse(plannerCreated, "Both steps are deterministic; no model is needed.")
        XCTAssertEqual(router.prepareCount, 0)
        XCTAssertEqual(controller.phase, .finished("Opened Notes (pid 91, com.apple.Notes). Its window is on screen. Pressed ⌘N in Notes (pid 91)."))
        XCTAssertEqual(controller.activityLog.filter { $0.hasPrefix("Step ") }, ["Step 1 of 2: open the notes app", "Step 2 of 2: create a new note"])
        XCTAssertTrue(controller.activityLog.contains("Using ⌘N to create a new note in Notes"))
        XCTAssertEqual(controller.stepIndex, 2)
    }

    func testRepeatedChangeInALaterStepRunsAgain() async throws {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        router.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: "com.apple.Notes", processIdentifier: 91, windowReady: true).summary
        router.outputs["press_shortcut"] = "Pressed ⌘N in Notes (pid 91)."
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in fixtureResolver($0) }, frontmostApp: { "Notes" })
        controller.handleCommand("open the notes app and create a new note and open the notes app and create a new note")
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed, ["open_app", "press_shortcut", "press_shortcut"],
                       "The second ⌘N is a new request; reopening an app that is already open is not.")
        XCTAssertEqual(controller.activityLog.filter { $0 == "Reused Open App" }.count, 1)
        if case .finished = controller.phase {} else { XCTFail("Expected success, got \(controller.phase)") }
    }

    func testSpeculativeLaunchSkipsTheOpenStepAndTheShortcutGoesToThatApp() async throws {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open the notes app and create a new note", speculative: speculativeLaunch())
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed, ["press_shortcut"], "The open step already happened while the user was speaking.")
        XCTAssertEqual(try NativeOpenAction.decode(toolName: "press_shortcut", argumentsJSON: XCTUnwrap(router.arguments.first)),
                       .pressShortcut(app: "Notes", shortcut: try XCTUnwrap(KeyboardShortcut(keys: ["cmd", "n"]))))
        XCTAssertEqual(controller.phase, .finished("tool-output"))
        XCTAssertEqual(controller.activityLog.first, "Opened Notes while you were speaking")
        XCTAssertTrue(controller.activityLog.contains("Already done: Notes opened while you were speaking"))
    }

    func testNamedRecipeTargetMustBeInstalledAndRunning() async throws {
        let notes = URL(fileURLWithPath: "/fixture/Applications/Notes.app")
        for running in [true, false] {
            let router = FakeRouter(specs: [makeSpec()])
            let planner = ContextualPlanner()
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                    resolveApp: { [self] in fixtureResolver($0) }, isAppRunning: { $0 == notes && running })
            controller.handleCommand("create a new note in Notes")
            await waitUntilFinished(controller)
            if running {
                XCTAssertEqual(router.executed, ["press_shortcut"])
                XCTAssertTrue(planner.calls.isEmpty, "A running named app takes the shortcut directly.")
            } else {
                XCTAssertTrue(router.executed.isEmpty)
                XCTAssertEqual(planner.calls.map(\.task), ["create a new note in Notes"], "A stopped app is left to the planner.")
            }
        }
    }

    func testMissingWindowStopsBeforeShortcutOrTyping() async {
        let router = FakeRouter(specs: [])
        router.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: nil, processIdentifier: 91, windowReady: false).summary
        let controller = AgentSessionController(router: router, resolveApp: { [self] in fixtureResolver($0) },
                                                awaitWindow: { _ in false })
        controller.handleCommand("open Notes and create a new note and type hello")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["open_app"])
        guard case .failed = controller.phase else { return XCTFail("Missing editor must stop the command") }
    }

    func testObservationCannotBeUsedAfterMutationOrOnAnotherServer() async {
        let server = UUID()
        func spec(_ name: String, _ id: UUID, _ risk: ActionToolRisk) -> ActionToolSpec {
            ActionToolSpec(descriptor: MCPToolDescriptor(serverID: id, serverName: "fixture", name: name, title: nil,
                description: nil, risk: risk, inputSchemaJSON: #"{"properties":{"pid":{},"window_id":{},"element_index":{},"element_token":{},"snapshot_id":{}}}"#))
        }
        for sameServer in [true, false] {
            let tools = ActionObservationPolicy.markingLiveObservations([
                spec("get_window_state", server, .readOnly), spec("click", sameServer ? server : UUID(), .mutating)
            ])
            let router = FakeRouter(specs: tools)
            router.outputs["get_window_state"] = #"{"pid":42,"window_id":1,"snapshot_id":"s1","elements":[{"element_index":2,"element_token":"t"}]}"#
            let click = ("click", #"{"element_index":2}"#)
            let planner = SequencePlanner([("get_window_state", "{}"), click, click])
            let controller = AgentSessionController(router: router, plannerFactory: { planner })
            controller.handleCommand("inspect the controls")
            await waitUntilFinished(controller)
            XCTAssertEqual(router.executed, sameServer ? ["get_window_state", "click"] : ["get_window_state"])
            guard case .failed = controller.phase else { return XCTFail("Stale click should have been blocked") }
        }
    }

    func testLaterStepsReceiveWhatEarlierStepsDid() async throws {
        let router = FakeRouter(specs: [makeSpec()])
        router.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: "com.apple.Notes", processIdentifier: 91, windowReady: false).summary
        let planner = ContextualPlanner()
        planner.results = ["Summarized the note."]
        var awaited: [Int32] = []
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                resolveApp: { [self] in fixtureResolver($0) },
                                                awaitWindow: { awaited.append($0); return true })
        controller.handleCommand("open the notes app, then summarize my latest note")
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed, ["open_app"])
        XCTAssertEqual(awaited, [91], "Before a planned step, the run waits once for the window of an app that had none.")
        XCTAssertEqual(planner.calls.count, 1)
        let call = try XCTUnwrap(planner.calls.first)
        XCTAssertEqual(call.task, "summarize my latest note", "The planner sees only its own step.")
        let context = try XCTUnwrap(call.context, "A contextual planner receives the carried context.")
        XCTAssertEqual(context.command, "open the notes app, then summarize my latest note")
        XCTAssertEqual(context.stepNumber, 2)
        XCTAssertEqual(context.stepCount, 2)
        XCTAssertEqual(context.completed.map(\.clause), ["open the notes app"])
        XCTAssertEqual(context.currentApp?.processIdentifier, 91)
        XCTAssertEqual(context.currentApp?.windowReady, true)
        XCTAssertTrue(context.instructions(for: call.task).contains("Notes is already open (pid 91"))
        XCTAssertEqual(controller.phase, .finished("Opened Notes (pid 91, com.apple.Notes). No window has appeared yet. Summarized the note."))
    }

    func testPlannerOpenedAppsFlowIntoLaterStepContext() async throws {
        let router = FakeRouter(specs: [makeSpec()])
        router.outputs["open_app"] = NativeLaunchedApp(name: "Pages", bundleIdentifier: nil, processIdentifier: 5, windowReady: true).summary
        let planner = SequencePlanner([("open_app", #"{"name":"Pages"}"#)])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("begin writing my essay and then save it")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["open_app", "press_shortcut"])
        XCTAssertEqual(try NativeOpenAction.decode(toolName: "press_shortcut", argumentsJSON: XCTUnwrap(router.arguments.last)),
                       .pressShortcut(app: "Pages", shortcut: try XCTUnwrap(KeyboardShortcut(keys: ["cmd", "s"]))))
    }

    func testURLStepUsesTheBrowserOpenedByAnEarlierStep() async throws {
        let router = FakeRouter(specs: [makeSpec()])
        router.outputs["open_app"] = NativeLaunchedApp(name: "Safari", bundleIdentifier: "com.apple.Safari", processIdentifier: 3, windowReady: true).summary
        let planner = ContextualPlanner()
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                resolveApp: { name in
                                                    let apps = ["Safari"].map { URL(fileURLWithPath: "/fixture/Applications/\($0).app") }
                                                    return AppResolver(directories: [URL(fileURLWithPath: "/fixture/Applications")],
                                                                       applicationsInDirectory: { _ in apps }).resolve(name)
                                                })
        controller.handleCommand("open Safari, go to youtube.com, and search for cats")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["open_app", "open_url", "open_url"], "Every step is native; the search opens a search URL.")
        XCTAssertEqual(try NativeOpenAction.decode(toolName: "open_url", argumentsJSON: XCTUnwrap(router.arguments[1])),
                       .openURL(url: try XCTUnwrap(URL(string: "https://youtube.com")), browser: "Safari"))
        XCTAssertEqual(try NativeOpenAction.decode(toolName: "open_url", argumentsJSON: XCTUnwrap(router.arguments[2])),
                       .openURL(url: try XCTUnwrap(URL(string: "https://www.google.com/search?q=cats")), browser: "Safari"))
        XCTAssertTrue(planner.calls.isEmpty, "No on-device model is needed for open, navigate, and search.")
    }

    func testYourExampleRunsWithoutAModelOrMCPServers() async throws {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        router.outputs["open_app"] = NativeLaunchedApp(name: "Google Chrome", bundleIdentifier: "com.google.Chrome", processIdentifier: 8, windowReady: true).summary
        var plannerCreated = false
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { plannerCreated = true; return nil },
                                                resolveApp: { [self] in chromeResolver($0) })
        controller.handleCommand("Lets open Chrome and search for Morgan Freeman")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["open_app", "open_url"])
        XCTAssertEqual(try NativeOpenAction.decode(toolName: "open_url", argumentsJSON: XCTUnwrap(router.arguments.last)),
                       .openURL(url: try XCTUnwrap(URL(string: "https://www.google.com/search?q=Morgan%20Freeman")), browser: "Google Chrome"))
        XCTAssertFalse(plannerCreated)
        XCTAssertEqual(router.prepareCount, 0)
        XCTAssertTrue(controller.phase.isOutcome)
    }

    func testYourExampleWithAnEarlyLaunchSkipsTheOpenAndSearchesInThatBrowser() async throws {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in chromeResolver($0) })
        controller.handleCommand("Lets open Chrome and search for Morgan Freeman", speculative: speculativeLaunch(app: "Google Chrome"))
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["open_url"], "Chrome opened while the user was speaking.")
        XCTAssertEqual(try NativeOpenAction.decode(toolName: "open_url", argumentsJSON: XCTUnwrap(router.arguments.first)),
                       .openURL(url: try XCTUnwrap(URL(string: "https://www.google.com/search?q=Morgan%20Freeman")), browser: "Google Chrome"))
        XCTAssertTrue(controller.activityLog.contains("Already done: Google Chrome opened while you were speaking"))
    }

    func testAStepFailureStopsTheCommandAndKeepsEarlierEffects() async {
        let router = FakeRouter(specs: [makeSpec()])
        router.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: nil, processIdentifier: 1, windowReady: true).summary
        let denying = DenyingRouter(after: 1, wrapping: router)
        var plannerCreated = 0
        let controller = AgentSessionController(settings: .shared, router: denying, plannerFactory: { plannerCreated += 1; return ContextualPlanner() },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open the notes app and create a new note and summarize it")
        await waitUntilFinished(controller)
        XCTAssertEqual(denying.executed, ["open_app", "press_shortcut"], "Nothing after the denied step runs.")
        if case .failed(let message) = controller.phase {
            XCTAssertTrue(message.contains("not approved"), message)
        } else {
            XCTFail("Expected denial, got \(controller.phase)")
        }
        XCTAssertEqual(plannerCreated, 0, "The planner was never needed before the failure.")
    }

    final class DenyingRouter: ActionRouting {
        let after: Int
        let wrapped: FakeRouter
        private(set) var executed: [String] = []
        init(after: Int, wrapping: FakeRouter) { self.after = after; wrapped = wrapping }
        func prepareTools() async throws -> [ActionToolSpec] { try await wrapped.prepareTools() }
        func execute(spec: ActionToolSpec, argumentsJSON: String) async throws -> String {
            executed.append(spec.toolName)
            if executed.count > after { throw ActionExecutionError.approvalDenied(spec.displayName) }
            return try await wrapped.execute(spec: spec, argumentsJSON: argumentsJSON)
        }
    }

    func testInputWhileObservingDiscardsTheSnapshotBeforeAnyEdit() async throws {
        var observe = makeSpec(name: "get_window_state")
        observe.compactObservation = true
        let gate = ActionTestGate<String>()
        let router = FakeRouter(specs: [observe, makeSpec(name: "click", risk: .mutating)])
        router.executionGates = [gate]
        let planner = SequencePlanner([("get_window_state", "{}"), ("click", "{}")])
        let controller = AgentSessionController(router: router, plannerFactory: { planner })
        controller.handleCommand("click Save")
        try await waitFor { gate.entered }
        UserInputActivity.shared.noteInput()
        gate.resolve(.success(#"{"pid":1,"window_id":2,"elements":[]}"#))
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["get_window_state"])
        guard case .failed(let message) = controller.phase else { return XCTFail("Stale screen result accepted") }
        XCTAssertTrue(message.contains("observation changed"), message)
    }

    func testCompactObservationsReachThePlannerProjectedAndRankedByTheStep() async throws {
        var observe = makeSpec(name: "get_window_state")
        observe.compactObservation = true
        observe.requiresFreshObservation = true
        let router = FakeRouter(specs: [observe])
        router.outputs["get_window_state"] = #"""
        {"app_name":"Notes","window_title":"Notes","snapshot_id":"s00000009","elements":[
          {"element_index":0,"role":"AXWindow","label":"Notes","depth":0},
          {"element_index":1,"role":"AXButton","label":"Toggle sidebar","parent_index":0,"actions":["AXPress"],"enabled":true},
          {"element_index":2,"role":"AXButton","label":"New Note","parent_index":0,"actions":["AXPress"],"enabled":true},
          {"element_index":3,"role":"AXTextArea","label":"","value":"line one\nline two","parent_index":0}
        ]}
        """#
        final class RecordingPlanner: ActionPlanning {
            var seen: [String] = []
            func run(task: String, tools: [ActionToolSpec], maxSteps: Int,
                     execute: @escaping @Sendable (ActionToolSpec, String) async throws -> String,
                     onEvent: @escaping @Sendable (ActionPlanEvent) -> Void) async throws -> String {
                let spec = try XCTUnwrap(tools.first { $0.toolName == "get_window_state" })
                seen.append(try await execute(spec, #"{"pid":1,"window_id":2}"#))
                return "done"
            }
        }
        let planner = RecordingPlanner()
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("make a new note in the window that is open")
        await waitUntilFinished(controller)

        let projected = try XCTUnwrap(planner.seen.first)
        let lines = projected.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines[0], "Notes (snapshot s00000009, 4 elements; use element_index or element_token)")
        XCTAssertEqual(lines[1], "[2] Button “New Note”", "The step's words rank the matching control first.")
        XCTAssertEqual(lines[2], "[1] Button “Toggle sidebar”")
        XCTAssertEqual(lines[3], "[3] TextArea = (17 characters)")
        XCTAssertFalse(projected.contains("line one"))
    }

    func testNonJSONObservationResultsAreTruncatedNotDropped() async throws {
        var observe = makeSpec(name: "get_window_state")
        observe.compactObservation = true
        let router = FakeRouter(specs: [observe])
        router.outputs["get_window_state"] = String(repeating: "markdown ", count: 200)
        let planner = SequencePlanner([("get_window_state", "{}")])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("look")
        await waitUntilFinished(controller)
        let logged = try XCTUnwrap(controller.activityLog.first { $0.hasPrefix("Finished") })
        XCTAssertTrue(logged.hasPrefix("Finished"))
        XCTAssertEqual(controller.phase, .finished("done"))
    }

    private func withPolicy(_ policy: ActionApprovalPolicy, _ body: () async throws -> Void) async rethrows {
        let original = AppSettings.shared.actionApprovalPolicy
        AppSettings.shared.actionApprovalPolicy = policy
        defer { AppSettings.shared.actionApprovalPolicy = original }
        try await body()
    }

    func testCompoundCommandShowsOnePlanCardDescribingEveryStep() async throws {
        try await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [makeSpec()])
            router.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: nil, processIdentifier: 91, windowReady: true).summary
            router.planDecision = .stepByStep
            let planner = ContextualPlanner()
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app, save it, and summarize my day")
            await waitUntilFinished(controller)

            XCTAssertEqual(router.plans.count, 1)
            let plan = try XCTUnwrap(router.plans.first)
            XCTAssertEqual(plan.command, "open the notes app, save it, and summarize my day")
            XCTAssertEqual(plan.steps.map(\.summary), ["Open the notes app", "Press ⌘S in Notes", "Planned on-device; each tool call asks as usual"])
            XCTAssertEqual(plan.steps.map(\.text), ["open the notes app", "save it", "summarize my day"])
            XCTAssertEqual(plan.steps[1].risk, .mutating)
            XCTAssertEqual(plan.steps[2].route, .planned)
            XCTAssertTrue(plan.hasPlannedSteps)
            XCTAssertEqual(controller.activityLog.first, "Plan will ask for each step")
            XCTAssertEqual(router.executed, ["open_app", "press_shortcut"])
            XCTAssertEqual(planner.calls.map(\.task), ["summarize my day"])
        }
    }

    func testPlanCardPredictsTheShortcutTargetFromTheAppTheOpenStepWillOpen() async throws {
        try await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.planDecision = .approveAll
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open Discord and save it")
            await waitUntilFinished(controller)
            let plan = try XCTUnwrap(router.plans.first)
            XCTAssertEqual(plan.steps.map(\.summary), ["Open Discord", "Press ⌘S in Discord"],
                           "Before anything runs, the card already knows step 2 acts in the app step 1 opens.")
            XCTAssertEqual(plan.grants.count, 2)
            XCTAssertEqual(controller.activityLog.first, "Plan approved")
        }
    }

    func testDeniedPlanRunsNothingAndReportsIt() async throws {
        await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [makeSpec()])
            router.planDecision = .deny
            let planner = ContextualPlanner()
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app and save it")
            await waitUntilFinished(controller)
            XCTAssertEqual(router.plans.count, 1)
            XCTAssertTrue(router.executed.isEmpty)
            XCTAssertTrue(planner.calls.isEmpty)
            XCTAssertEqual(controller.phase, .failed(ActionExecutionError.planDenied.localizedDescription))
        }
    }

    func testCreatingShortcutsRunWithoutAPlanCardUnderTheDefaultPolicy() async throws {
        await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: nil, processIdentifier: 91, windowReady: true).summary
            router.planDecision = .deny
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app and create a new note")
            await waitUntilFinished(controller)
            XCTAssertTrue(router.plans.isEmpty, "⌘N only creates something; nothing on the card would ask.")
            XCTAssertEqual(router.executed, ["open_app", "press_shortcut"])
        }
        await withPolicy(.alwaysAsk) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.planDecision = .deny
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app and create a new note")
            await waitUntilFinished(controller)
            XCTAssertEqual(router.plans.count, 1, "Ask Before Every Tool still shows the card.")
            XCTAssertTrue(router.executed.isEmpty)
        }
    }

    func testPlanCardIsSkippedWhenNoPredictableStepWouldAsk() async throws {
        await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [makeSpec()])
            router.planDecision = .deny
            let planner = ContextualPlanner()
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
            controller.handleCommand("summarize my day and draft a reply")
            await waitUntilFinished(controller)
            XCTAssertTrue(router.plans.isEmpty, "A card with nothing to approve is just a delay.")
            XCTAssertEqual(planner.calls.map(\.task), ["summarize my day", "draft a reply"])
            XCTAssertEqual(controller.phase, .finished("planned summarize my day planned draft a reply"))
        }
    }

    func testOpenOnlyCompoundCommandSkipsDefaultPlanApprovalButHonorsAlwaysAsk() async {
        for policy in [ActionApprovalPolicy.readOnlyAuto, .alwaysAsk] {
            await withPolicy(policy) {
                let router = FakeRouter(specs: [])
                router.planDecision = .deny
                let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                        resolveApp: { [self] in fixtureResolver($0) })
                defer { controller.cancel() }
                controller.handleCommand("open Notes, then open https://example.com")
                await waitUntilFinished(controller)

                if policy == .readOnlyAuto {
                    XCTAssertTrue(router.plans.isEmpty)
                    XCTAssertEqual(router.executed, ["open_app", "open_url"])
                    XCTAssertEqual(controller.phase, .finished("tool-output tool-output"))
                } else {
                    XCTAssertEqual(router.plans.count, 1)
                    XCTAssertTrue(router.executed.isEmpty)
                    XCTAssertEqual(controller.phase, .failed(ActionExecutionError.planDenied.localizedDescription))
                }
            }
        }
    }

    func testSingleStepCommandsNeverShowAPlanCard() async throws {
        await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.planDecision = .deny
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open Discord")
            await waitUntilFinished(controller)
            XCTAssertTrue(router.plans.isEmpty)
            XCTAssertEqual(router.executed, ["open_app"])
        }
    }

    func testSpeculativeLaunchAppearsOnThePlanCardAsAlreadyDone() async throws {
        try await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.planDecision = .approveAll
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app and save it", speculative: speculativeLaunch())
            await waitUntilFinished(controller)
            let plan = try XCTUnwrap(router.plans.first)
            XCTAssertEqual(plan.steps.map(\.route.isAlreadyDone), [true, false])
            XCTAssertEqual(plan.steps.first?.summary, "Already open: Notes (opened while you were speaking)")
            XCTAssertEqual(plan.steps.last?.summary, "Press ⌘S in Notes")
            XCTAssertEqual(plan.grants.count, 1, "Only the shortcut needs approval; the launch already happened.")
            XCTAssertEqual(router.executed, ["press_shortcut"])
        }
    }

    func testChecklistListsTheEarlyLaunchAndTheShortcutAsOneLineEach() async {
        await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.planDecision = .approveAll
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app and create a new note", speculative: speculativeLaunch())
            await waitUntilFinished(controller)

            XCTAssertEqual(controller.checklist.lines, [
                ActionLine(status: .done, title: "Opened Notes"),
                ActionLine(status: .done, title: "New note")
            ], "The open happened while speaking and the clause that named it adds no second line; the ⌘N is one line, not a note plus a tool row.")
            XCTAssertNil(controller.checklist.outcomeText(message: "tool-output", succeeded: true))
        }
    }

    func testEarlyLaunchAndEarlyShortcutShowOncePerSpokenActionAcrossTheTextEditSequence() async throws {
        try await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.outputs["type_text"] = "Typed “hello” in TextEdit (pid 77)."
            let newDocument = SpeculativeStep(index: 1, clause: "can you create a new document",
                                              action: .pressShortcut(app: "TextEdit", shortcut: try XCTUnwrap(KeyboardShortcut(keys: ["cmd", "n"]))),
                                              sequence: 6)
            let handoff = SpeculativeHandoff(
                launch: speculativeLaunch(app: "TextEdit"),
                steps: [SpeculativeStepRun(step: newDocument, outcome: Task { .success("Pressed ⌘N in TextEdit (pid 77).") })]
            )
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in textEditResolver($0) }, isAppRunning: { _ in true })
            controller.handleCommand(
                "Can you open up TextEdit for me? And once you're there, can you create a new document? And let's make the title say hello.",
                handoff: handoff
            )
            await waitUntilFinished(controller)

            XCTAssertEqual(router.executed, ["type_text"], "Only the typing was left to do.")
            XCTAssertEqual(controller.checklist.lines, [
                ActionLine(status: .done, title: "Opened TextEdit"),
                ActionLine(status: .done, title: "New document"),
                ActionLine(status: .done, title: "Typed “hello”")
            ])
            XCTAssertNil(controller.checklist.outcomeText(message: "Typed “hello” in TextEdit (pid 77).", succeeded: true),
                         "Three lines already say what happened, so the raw tool message stays off the card.")
            assertPlain(controller.checklist.lines)
        }
    }

    func testTheSameSequenceWithNothingEarlyStillListsThreeLines() async {
        await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.outputs["open_app"] = NativeLaunchedApp(name: "TextEdit", bundleIdentifier: "com.apple.TextEdit", processIdentifier: 4039, windowReady: true).summary
            router.outputs["press_shortcut"] = "Pressed ⌘N in TextEdit (pid 4039)."
            router.outputs["type_text"] = "Typed “hello” in TextEdit (pid 4039)."
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in textEditResolver($0) }, isAppRunning: { _ in true })
            controller.handleCommand("Can you open up text edit for me? And can you create a new document? And let's make the title say hello.")
            await waitUntilFinished(controller)

            XCTAssertEqual(router.executed, ["open_app", "press_shortcut", "type_text"])
            XCTAssertEqual(controller.checklist.lines.map(\.title), ["Opened TextEdit", "New document", "Typed “hello”"])
            XCTAssertEqual(Set(controller.checklist.lines.map(\.status)), [.done])
        }
    }

    func testAPlannerStepWhoseCommandFailsIsOneFailedLineWithAHumanReason() async {
        let router = FakeRouter(specs: [makeSpec(name: "get_browser_state")], failure: ActionExecutionError.timedOut)
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { FakePlanner(calls: 1) })
        controller.handleCommand("summarize the page")
        await waitUntilFinished(controller)

        XCTAssertEqual(controller.checklist.lines, [
            ActionLine(status: .failed(reason: "The action took too long and was stopped."), title: "Summarize the page")
        ], "One line for the step, the command's message as its reason, and no row for the tool call.")
        XCTAssertNil(controller.checklist.outcomeText(message: ActionExecutionError.timedOut.localizedDescription, succeeded: false))
        assertPlain(controller.checklist.lines)

        let second = FakeRouter(specs: [makeSpec()], failure: ActionExecutionError.timedOut)
        let compound = AgentSessionController(settings: .shared, router: second, plannerFactory: { FakePlanner(calls: 1) })
        compound.handleCommand("look around and then report back")
        await waitUntilFinished(compound)
        XCTAssertEqual(compound.checklist.lines.map(\.title), ["Look around"], "The second step never started, so it has no line.")
        XCTAssertEqual(compound.checklist.lines.map(\.status), [.failed(reason: "The action took too long and was stopped.")])
    }

    func testPlannerCannotRetryAnUncertainMutation() async {
        let router = FakeRouter(specs: [makeSpec(name: "click", risk: .mutating)])
        router.firstCallFailure = ActionExecutionError.timedOut
        let controller = AgentSessionController(router: router, plannerFactory: { RecoveringPlanner() })
        controller.handleCommand("select the first item")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["click"])
        XCTAssertEqual(controller.phase, .failed(ActionExecutionError.timedOut.localizedDescription))
        XCTAssertTrue(controller.checklist.hasFailedLine)
    }

    func testAToolThatFailsButThePlannerRecoversFromLeavesTheLineDone() async {
        let router = FakeRouter(specs: [makeSpec(name: "get_browser_state")])
        router.firstCallFailure = ActionExecutionError.timedOut
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { RecoveringPlanner() })
        controller.handleCommand("summarize the page")
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed.count, 2, "The planner retried after the first call failed.")
        XCTAssertEqual(controller.checklist.lines, [ActionLine(status: .done, title: "Summarize the page")])
        XCTAssertNil(controller.checklist.lines.first?.reason)
        XCTAssertEqual(controller.checklist.outcomeText(message: "unused", succeeded: true), "The page is about cats.")
        assertPlain(controller.checklist.lines)
    }

    func testAnApprovalDeniedForAToolIsADeniedLine() async {
        let router = FakeRouter(specs: [makeSpec()], failure: ActionExecutionError.approvalDenied("echo"))
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { FakePlanner(calls: 1) })
        controller.handleCommand("do the thing")
        await waitUntilFinished(controller)

        XCTAssertEqual(controller.checklist.lines, [ActionLine(status: .denied, title: "Do the thing")])
        XCTAssertEqual(controller.checklist.lines.first?.reason, "Not approved")
        assertPlain(controller.checklist.lines)
    }

    func testACommandThatCannotStartFailsItsLineWithTheCommandsMessage() async {
        let router = FakeRouter(specs: [makeSpec()])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil })
        controller.handleCommand("do the thing")
        await waitUntilFinished(controller)

        let message = ActionExecutionError.unavailable.localizedDescription
        XCTAssertEqual(controller.phase, .failed(message))
        XCTAssertEqual(controller.checklist.lines, [ActionLine(status: .failed(reason: message), title: "Do the thing")])
        XCTAssertNil(controller.checklist.outcomeText(message: message, succeeded: false), "The line already says it.")
    }

    func testAPlannersOwnAnswerSurvivesAndSingleOpensAreOneLine() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = ContextualPlanner()
        planner.results = ["I couldn't find any active title that says hello."]
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("check that the title says hello")
        await waitUntilFinished(controller)
        XCTAssertTrue(controller.checklist.lines.isEmpty)
        XCTAssertEqual(controller.checklist.outcomeText(message: "unused", succeeded: true), "I couldn't find any active title that says hello.")

        let opener = FakeRouter(specs: [])
        opener.preparationFailure = ActionExecutionError.noMCPServersEnabled
        opener.outputs["open_app"] = NativeLaunchedApp(name: "Notes", bundleIdentifier: "com.apple.Notes", processIdentifier: 91, windowReady: true).summary
        let single = AgentSessionController(settings: .shared, router: opener, plannerFactory: { nil }, resolveApp: { [self] in fixtureResolver($0) })
        single.handleCommand("open the notes app")
        await waitUntilFinished(single)
        XCTAssertEqual(single.checklist.lines, [ActionLine(status: .done, title: "Opened Notes")])
    }

    func testAnEarlyLaunchThatSatisfiesASingleOpenAddsNoSecondLine() async {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open the notes app", speculative: speculativeLaunch(delay: .milliseconds(20)))
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.checklist.lines, [ActionLine(status: .done, title: "Opened Notes")])
        XCTAssertTrue(router.executed.isEmpty)
    }

    func testNoLineEverShowsProcessDetailsTheStepWordingOrTheEarlyWording() async {
        await withPolicy(.readOnlyAuto) {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            router.outputs["press_shortcut"] = "Pressed ⌘N in Notes (pid 91, com.apple.Notes)."
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app and create a new note", speculative: speculativeLaunch())
            await waitUntilFinished(controller)
            XCTAssertFalse(controller.checklist.isEmpty)
            assertPlain(controller.checklist.lines)
        }
    }

    private func assertPlain(_ lines: [ActionLine], file: StaticString = #filePath, line: UInt = #line) {
        let banned = ["pid", "com.", "Step ", "while you were speaking", "Open App", "Press Shortcut", "Type Text", "List Windows", "Already done"]
        for entry in lines {
            for text in [entry.title, entry.reason ?? ""] {
                for word in banned {
                    XCTAssertFalse(text.contains(word), "“\(text)” contains “\(word)”", file: file, line: line)
                }
            }
        }
    }

    private func textEditResolver(_ name: String) -> URL? {
        let apps = ["TextEdit", "Notes"].map { URL(fileURLWithPath: "/fixture/Applications/\($0).app") }
        return AppResolver(directories: [URL(fileURLWithPath: "/fixture/Applications")], applicationsInDirectory: { _ in apps })
            .resolve(name)
    }

    func testResetClearsTheChecklist() async {
        let router = FakeRouter(specs: [makeSpec()])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { FakePlanner(calls: 1) })
        controller.handleCommand("do the thing")
        await waitUntilFinished(controller)
        XCTAssertFalse(controller.checklist.isEmpty)
        controller.reset()
        XCTAssertTrue(controller.checklist.isEmpty)
    }

    func testSingleStepCommandsAreUnchangedByDecomposition() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = ContextualPlanner()
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("summarize my latest note")
        await waitUntilFinished(controller)
        XCTAssertEqual(planner.calls.count, 1)
        XCTAssertNil(planner.calls.first?.context, "A single step has no context to pass; the plain planner entry point is used.")
        XCTAssertFalse(controller.activityLog.contains { $0.hasPrefix("Step ") })
        XCTAssertEqual(controller.phase, .finished("planned summarize my latest note"))
    }

    func testQuotedTextInAStepIsNotSplit() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = ContextualPlanner()
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                resolveApp: { _ in nil }, frontmostApp: { nil })
        controller.handleCommand(#"type "milk, eggs, and bread" into Body in Notes"#)
        await waitUntilFinished(controller)
        XCTAssertEqual(planner.calls.map(\.task), [#"type "milk, eggs, and bread" into Body in Notes"#])
    }

    func testDifferentAppInTheFinalCommandIsOpenedNormally() async {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open Discord", speculative: speculativeLaunch(app: "Notes", disagreement: true))
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed, ["open_app"], "Notes was opened early, but the command asks for Discord.")
        XCTAssertEqual(controller.phase, .finished("tool-output"))
        XCTAssertEqual(controller.activityLog.first, "Opened Notes while you were speaking")
        XCTAssertTrue(controller.activityLog.contains { $0.hasPrefix("Later speech named a different app") })
    }

    func testFailedSpeculativeLaunchIsReportedWithoutRetry() async {
        let router = FakeRouter(specs: [])
        router.preparationFailure = ActionExecutionError.noMCPServersEnabled
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open Notes", speculative: speculativeLaunch(launched: false))
        await waitUntilFinished(controller)

        XCTAssertTrue(router.executed.isEmpty)
        guard case .failed = controller.phase else { return XCTFail("Expected failure") }
        XCTAssertTrue(controller.activityLog.first?.hasPrefix("Couldn't open Notes early: ") == true, controller.activityLog.first ?? "")
    }

    func testCancellingWhileWaitingForTheLaunchEndsTheRun() async {
        let router = FakeRouter(specs: [])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open Notes", speculative: speculativeLaunch(delay: .seconds(5)))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(AppSettings.shared.actionStatusText, "Opening Notes…")
        controller.cancel()
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .cancelled)
        XCTAssertTrue(router.executed.isEmpty)
    }

    func testCompoundOpenPlansWithBuiltInToolsWhenNoMCPInventory() async {
        for missing in [ActionExecutionError.noMCPServersEnabled, .noTools] {
            let router = FakeRouter(specs: [])
            router.preparationFailure = missing
            let planner = FakePlanner(calls: 1)
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open the notes app and create a new note")
            await waitUntilFinished(controller)
            XCTAssertEqual(router.executed, ["open_app", "open_app"], "\(missing): the open, then the planner's one call")
            XCTAssertTrue(planner.invoked, "\(missing)")
            XCTAssertEqual(planner.tasks, ["create a new note"])
            XCTAssertEqual(planner.offeredTools, NativeOpenAction.tools)
            XCTAssertEqual(router.prepareCount, 1)
            XCTAssertEqual(controller.phase, .finished("tool-output done"))
        }
    }

    func testRunDeadlineStopsAStalledCommand() async {
        let settings = AppSettings.shared
        let original = settings.actionRunDeadlineSeconds
        settings.actionRunDeadlineSeconds = 1
        defer { settings.actionRunDeadlineSeconds = original }

        let router = FakeRouter(specs: [makeSpec()])
        let planner = HangingPlanner()
        let controller = AgentSessionController(settings: settings, router: router, plannerFactory: { planner })
        controller.handleCommand("stall forever")
        await waitUntilFinished(controller, timeout: 5)

        XCTAssertEqual(controller.phase, .failed(ActionExecutionError.runDeadlineExceeded(seconds: 1).localizedDescription))
        let deadline = Date().addingTimeInterval(2)
        while !planner.cancelled && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(planner.cancelled, "The deadline must cancel the planner's work, not just flip the phase.")
        XCTAssertFalse(settings.isActionSessionActive)
        XCTAssertTrue(settings.runtimeIssue?.contains("did not finish within 1 seconds") == true)
    }

    func testDeadlineDoesNotFireAfterACompletedRun() async {
        let settings = AppSettings.shared
        let original = settings.actionRunDeadlineSeconds
        settings.actionRunDeadlineSeconds = 1
        defer { settings.actionRunDeadlineSeconds = original }

        let router = FakeRouter(specs: [makeSpec()])
        let controller = AgentSessionController(settings: settings, router: router, plannerFactory: { FakePlanner(calls: 1) })
        controller.handleCommand("quick")
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("done"))
        try? await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(controller.phase, .finished("done"), "A finished run must not be relabelled as timed out later.")
    }

    func testEnforcesStepBudget() async {
        let settings = AppSettings.shared
        let original = settings.actionMaxSteps
        settings.actionMaxSteps = 2
        defer { settings.actionMaxSteps = original }

        let router = FakeRouter(specs: [makeSpec()])
        let planner = FakePlanner(calls: 3)
        let controller = AgentSessionController(
            settings: settings,
            router: router,
            plannerFactory: { planner }
        )

        controller.handleCommand("loop")
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed.count, 2)
        XCTAssertEqual(controller.stepTotal, 2)
        XCTAssertEqual(controller.stepIndex, 2)
        if case .failed(let message) = controller.phase {
            XCTAssertEqual(message, ActionExecutionError.stepBudgetExceeded.localizedDescription)
        } else {
            XCTFail("Expected step budget failure, got \(controller.phase)")
        }
    }

    func testReusesIdenticalToolCalls() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = FakePlanner(calls: 2, arguments: { _ in "{}" })
        let controller = AgentSessionController(
            settings: .shared,
            router: router,
            plannerFactory: { planner }
        )

        controller.handleCommand("echo twice")
        await waitUntilFinished(controller)

        XCTAssertEqual(router.executed.count, 1, "Identical tool calls should be reused, not re-run.")
        XCTAssertEqual(router.dictated, [false], "The model's own calls never inherit the dictated exemption.")
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertTrue(controller.activityLog.contains { $0.hasPrefix("Reused") })
    }

    func testApprovalDenialStopsExecution() async {
        let router = FakeRouter(specs: [makeSpec()], failure: ActionExecutionError.approvalDenied("echo"))
        let planner = FakePlanner(calls: 1)
        let controller = AgentSessionController(
            settings: .shared,
            router: router,
            plannerFactory: { planner }
        )

        controller.handleCommand("do the thing")
        await waitUntilFinished(controller)

        if case .failed(let message) = controller.phase {
            XCTAssertTrue(message.contains("not approved"))
        } else {
            XCTFail("Expected approval denial, got \(controller.phase)")
        }
    }

    func testSuccessfulMutationInvalidatesCachedReadOnlyResults() async {
        let router = FakeRouter(specs: [makeSpec(name: "list_windows"), makeSpec(name: "click", risk: .mutating)])
        let planner = SequencePlanner([("list_windows", "{}"), ("click", #"{"x":1}"#), ("list_windows", "{}")])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("click the button while looking again")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["list_windows", "click", "list_windows"],
                       "A read-only result observed before a state change must not be reused after it.")
        XCTAssertEqual(controller.phase, .finished("done"))
        XCTAssertFalse(controller.activityLog.contains { $0.hasPrefix("Reused") })
    }

    func testReadOnlyResultsStayCachedWithoutInterveningMutation() async {
        let router = FakeRouter(specs: [makeSpec(name: "search"), makeSpec(name: "other")])
        let planner = SequencePlanner([("search", "{}"), ("other", "{}"), ("search", "{}")])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("observe twice")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["search", "other"])
        XCTAssertTrue(controller.activityLog.contains { $0.hasPrefix("Reused") })
    }

    func testMutationResultsRemainReusedAfterOtherMutations() async {
        let router = FakeRouter(specs: [makeSpec(name: "open_thing", risk: .mutating), makeSpec(name: "click", risk: .mutating)])
        let planner = SequencePlanner([("open_thing", #"{"name":"Notes"}"#), ("click", "{}"), ("open_thing", #"{"name":"Notes"}"#)])
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("repeat the same mutation")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["open_thing", "click"], "An identical mutation is reused, never repeated.")
        XCTAssertTrue(controller.activityLog.contains { $0.hasPrefix("Reused") })
    }

    func testFreshObservationsFromRouterBypassResultCache() async {
        var spec = makeSpec(name: "list_windows")
        spec.requiresFreshObservation = true
        let router = FakeRouter(specs: [spec])
        let planner = FakePlanner(calls: 2, arguments: { _ in "{}" })
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("look twice")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["list_windows", "list_windows"])
    }

    func testActiveTabChromeObservationsBypassResultCache() async throws {
        let tools = ActionToolFilter.filtering(ActiveTabToolFixture.chrome(), task: "Find DNS records in the current tab")
        let snapshot = try XCTUnwrap(tools.first { $0.toolName == "take_snapshot" })
        let router = FakeRouter(specs: [snapshot])
        let planner = FakePlanner(calls: 2, arguments: { _ in #"{"pageId":7}"# })
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("Find DNS records in the current tab")
        await waitUntilFinished(controller)
        XCTAssertEqual(router.executed, ["take_snapshot", "take_snapshot"])
        XCTAssertFalse(controller.activityLog.contains { $0.hasPrefix("Reused") })
    }

    func testActiveTabNavigationReachesPlannerInsteadOfNativeOpen() async {
        let router = FakeRouter(specs: ActiveTabToolFixture.chrome())
        let planner = FakePlanner(calls: 0)
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner })
        controller.handleCommand("Open youtube.com in the current Chrome tab")
        await waitUntilFinished(controller)
        XCTAssertTrue(planner.invoked)
        XCTAssertEqual(router.prepareCount, 1)
        XCTAssertTrue(router.executed.isEmpty)
        XCTAssertEqual(controller.phase, .finished("done"))
    }

    func testStepBudgetStopsAtItsLimit() {
        let budget = AgentSessionController.StepBudget(limit: 3)
        XCTAssertEqual(budget.remaining, 3)
        XCTAssertTrue(budget.consume())
        XCTAssertEqual(budget.remaining, 2)
        XCTAssertTrue(budget.consume())
        XCTAssertTrue(budget.consume())
        XCTAssertFalse(budget.consume())
        XCTAssertEqual(budget.used, 3)
        XCTAssertEqual(budget.remaining, 0)
    }

    func testSimpleOpenSkipsPlannerAndMCPPreparation() async throws {
        let examples = [
            ("open discord", NativeOpenAction.openApp(name: "discord")),
            ("open Helium and go to youtube.com", .openURL(url: try XCTUnwrap(URL(string: "https://youtube.com")), browser: "Helium"))
        ]
        for (command, expected) in examples {
            let router = FakeRouter(specs: [])
            router.preparationFailure = ActionExecutionError.noMCPServersEnabled
            var plannerCreated = false
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: {
                plannerCreated = true
                return nil
            }, resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand(command)
            await waitUntilFinished(controller)
            XCTAssertEqual(controller.phase, .finished("tool-output"))
            XCTAssertEqual(router.executed, [expected.toolName])
            XCTAssertEqual(try NativeOpenAction.decode(toolName: expected.toolName, argumentsJSON: XCTUnwrap(router.arguments.first)), expected)
            XCTAssertEqual(router.prepareCount, 0)
            XCTAssertFalse(plannerCreated)
            XCTAssertEqual(controller.stepIndex, 1)
            XCTAssertTrue(controller.activityLog.contains("Running \(expected.spec.displayName)…"))
            XCTAssertTrue(controller.activityLog.contains("Finished \(expected.spec.displayName)"))
        }
    }

    func testCompoundOpenRunsTheOpenNativelyThenPlansTheRest() async {
        let router = FakeRouter(specs: [makeSpec()])
        let planner = FakePlanner(calls: 0)
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                resolveApp: { [self] in fixtureResolver($0) })
        controller.handleCommand("open Helium and summarize the page")
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .finished("tool-output done"))
        XCTAssertEqual(router.executed, ["open_app"], "The open step is deterministic and runs before any planning.")
        XCTAssertTrue(planner.invoked)
        XCTAssertEqual(planner.tasks, ["summarize the page"], "The planner receives only the step that needs it.")
        XCTAssertEqual(Array(planner.offeredTools.prefix(NativeOpenAction.tools.count)), NativeOpenAction.tools)
        XCTAssertEqual(router.prepareCount, 1)
    }

    func testUnresolvedOpenAndHelpRequestsStayLocalAndStopDependentWork() async {
        for command in ["open Missing", "open Project Nightingale", "open Missing and summarize the page"] {
            let router = FakeRouter(specs: [makeSpec()])
            let planner = FakePlanner(calls: 0)
            let controller = AgentSessionController(router: router, plannerFactory: { planner }, resolveApp: { _ in nil })
            controller.handleCommand(command)
            await waitUntilFinished(controller)
            XCTAssertTrue(router.executed.isEmpty, command)
            XCTAssertEqual(router.prepareCount, 0)
            XCTAssertFalse(planner.invoked)
            guard case .failed = controller.phase else { return XCTFail(command) }
        }
    }

    func testMissingAppWithoutPlannerSurfacesResolutionError() async {
        let failure = NativeOpenActionError.appNotFound("Missing")
        let router = FakeRouter(specs: [], failure: failure)
        let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { nil })
        controller.handleCommand("open Missing")
        await waitUntilFinished(controller)
        XCTAssertEqual(controller.phase, .failed(failure.localizedDescription))
    }

    func testNativeOpenDenialCancellationAndDispatchErrorsNeverFallBack() async {
        let failures: [Error] = [ActionExecutionError.approvalDenied("Open App"), ActionExecutionError.cancelled,
                                 CancellationError(), ActionExecutionError.timedOut, NativeOpenActionError.openFailed("workspace failure")]
        for failure in failures {
            let router = FakeRouter(specs: [], failure: failure)
            let planner = FakePlanner(calls: 0)
            let controller = AgentSessionController(settings: .shared, router: router, plannerFactory: { planner },
                                                    resolveApp: { [self] in fixtureResolver($0) })
            controller.handleCommand("open discord")
            await waitUntilFinished(controller)
            XCTAssertFalse(planner.invoked)
            XCTAssertEqual(router.prepareCount, 0)
            XCTAssertEqual(router.executed, ["open_app"])
            if failure is CancellationError || failure as? ActionExecutionError == .cancelled {
                XCTAssertEqual(controller.phase, .cancelled)
            } else {
                XCTAssertEqual(controller.phase, .failed(failure.localizedDescription))
            }
        }
    }
}
