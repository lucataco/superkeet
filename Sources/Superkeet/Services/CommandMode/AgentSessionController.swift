import AppKit
import Foundation
import os.log

#if canImport(FoundationModels)
import FoundationModels
#endif

private let agentLog = Logger(subsystem: "com.superkeet.app", category: "AgentSession")

@MainActor
final class AgentSessionController: ObservableObject {
    static let shared = AgentSessionController(
        intentRouterFactory: { AgentSessionController.makeIntentRouter() },
        stopListening: { ListeningSessionController.shared.end(dispatchPending: false) }
    )

    enum Phase: Equatable {
        case idle
        case planning
        case running
        case finished(String)
        case failed(String)
        case cancelled

        var isActive: Bool {
            self == .planning || self == .running
        }

        var showsHUD: Bool {
            isActive || isOutcome
        }

        var isOutcome: Bool {
            switch self {
            case .finished, .failed: return true
            default: return false
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var commandText: String = ""
    @Published private(set) var queuedCommands: [String] = []
    @Published private(set) var liveMessage: String = ""
    @Published private(set) var activityLog: [String] = []
    @Published private(set) var checklist = ActionChecklist()
    @Published private(set) var stepIndex: Int = 0
    @Published private(set) var stepTotal: Int = 0
    @Published private(set) var carriedApp: NativeLaunchedApp?

    let guidance: ShowMeController
    private let settings: AppSettings
    private let approvals: ActionApprovalController
    private let stopListening: () -> Void
    private let router: any ActionRouting
    private let plannerFactory: @MainActor () -> (any ActionPlanning)?
    private let intentRouterFactory: @MainActor () -> (any IntentRouting)?
    private let resolveApp: @MainActor (String) -> URL?
    private let isAppRunning: @MainActor (URL) -> Bool
    private let awaitWindow: @MainActor (Int32) async -> Bool
    private let audit: ActionAuditStore
    private let frontmostApp: @MainActor () -> String?
    private let isListeningSessionActive: () -> Bool
    private var runTask: Task<Void, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var reportedRuntimeIssue: String?
    private var activeRun: RunContext?
    private var queue: [(text: String, handoff: SpeculativeHandoff?, guidance: ShowMeRequest?, pid: pid_t?)] = [] {
        didSet { queuedCommands = queue.map(\.text) }
    }

    static let minimumRunDeadlineSeconds = 1
    static let maximumQueuedCommands = 3
    /// A listening session starts a take per command; loading the model again that often
    /// would only repeat work the system already did.
    static let plannerPrewarmInterval: Duration = .seconds(45)
    private var lastPlannerPrewarm: ContinuousClock.Instant?

    private enum DirectStep {
        case guided(GuidedAction)
        case replace(NativeOpenAction)
    }

    @MainActor
    private final class RunContext {
        struct CachedResult {
            let output: String
            let mutating: Bool
            let idempotent: Bool
            let clauseIndex: Int
        }

        let budget: StepBudget
        var directStep: DirectStep?
        var handoff: SpeculativeHandoff?
        var toolResults: [String: CachedResult] = [:]
        var cancelOperations: [UUID: @Sendable () -> Void] = [:]
        var speculative: SpeculativeLaunchResult?
        var earlySteps: [SpeculativeStepResult] = []
        var consumedEarlySteps: Set<Int> = []
        var earlyStepLines: [Int: Int] = [:]
        var openedApps: [NativeLaunchedApp] = []
        var focusTerms: Set<String> = []
        var windowReadyProcesses: Set<Int32> = []
        /// Tool calls asked for since the planner last started, including ones answered from an
        /// earlier result. Zero after a planned step means the model did nothing.
        var requestedToolCalls = 0
        var clauseIndex = 0
        var unconfirmedPrerequisite = false
        var failedChange: Error?
        var lastToolFailure: Error?
        var observations: [UUID: ObservationBinding] = [:]
        var observationRequests: [UUID: UUID] = [:]
        let sessionLabel = ObservationBinding.newSessionLabel()
        var inputRevision = UserInputActivity.shared.actionRevision
        var foregroundPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var currentProcessIdentifier: Int32?
        var lastApp: NativeLaunchedApp?
        var tools: [ActionToolSpec] = []

        init(budget: StepBudget) {
            self.budget = budget
        }

        func refreshFocus() {
            let current = NSWorkspace.shared.frontmostApplication?.processIdentifier
            if inputRevision != UserInputActivity.shared.actionRevision || foregroundPID != current {
                invalidateObservations()
                inputRevision = UserInputActivity.shared.actionRevision
                foregroundPID = current
            }
        }

        func invalidateObservations() {
            observationRequests.removeAll()
            observations.removeAll()
            toolResults = toolResults.filter { $0.value.mutating }
        }

        /// A change repeated in a later step ("new note… new note") is a new request, not a retry.
        func beginStep() {
            toolResults = toolResults.filter { $0.value.idempotent }
        }
    }

    init(
        settings: AppSettings? = nil,
        router: (any ActionRouting)? = nil,
        plannerFactory: (@MainActor () -> (any ActionPlanning)?)? = nil,
        intentRouterFactory: (@MainActor () -> (any IntentRouting)?)? = nil,
        resolveApp: (@MainActor (String) -> URL?)? = nil,
        isAppRunning: (@MainActor (URL) -> Bool)? = nil,
        awaitWindow: (@MainActor (Int32) async -> Bool)? = nil,
        audit: ActionAuditStore? = nil,
        frontmostApp: (@MainActor () -> String?)? = nil,
        isListeningSessionActive: (() -> Bool)? = nil,
        guidance: ShowMeController? = nil,
        approvals: ActionApprovalController? = nil,
        stopListening: @escaping () -> Void = {}
    ) {
        self.approvals = approvals ?? .shared
        self.stopListening = stopListening
        self.guidance = guidance ?? ShowMeController()
        self.settings = settings ?? .shared
        self.router = router ?? ActionToolRouter.shared
        self.audit = audit ?? .shared
        self.frontmostApp = frontmostApp ?? { NSWorkspace.shared.frontmostApplication?.localizedName }
        self.resolveApp = resolveApp ?? { try? NativeActionExecutor.shared.resolve($0) }
        self.isAppRunning = isAppRunning ?? { InstalledAppInventory.shared.isRunning($0) }
        self.awaitWindow = awaitWindow ?? { await NativeActionExecutor.shared.waitForWindow(processIdentifier: $0) }
        self.plannerFactory = plannerFactory ?? { AgentSessionController.makePlanner() }
        // Only the shared controller reads the setting; one built by hand has no router unless given one.
        self.intentRouterFactory = intentRouterFactory ?? { nil }
        self.isListeningSessionActive = isListeningSessionActive ?? { ListeningSessionController.shared.isActive }
        self.guidance.onWindowActionEnded = { [weak self] in
            // Dismissal can happen inside finish or Stop All. Let those finish clearing
            // their state before resuming work queued during an unanswered lookup.
            Task { @MainActor [weak self] in
                guard let self, !self.isRunning, !self.guidance.hasWindowAction else { return }
                self.startNextCommand()
            }
        }
    }

    @MainActor
    static func makePlanner() -> (any ActionPlanning)? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), AppleIntelligenceAvailability.current.isAvailable {
            return FoundationModelActionPlanner()
        }
        #endif
        return nil
    }

    private static var builtRouter: (choice: IntentRouterChoice, model: String, router: any IntentRouting)?

    /// The router the user chose in Settings, kept between commands so what it loaded stays loaded.
    @MainActor
    static func makeIntentRouter(settings: AppSettings = .shared) -> (any IntentRouting)? {
        let choice = settings.actionIntentRouter
        let model = settings.actionDecisionModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if let built = builtRouter, built.choice == choice, built.model == model { return built.router }
        var router: (any IntentRouting)?
        switch choice {
        case .off:
            break
        case .onDevice:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *), AppleIntelligenceAvailability.current.isAvailable {
                router = FoundationModelIntentRouter()
            }
            #endif
        case .decisionModel:
            var configuration = OllamaDecisionIntentRouter.Configuration()
            if !model.isEmpty { configuration.model = model }
            router = OllamaDecisionIntentRouter(configuration: configuration)
        }
        builtRouter = router.map { (choice, model, $0) }
        return router
    }

    var isRunning: Bool { activeRun != nil || phase.isActive }

    /// Loads the on-device planner while the user is still speaking. Measured on an M2 Pro:
    /// the first planned step of a session waited 2.3 s before planning began, later ones 0.5 s.
    func prewarmPlanner(now: ContinuousClock.Instant = .now) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let last = lastPlannerPrewarm, now - last < Self.plannerPrewarmInterval { return }
        lastPlannerPrewarm = now
        plannerFactory()?.prewarm()
        intentRouterFactory()?.prewarm()
    }

    /// During a pause only the local router may see unfinished speech. Leave native,
    /// compound and screen requests alone. They won't use a reading on the final path.
    func prepareReading(_ text: String) -> SpeculativeReading? {
        guard settings.actionIntentRouter == .onDevice, !isRunning, ActionSteering.parse(text) == nil, !ShowMeRequest.defersEarlyActions(text) else { return nil }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let app = frontmostApp()
        if let carriedApp, carriedApp.processIdentifier != pid || carriedApp.name != app { return nil }
        let plan = CommandDecomposer.decompose(text)
        guard !plan.isCompound, let clause = plan.clauses.first, clause.intent.action == .other,
              !clause.intent.needsPlanner, !clause.text.isEmpty, NativeTypeRecipe.recipe(for: clause.text) == nil,
              NativeClauseRouter.action(for: clause.text, context: NativeClauseContext(
                currentApp: carriedApp?.name, resolveApp: resolveApp, isRunning: isAppRunning
              )) == nil, let router = intentRouterFactory() else { return nil }
        return SpeculativeReading(clause: clause.text, app: app, pid: pid,
                                  revision: UserInputActivity.shared.actionRevision, routerID: ObjectIdentifier(router),
                                  task: Task { @MainActor in
                                      guard !Task.isCancelled else { return nil }
                                      return await router.route(clause.text, currentApp: app)
                                  })
    }

    func handleCommand(_ text: String, speculative: SpeculativeLaunch? = nil) {
        handleCommand(text, handoff: speculative.map { SpeculativeHandoff(launch: $0) })
    }

    func handleCommand(_ text: String, handoff: SpeculativeHandoff?, recordingPID: pid_t? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { handoff?.cancelSteps(); return }
        if let steering = ActionSteering.parse(trimmed) {
            handoff?.cancelSteps()
            if let generation = handoff?.guidanceGeneration, generation != guidance.generation {
                switch steering {
                case .press, .other, .choose: return
                default: break
                }
            }
            steer(steering, text: trimmed, recordingPID: recordingPID)
            return
        }
        let request = ShowMeRequest.spoken(trimmed, installed: { resolveApp($0) != nil }) ?? ShowMeRequest.windowCommand(trimmed)
        if request != nil { handoff?.cancelSteps() }
        if let reading = handoff?.reading {
            let plan = CommandDecomposer.decompose(trimmed)
            if isRunning || plan.isCompound || reading.clause != plan.clauses.first?.text { reading.task.cancel() }
        }
        let handoff = request == nil && handoff?.isEmpty == false ? handoff : nil
        if isRunning || guidance.hasWindowAction {
            guard queue.count < Self.maximumQueuedCommands else {
                handoff?.cancelSteps()
                activityLog.append("Command queue full (\(Self.maximumQueuedCommands) waiting); skipped “\(trimmed)”")
                return
            }
            queue.append((trimmed, handoff, request, recordingPID))
            return
        }
        clearReportedRuntimeIssue()
        startCommand(trimmed, handoff: handoff, request: request, pid: recordingPID)
    }

    /// The visible match is the only valid referent. Relative commands are never
    /// queued for a future window or sent to a model to guess their target.
    private func steer(_ command: ActionSteering, text: String, recordingPID: pid_t?) {
        switch command {
        case .stop, .wait:
            let hadWork = isRunning || guidance.state != .idle || phase == .cancelled
            interrupt()
            if command == .stop { stopListening() }
            reset()
            if command == .stop {
                phase = .finished("Stopped.")
            } else {
                phase = .finished(hadWork ? "Stopped pending actions." : "Nothing to do.")
            }
        case .useApp(let name):
            // A browser correction can redirect a pending, explicitly spoken URL.
            // Never replay an already dispatched step or a model-supplied destination.
            let destination = pendingDestination()
            interrupt()
            reset()
            guard settings.actionsEnabled, let url = resolveApp(name),
                  AppResolver.matchesInstalledName(name, url: url) else {
                phase = .failed("I couldn’t identify that app. Say its installed name.")
                return
            }
            let app = url.deletingPathExtension().lastPathComponent
            let action: NativeOpenAction
            if let destination, ActionIntentPolicy.isBrowserName(app) {
                action = .openURL(url: destination, browser: app)
            } else {
                action = .openApp(name: app)
            }
            beginRun(text, handoff: nil, direct: .replace(action))
        case .other, .choose:
            if case .guided = activeRun?.directStep, guidance.onTargetLost != nil {
                discardPendingWork(keepingGuide: true)
            }
            guard !isRunning else { return }
            let number: Int?
            if case .choose(let choice) = command { number = choice } else { number = nil }
            guidance.selectMatch(number: number, expectedPID: recordingPID)
        case .press:
            guard !isRunning, settings.actionsEnabled, let action = guidance.prepareAction(.press, expectedPID: recordingPID) else { return }
            review(action)
        }
    }

    func submitGuidanceReply(_ text: String, generation: UUID) {
        guard !isRunning, settings.actionsEnabled, let command = guidance.followUp(text, generation: generation) else { return }
        steer(command, text: text, recordingPID: nil)
    }

    private func pendingDestination() -> URL? {
        guard isRunning, let pending = approvals.pending, pending.tool.serverID == NativeOpenAction.serverID,
              pending.tool.toolName == "open_url", !CommandDecomposer.decompose(commandText).isCompound,
              case .openURL(let requested, _)? = NativeOpenAction.fastPath(for: HeuristicIntentExtractor.intent(for: commandText)),
              case .openURL(let waiting, _)? = try? NativeOpenAction.decode(toolName: "open_url", argumentsJSON: pending.argumentsJSON),
              requested == waiting else { return nil }
        return requested
    }

    func interrupt() {
        cancel()
        carriedApp = nil
    }

    private func review(_ action: GuidedAction) {
        guard !isRunning, settings.actionsEnabled, guidance.generation == action.generation else { return }
        beginRun(action.operation.title, handoff: nil, direct: .guided(action))
    }

    func beginShowMeEntry() {
        guard !isRunning, !guidance.hasWindowAction, settings.actionsEnabled else { return }
        reset()
        guidance.begin(review: { [weak self] in self?.review($0) })
    }

    private func startCommand(_ text: String, handoff: SpeculativeHandoff?, request: ShowMeRequest?, pid: pid_t?) {
        dispatchPrecondition(condition: .onQueue(.main))
        guidance.dismiss()
        if let request {
            reset()
            // A newer queued command supersedes an unanswered location question.
            if request.action != nil || queue.isEmpty {
                guidance.begin(request, expectedPID: pid, review: { [weak self] in self?.review($0) })
            } else { startNextCommand() }
            return
        }
        beginRun(text, handoff: handoff)
    }

    private func beginRun(_ text: String, handoff: SpeculativeHandoff?, direct: DirectStep? = nil) {
        let run = RunContext(budget: handoff?.budget ?? StepBudget(settings: settings))
        run.directStep = direct
        if case .guided = direct {
            guidance.onTargetLost = { [weak self, weak run] in
                guard let self, let run, self.activeRun === run else { return }
                self.finish(.failed(ShowMeError.changed.localizedDescription), run: run)
            }
        }
        run.handoff = handoff
        activeRun = run
        commandText = text
        liveMessage = ""
        activityLog = []
        checklist = ActionChecklist()
        stepIndex = run.budget.used
        stepTotal = run.budget.limit
        phase = .planning
        settings.isActionSessionActive = true
        settings.actionStatusText = "Thinking…"
        audit.beginTimeline(replacing: false)
        runTask = Task { [weak self] in
            if let handoff { await self?.adopt(handoff, run: run) }
            await self?.run(text, context: run)
        }
        let deadlineSeconds = run.budget.deadlineSeconds
        deadlineTask = Task { @MainActor [weak self] in
            try? await Task.sleep(until: run.budget.deadline, clock: .continuous)
            guard !Task.isCancelled, let self, self.activeRun === run else { return }
            agentLog.info("Action session exceeded its \(deadlineSeconds)s deadline")
            self.finish(.failed(ActionExecutionError.runDeadlineExceeded(seconds: deadlineSeconds).localizedDescription), run: run)
        }
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(.main))
        discardPendingWork(keepingGuide: false)
    }

    private func discardPendingWork(keepingGuide: Bool) {
        guidance.onTargetLost = nil
        if !keepingGuide { guidance.dismiss() }
        queue.forEach { $0.handoff?.cancelSteps() }
        queue.removeAll()
        guard let run = activeRun else { return }
        if keepingGuide { run.directStep = nil }
        finish(.cancelled, run: run)
    }

    func forgetCarriedContext() {
        dispatchPrecondition(condition: .onQueue(.main))
        if case .guided = activeRun?.directStep { cancel() }
        queue.removeAll { $0.guidance != nil }
        guidance.dismiss()
        carriedApp = nil
    }

    func reset() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !phase.isActive else { return }
        guidance.dismiss()
        phase = .idle
        commandText = ""
        liveMessage = ""
        activityLog = []
        checklist = ActionChecklist()
        stepIndex = 0
        stepTotal = 0
        clearReportedRuntimeIssue()
    }

    private func clearReportedRuntimeIssue() {
        dispatchPrecondition(condition: .onQueue(.main))
        if let reported = reportedRuntimeIssue, settings.runtimeIssue == reported {
            settings.runtimeIssue = nil
        }
        reportedRuntimeIssue = nil
    }

    private func adopt(_ handoff: SpeculativeHandoff, run: RunContext) async {
        dispatchPrecondition(condition: .onQueue(.main))
        if let launch = handoff.launch {
            await adopt(launch, run: run)
            if let failure = run.speculative?.failure {
                finish(failure == "cancelled" ? .cancelled : .failed(failure), run: run)
                return
            }
        }
        for stepRun in handoff.steps {
            guard activeRun === run else { return }
            settings.actionStatusText = "Finishing \(stepRun.step.action.spec.displayName)…"
            let result = await stepRun.result()
            guard activeRun === run else { return }
            run.earlySteps.append(result)
            if result.succeeded {
                activityLog.append("\(result.doneDescription) while you were speaking")
                run.earlyStepLines[result.step.index] = checklist.addDone(
                    result.step.action.lineDoneTitle(clause: result.step.clause, output: result.output)
                )
                if let launched = result.launchedApp {
                    run.openedApps.removeAll { $0.processIdentifier == launched.processIdentifier }
                    run.openedApps.append(launched)
                }
            } else if let failure = result.failure {
                activityLog.append("Couldn't \(result.lowercasedSummary) early: \(failure)")
                finish(failure == "cancelled" ? .cancelled : .failed(failure), run: run)
                return
            }
        }
        stepIndex = run.budget.used
        settings.actionStatusText = "Thinking…"
    }

    private func adopt(_ speculative: SpeculativeLaunch, run: RunContext) async {
        dispatchPrecondition(condition: .onQueue(.main))
        settings.actionStatusText = "Opening \(speculative.commit.action.app.name)…"
        let result = await speculative.result()
        guard activeRun === run else { return }
        run.speculative = result
        let name = result.appName
        if result.launched != nil {
            let verb = result.action.isActivation ? "Switched to" : "Opened"
            activityLog.append("\(verb) \(name) while you were speaking")
            checklist.addDone(result.doneLineTitle)
        } else if let failure = result.failure, failure != "cancelled" {
            activityLog.append("Couldn't open \(name) early: \(failure)")
        }
        if result.disagreement {
            activityLog.append("Later speech named a different app; the final command decides")
        }
        settings.actionStatusText = "Thinking…"
    }

    @MainActor
    private final class CommandExecution {
        let plan: CommandPlan
        var context: ActionPlanContext
        var outputs: [String] = []
        var planner: (any ActionPlanning)?
        var tools: [ActionToolSpec] = []
        var resolutionFailure: NativeOpenActionError?
        /// Why no MCP tools are on offer, when planning goes ahead with the built-in ones alone.
        var missingInventory: ActionExecutionError?
        /// Clauses the router read as asking for nothing.
        var nothingToDo = 0

        init(plan: CommandPlan) {
            self.plan = plan
            context = ActionPlanContext(command: plan.command)
            context.stepCount = plan.clauses.count
        }
    }

    private func run(_ task: String, context run: RunContext) async {
        do {
            try requireCurrent(run)
            if let direct = run.directStep {
                let result: String
                switch direct {
                case .replace(let action):
                    result = try await performNative(action, clause: task, run: run)
                    run.lastApp = NativeLaunchedApp(summary: result)
                case .guided(let action):
                    result = try await performHighlighted(action, run: run)
                }
                try requireCurrent(run)
                finish(.finished(result), run: run)
                return
            }
            let plan = CommandDecomposer.decompose(task)
            let execution = CommandExecution(plan: plan)
            let intent = HeuristicIntentExtractor.intent(for: task)
            if let carried = carriedApp, let url = resolveApp(carried.name), isAppRunning(url) {
                execution.context.recordOpened(carried.withWindowReady(true))
            }
            for launched in run.earlySteps.compactMap(\.launchedApp) {
                execution.context.recordOpened(launched)
            }
            if !run.earlySteps.isEmpty, !plan.isCompound,
               case .earlyStep(let done)? = earlyRoute(for: CommandClause(index: 0, text: plan.command, intent: intent), context: execution.context, run: run) {
                run.consumedEarlySteps.insert(done.step.index)
                activityLog.append("Already done: \(done.doneDescription)")
                finish(.finished(done.output ?? "Done."), run: run)
                return
            }
            if let prior = run.speculative, let launched = prior.launched { execution.context.recordOpened(launched) }
            if let action = nativeOpen(for: intent, context: execution.context) {
                apply(.planning, run: run)
                do {
                    let output = try await performNative(action, clause: task, run: run)
                    run.lastApp = NativeLaunchedApp(summary: output) ?? execution.context.currentApp
                    finish(.finished(output.isEmpty ? "Done." : output), run: run)
                    return
                } catch let error as NativeOpenActionError {
                    guard case .appNotFound = error else { throw error }
                    execution.resolutionFailure = error
                }
            }
            try requireCurrent(run)
            if plan.isCompound {
                let preview = predictPlan(execution, run: run)
                if preview.needsApproval(under: settings.actionApprovalPolicy) {
                    settings.actionStatusText = "Waiting for approval…"
                    let decision = await ownedPlanApproval(preview, run: run)
                    try requireCurrent(run)
                    switch decision {
                    case .deny: throw ActionExecutionError.planDenied
                    case .approveAll: activityLog.append("Plan approved")
                    case .stepByStep: activityLog.append("Plan will ask for each step")
                    }
                }
            }

            for clause in plan.clauses {
                try requireCurrent(run)
                run.clauseIndex = clause.index
                run.beginStep()
                execution.context.stepNumber = clause.index + 1
                run.focusTerms = clause.focusTerms
                if plan.isCompound {
                    activityLog.append("Step \(execution.context.stepNumber) of \(execution.context.stepCount): \(clause.text)")
                }
                let output = try await perform(clause, execution: execution, run: run)
                run.lastApp = execution.context.currentApp
                if let output, !output.isEmpty { execution.outputs.append(output) }
                if let output { execution.context.completed.append(.init(clause: clause.text, summary: output)) }
            }

            if Task.isCancelled {
                finish(.cancelled, run: run)
            } else if execution.outputs.isEmpty, checklist.isEmpty, execution.nothingToDo > 0 {
                finish(.finished("Nothing to do."), run: run)
            } else {
                finish(.finished(execution.outputs.isEmpty ? "Done." : execution.outputs.joined(separator: " ")), run: run)
            }
        } catch {
            if Task.isCancelled || ActionErrorHandling.isCancellation(error) {
                finish(.cancelled, run: run)
            } else {
                finish(.failed(ActionErrorHandling.userFacingMessage(for: error)), run: run)
            }
        }
    }

    private func performHighlighted(_ action: GuidedAction, run: RunContext) async throws -> String {
        let request = action.request
        let started = ContinuousClock.now
        var outcome = "failed"
        defer {
            if settings.actionAuditEnabled {
                audit.record(serverName: "superkeet", toolName: request.tool.toolName, risk: .mutating, argumentsJSON: "{}",
                             outcome: Task.isCancelled ? "cancelled" : outcome,
                             durationMs: ActionToolRouter.milliseconds(started.duration(to: .now)), commandID: run.budget.id, clauseIndex: 0)
            }
        }
        try run.budget.reserve()
        stepIndex = run.budget.used
        settings.actionStatusText = "Waiting for approval…"
        let decision = try await ownedOperation(run: run) { [approvals] in await approvals.request(request) }
        guard decision == .approve else {
            outcome = "denied"
            throw ActionExecutionError.approvalDenied(request.tool.displayName)
        }
        try run.budget.checkControl()
        guard settings.actionsEnabled else { throw ActionExecutionError.cancelled }
        apply(.toolStarted(request.tool), run: run)
        try await guidance.perform(action)
        try requireCurrent(run)
        outcome = "succeeded"
        return action.operation.result(action.control.title, in: action.appName)
    }

    private enum StepRoute {
        case alreadyDone(appName: String)
        case earlyStep(SpeculativeStepResult)
        case typeRemainder(SpeculativeStepResult, TypeTarget)
        case keepEarlyTyping(SpeculativeStepResult, typed: String, final: String)
        case native(NativeOpenAction)
        case shortcut(NativeAppRecipe, target: String)
        case typeText(TypeTarget)
        case planned
    }

    private func route(for clause: CommandClause, context: ActionPlanContext, plan: CommandPlan, run: RunContext) -> StepRoute {
        if plan.isCompound, clause.index == 0, let prior = run.speculative, prior.launched != nil,
           CommandDecomposer.clause(clause, isSatisfiedBy: prior, resolveApp: resolveApp) {
            return .alreadyDone(appName: prior.appName)
        }
        if let early = earlyRoute(for: clause, context: context, run: run) {
            return early
        }
        if let action = NativeClauseRouter.action(for: clause.text, context: clauseContext(context)) {
            return stepRoute(for: action, clause: clause)
        }
        if plan.isCompound, let action = nativeOpen(for: clause.intent, context: context) {
            return .native(action)
        }
        if let recipe = NativeTypeRecipe.recipe(for: clause.text), let target = typeTarget(recipe, context: context) {
            return .typeText(target)
        }
        return .planned
    }

    private func earlyRoute(for clause: CommandClause, context: ActionPlanContext, run: RunContext) -> StepRoute? {
        guard let done = earlyStep(matching: clause, context: context, run: run) else { return nil }
        guard case .typeText(let app, let typed) = done.step.action,
              let said = typeTarget(for: clause.text, context: context) else { return .earlyStep(done) }
        let reconciliation = EarlyTypingReconciliation.reconcile(
            early: .init(app: app, text: typed), final: .init(app: said.name, text: said.text)
        )
        switch reconciliation {
        case .alreadyTyped: return .earlyStep(done)
        case .typeRemainder(let rest): return .typeRemainder(done, TypeTarget(name: said.name, text: rest))
        case .keepTyped: return .keepEarlyTyping(done, typed: typed, final: said.text)
        }
    }

    private func typeTarget(for clause: String, context: ActionPlanContext) -> TypeTarget? {
        if case .typeText(let app, let text)? = NativeClauseRouter.action(for: clause, context: clauseContext(context)) {
            return TypeTarget(name: app, text: text)
        }
        return NativeTypeRecipe.recipe(for: clause).flatMap { typeTarget($0, context: context) }
    }

    private func stepRoute(for action: NativeOpenAction, clause: CommandClause) -> StepRoute {
        switch action {
        case .pressShortcut(let app, _):
            if let recipe = NativeAppRecipe.recipe(for: clause.text) {
                return .shortcut(recipe, target: app)
            }
            return .native(action)
        case .typeText(let app, let text):
            return .typeText(TypeTarget(name: app, text: text))
        default:
            return .native(action)
        }
    }

    private func nativeOpen(for intent: ActionIntent, context: ActionPlanContext) -> NativeOpenAction? {
        guard let action = NativeOpenAction.fastPath(for: intent) else { return nil }
        if case .openApp(let name) = action, resolveApp(name) == nil, NativeAppRecipe.recipe(for: intent.goal) != nil { return nil }
        return NativeClauseRouter.resolvingOpen(action, context: clauseContext(context))
    }

    private func clauseContext(_ context: ActionPlanContext) -> NativeClauseContext {
        NativeClauseContext(currentApp: context.currentApp?.name, resolveApp: resolveApp, isRunning: isAppRunning)
    }

    private func predictPlan(_ execution: CommandExecution, run: RunContext) -> ActionPlanApprovalRequest {
        var context = execution.context
        var steps: [ActionPlanApprovalRequest.Step] = []
        for clause in execution.plan.clauses {
            context.stepNumber = clause.index + 1
            let number = clause.index + 1
            switch route(for: clause, context: context, plan: execution.plan, run: run) {
            case .alreadyDone(let appName):
                steps.append(.init(number: number, text: clause.text, summary: "Already open: \(appName) (opened while you were speaking)", route: .alreadyDone))
            case .earlyStep(let result):
                if let launched = result.launchedApp { context.recordOpened(launched) }
                steps.append(.init(number: number, text: clause.text, summary: "Already done: \(result.doneDescription) (while you were speaking)", route: .alreadyDone))
            case .typeRemainder(_, let rest):
                let action = NativeOpenAction.typeText(app: rest.name, text: rest.text)
                steps.append(nativeStep(number: number, clause: clause, action: action))
            case .keepEarlyTyping(let result, _, _):
                steps.append(.init(number: number, text: clause.text, summary: "Already typed: \(result.doneDescription) (while you were speaking)", route: .alreadyDone))
            case .native(let action):
                if case .openApp(let name) = action {
                    let opened = resolveApp(name)?.deletingPathExtension().lastPathComponent ?? name
                    context.recordOpened(NativeLaunchedApp(name: opened, bundleIdentifier: nil, processIdentifier: 0, windowReady: false))
                }
                steps.append(nativeStep(number: number, clause: clause, action: action))
            case .shortcut(let recipe, let target):
                let action = NativeOpenAction.pressShortcut(app: target, shortcut: recipe.shortcut)
                steps.append(nativeStep(number: number, clause: clause, action: action))
            case .typeText(let target):
                let action = NativeOpenAction.typeText(app: target.name, text: target.text)
                steps.append(nativeStep(number: number, clause: clause, action: action))
            case .planned:
                steps.append(.init(number: number, text: clause.text, summary: "Planned on-device; each tool call asks as usual", route: .planned))
            }
        }
        return ActionPlanApprovalRequest(command: execution.plan.command, steps: steps)
    }

    private func nativeStep(number: Int, clause: CommandClause, action: NativeOpenAction) -> ActionPlanApprovalRequest.Step {
        let arguments = (try? action.argumentsJSON()) ?? "{}"
        let summary = ActionIntentFormatter.summary(toolName: action.toolName, argumentsJSON: arguments) ?? action.spec.displayName
        return .init(number: number, text: clause.text, summary: summary, route: .native(spec: action.spec, argumentsJSON: arguments))
    }

    private func ownedPlanApproval(_ plan: ActionPlanApprovalRequest, run: RunContext) async -> ActionPlanApprovalDecision {
        do {
            return try await ownedOperation(run: run) { [router] in await router.requestPlanApproval(plan) }
        } catch {
            return .deny
        }
    }

    private func perform(_ clause: CommandClause, execution: CommandExecution, run: RunContext) async throws -> String? {
        run.currentProcessIdentifier = execution.context.currentApp?.processIdentifier
        switch route(for: clause, context: execution.context, plan: execution.plan, run: run) {
        case .alreadyDone(let appName):
            activityLog.append("Already done: \(appName) opened while you were speaking")
            return nil

        case .earlyStep(let result):
            run.consumedEarlySteps.insert(result.step.index)
            activityLog.append("Already done: \(result.doneDescription)")
            if let launched = result.launchedApp { execution.context.recordOpened(launched) }
            return nil

        case .typeRemainder(let result, let rest):
            run.consumedEarlySteps.insert(result.step.index)
            activityLog.append("Already typed: \(result.doneDescription)")
            return try await performTypeText(rest, clause: clause.text, run: run)

        case .keepEarlyTyping(let result, let typed, let final):
            run.consumedEarlySteps.insert(result.step.index)
            let line = EarlyTypingReconciliation.keptLine(typed: typed, final: final)
            activityLog.append(line)
            if let earlyLine = run.earlyStepLines[result.step.index] {
                checklist.retitle(line: earlyLine, to: line)
            } else {
                checklist.addDone(line)
            }
            return nil

        case .native(let action):
            apply(.planning, run: run)
            do {
                let output = try await performNative(action, clause: clause.text, run: run)
                if let launched = NativeLaunchedApp(summary: output) { execution.context.recordOpened(launched) }
                return output
            } catch let error as NativeOpenActionError {
                guard case .appNotFound = error else { throw error }
                execution.resolutionFailure = error
                if let recipe = NativeAppRecipe.recipe(for: clause.text), let target = recipeTarget(recipe, context: execution.context) {
                    return try await performShortcut(recipe, target: target, clause: clause.text, run: run)
                }
            }

        case .shortcut(let recipe, let target):
            try await settleWindows(execution, run: run)
            return try await performShortcut(recipe, target: target, clause: clause.text, run: run)

        case .typeText(let target):
            try await settleWindows(execution, run: run)
            return try await performTypeText(target, clause: clause.text, run: run)

        case .planned:
            if case .openApp(let name)? = NativeOpenAction.fastPath(for: clause.intent),
               resolveApp(name) == nil, NativeAppRecipe.recipe(for: clause.text) == nil {
                guard execution.context.currentApp != nil else { throw NativeOpenActionError.appNotFound(name) }
                break
            }
            switch try await readClause(clause, execution: execution, run: run) {
            case .ran(let output): return output
            case .nothingToDo: return nil
            case .unread: break
            }
        }

        checklist.setOpenLine(ActionLineText.clause(clause.text))
        try await settleWindows(execution, run: run)
        let planner = try await preparePlanner(execution, run: run)
        let execute: @Sendable (ActionToolSpec, String) async throws -> String = { [weak self] spec, arguments in
            guard let self else { throw ActionExecutionError.cancelled }
            return try await self.performStep(spec: spec, argumentsJSON: arguments, run: run)
        }
        apply(.planning, run: run)
        let openedBefore = run.openedApps
        run.requestedToolCalls = 0
        run.lastToolFailure = nil
        let output = try await planner.run(
            step: ActionPlanStep(task: clause.text, context: execution.context),
            tools: execution.tools, maxSteps: run.budget.remaining, execute: execute
        ) { [weak self] event in
            Task { @MainActor in self?.apply(event, run: run) }
        }
        try requireCurrent(run)
        for app in run.openedApps where !openedBefore.contains(app) { execution.context.recordOpened(app) }
        if let failure = run.failedChange ?? run.lastToolFailure { throw failure }
        if run.requestedToolCalls == 0 {
            let answer = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let reply = execution.missingInventory == nil
                ? (answer.isEmpty ? "No action was taken." : answer)
                : BuiltInActionsReply.text(for: output)
            checklist.dropOpenLine()
            checklist.addReply(reply)
            run.unconfirmedPrerequisite = true
            return reply
        }
        checklist.settleOpenLine()
        checklist.addReply(output)
        return output
    }

    private enum ReadClause {
        case ran(String)
        case nothingToDo
        case unread
    }

    /// A clause no native route recognised is read once by the router the user chose. When its
    /// reading resolves to a built-in action, that action runs on the speaker's own words, the
    /// way a native route's would; otherwise the planner takes the clause as before.
    private func readClause(_ clause: CommandClause, execution: CommandExecution, run: RunContext) async throws -> ReadClause {
        guard !clause.intent.needsPlanner, let intentRouter = intentRouterFactory() else { return .unread }
        let app = execution.context.currentApp?.name ?? frontmostApp()
        settings.actionStatusText = "Reading…"
        let intent: RoutedIntent?
        if let reading = run.handoff?.reading, !reading.task.isCancelled, !execution.plan.isCompound,
           reading.clause == clause.text, reading.app == app, reading.routerID == ObjectIdentifier(intentRouter),
           reading.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
           reading.revision == UserInputActivity.shared.actionRevision {
            intent = await reading.task.value
            try requireCurrent(run)
            guard !reading.task.isCancelled, settings.actionIntentRouter == .onDevice,
                  reading.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  reading.revision == UserInputActivity.shared.actionRevision, reading.app == frontmostApp() else {
                throw ActionExecutionError.unsafeTarget("Focus changed while reading the command. Try again.")
            }
        } else {
            run.handoff?.reading?.task.cancel()
            intent = await intentRouter.route(clause.text, currentApp: app)
        }
        try requireCurrent(run)
        guard let intent else { return .unread }
        let context = NativeClauseContext(currentApp: app, resolveApp: resolveApp, isRunning: isAppRunning)
        switch RoutedIntentResolver.resolve(intent, clause: clause.text, context: context) {
        case .unresolved:
            activityLog.append("Read “\(clause.text)” as \(intent.kind.rawValue); planning it")
            return .unread
        case .nothing:
            activityLog.append("Nothing to do for “\(clause.text)”")
            execution.nothingToDo += 1
            return .nothingToDo
        case .action(let action):
            activityLog.append("Read “\(clause.text)” as \(intent.kind.rawValue)")
            if action.actsInsideApp { try await settleWindows(execution, run: run) }
            apply(.planning, run: run)
            let output = try await performNative(action, clause: clause.text, run: run, dictated: intent.kind != .openWebsite && intent.kind != .webSearch)
            if let launched = NativeLaunchedApp(summary: output) { execution.context.recordOpened(launched) }
            return .ran(output)
        }
    }

    private func performNative(_ action: NativeOpenAction, clause: String, run: RunContext, dictated: Bool = true) async throws -> String {
        let arguments = try action.argumentsJSON()
        let launchedEarly = speculativeLaunch(satisfying: action.spec, argumentsJSON: arguments, run: run) != nil
        if !launchedEarly {
            checklist.setOpenLine(action.lineTitle(clause: clause))
        }
        let output = try await performStep(spec: action.spec, argumentsJSON: arguments, dictated: dictated, run: run)
        checklist.settleOpenLine(title: action.lineDoneTitle(clause: clause, output: output))
        return output
    }

    private func settleWindows(_ execution: CommandExecution, run: RunContext) async throws {
        if let app = execution.context.currentApp, !app.windowReady, !run.windowReadyProcesses.contains(app.processIdentifier) {
            let ready = await awaitWindow(app.processIdentifier)
            try requireCurrent(run)
            guard ready else { throw ActionExecutionError.unsafeTarget("The target window did not appear.") }
            run.windowReadyProcesses.insert(app.processIdentifier)
            execution.context.markWindowReady(processIdentifier: app.processIdentifier)
            run.openedApps = run.openedApps.map { $0.processIdentifier == app.processIdentifier ? $0.withWindowReady(true) : $0 }
        }
    }

    private func performShortcut(_ recipe: NativeAppRecipe, target: String, clause: String, run: RunContext) async throws -> String {
        activityLog.append("Using \(recipe.shortcut.displayName) to \(recipe.description) in \(target)")
        apply(.planning, run: run)
        return try await performNative(.pressShortcut(app: target, shortcut: recipe.shortcut), clause: clause, run: run)
    }

    private func preparePlanner(_ execution: CommandExecution, run: RunContext) async throws -> any ActionPlanning {
        if let planner = execution.planner { return planner }
        guard let planner = plannerFactory() else {
            if let failure = execution.resolutionFailure { throw failure }
            throw ActionExecutionError.unavailable
        }
        let prepared = try await prepareExternalTools(for: execution, run: run)
        try requireCurrent(run)
        execution.tools = NativeOpenAction.prependingTools(to: prepared)
        run.tools = execution.tools
        execution.planner = planner
        return planner
    }

    private func completeArguments(_ argumentsJSON: String, for spec: ActionToolSpec, run: RunContext) async throws -> String {
        guard spec.serverID != NativeOpenAction.serverID else { return argumentsJSON }
        let current = run.currentProcessIdentifier.map(Int.init).flatMap { $0 > 0 ? $0 : nil }
        var observation = run.observations[spec.serverID] ?? ObservationBinding(sessionLabel: run.sessionLabel)
        var completed = observation.completing(
            argumentsJSON: argumentsJSON, schemaJSON: spec.inputSchemaJSON, currentPID: current, toolName: spec.toolName
        )
        try ObservationHandles.validateTarget(completed, schemaJSON: spec.inputSchemaJSON)
        guard spec.toolName != "list_windows",
              let pid = observation.missingWindowPID(argumentsJSON: completed, schemaJSON: spec.inputSchemaJSON),
              let lister = run.tools.first(where: { $0.serverID == spec.serverID && $0.toolName == "list_windows" }) else { return completed }
        try run.budget.reserve()
        stepIndex = run.budget.used
        let listArguments = observation.completing(
            argumentsJSON: "{\"pid\":\(pid)}", schemaJSON: lister.inputSchemaJSON, currentPID: current, toolName: lister.toolName
        )
        let request = UUID()
        run.observationRequests[spec.serverID] = request
        let windows = try await ownedOperation(run: run) { [router] in
            try await router.execute(spec: lister, argumentsJSON: listArguments)
        }
        try requireCurrent(run)
        observation = try await processObservation(windows, spec: lister, request: request, focus: nil, run: run).binding
        completed = observation.completing(
            argumentsJSON: completed, schemaJSON: spec.inputSchemaJSON, currentPID: current, toolName: spec.toolName
        )
        return completed
    }

    private func processObservation(_ json: String, spec: ActionToolSpec, request: UUID, focus: Set<String>?,
                                    run: RunContext) async throws -> (binding: ObservationBinding, output: String?) {
        let binding = run.observations[spec.serverID] ?? ObservationBinding(sessionLabel: run.sessionLabel)
        let result = try await ObservationProjection.process(json: json, toolName: spec.toolName, binding: binding, focus: focus)
        try requireCurrent(run)
        run.refreshFocus()
        guard run.observationRequests[spec.serverID] == request else {
            throw ActionExecutionError.unsafeTarget("The observation changed. Inspect the target again.")
        }
        run.observations[spec.serverID] = result.binding
        return result
    }

    /// A successful early step that carried out this clause. Matched by the action the clause
    /// maps to; failing that, by the clause's words; and for steps inside an app, by position
    /// and tool, since repeating a shortcut or typed text would do it twice.
    private func earlyStep(matching clause: CommandClause, context: ActionPlanContext, run: RunContext) -> SpeculativeStepResult? {
        let available = run.earlySteps.filter { $0.succeeded && !run.consumedEarlySteps.contains($0.step.index) }
        guard !available.isEmpty else { return nil }
        let action = NativeClauseRouter.action(for: clause.text, context: clauseContext(context))
        if let action, let exact = available.first(where: { $0.step.action == action }) { return exact }
        let words = Self.clauseWords(clause.text)
        if let sameWords = available.first(where: { Self.clauseWords($0.step.clause) == words }) { return sameWords }
        if let action, action.actsInsideApp,
           let samePlace = available.first(where: { $0.step.index == clause.index && $0.step.action.toolName == action.toolName }) {
            return samePlace
        }
        return nil
    }

    private static func clauseWords(_ text: String) -> [String] {
        CommandLeadIn.trim(text).lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private func performTypeText(_ target: TypeTarget, clause: String, run: RunContext) async throws -> String {
        activityLog.append("Typing “\(NativeActionExecutor.clip(target.text, limit: 40))” in \(target.name)")
        apply(.planning, run: run)
        return try await performNative(.typeText(app: target.name, text: target.text), clause: clause, run: run)
    }

    private struct TypeTarget: Equatable {
        let name: String
        let text: String
    }

    private func typeTarget(_ recipe: NativeTypeRecipe, context: ActionPlanContext) -> TypeTarget? {
        if let target = NativeClauseRouter.typeTarget(recipe, context: clauseContext(context)) {
            return TypeTarget(name: target.app, text: target.text)
        }
        if let front = frontmostApp(), let url = resolveApp(front), isAppRunning(url) {
            return TypeTarget(name: url.deletingPathExtension().lastPathComponent, text: recipe.fullText)
        }
        return nil
    }

    private func recipeTarget(_ recipe: NativeAppRecipe, context: ActionPlanContext) -> String? {
        NativeClauseRouter.shortcutTarget(recipe, context: clauseContext(context))
    }

    /// Without MCP servers the planner still has the built-in actions, which cover what most
    /// spoken commands ask for ("I need the calculator"). Only a request scoped to a browser tab
    /// cannot start without its server.
    private func prepareExternalTools(for execution: CommandExecution, run: RunContext) async throws -> [ActionToolSpec] {
        do {
            let intent = HeuristicIntentExtractor.intent(for: execution.plan.command)
            return try await ownedOperation(run: run) { [router] in try await router.prepareTools(for: intent) }
        } catch let error as ActionExecutionError where error == .noMCPServersEnabled || error == .noTools {
            try requireCurrent(run)
            guard NativeOpenAction.plansWithBuiltInTools(execution.plan.command) else { throw error }
            agentLog.info("No MCP inventory; planning with the built-in tools only")
            execution.missingInventory = error
            return []
        }
    }

    @MainActor
    private func performStep(spec: ActionToolSpec, argumentsJSON rawArguments: String, dictated: Bool = false, run: RunContext) async throws -> String {
        dispatchPrecondition(condition: .onQueue(.main))
        try requireCurrent(run)
        if let failure = run.failedChange { throw failure }
        run.refreshFocus()
        run.requestedToolCalls += 1

        let argumentsJSON: String
        do {
            argumentsJSON = try await completeArguments(rawArguments, for: spec, run: run)
        } catch {
            run.lastToolFailure = error
            throw error
        }
        try requireCurrent(run)
        var targetSpec = spec
        if let observation = run.observations[spec.serverID], spec.risk.meansChange {
            targetSpec.observedTarget = observation.label(for: argumentsJSON)
        }
        let spec = targetSpec
        let cacheKey = "\(spec.id)|\(argumentsJSON)"
        let cacheable = !spec.requiresFreshObservation
        let reopensApp = spec.serverID == NativeOpenAction.serverID && spec.toolName == "open_app"
        if cacheable, let cached = run.toolResults[cacheKey],
           !reopensApp || cached.clauseIndex == run.clauseIndex || isFrontmostLaunch(cached.output) {
            apply(.toolReused(spec), run: run)
            return cached.output
        }
        if let launched = speculativeLaunch(satisfying: spec, argumentsJSON: argumentsJSON, run: run) {
            apply(.toolReused(spec), run: run)
            return launched.summary
        }

        if spec.risk.meansChange {
            if let failure = run.lastToolFailure { throw failure }
            guard !run.unconfirmedPrerequisite else {
                throw ActionExecutionError.unsafeTarget("An earlier step had no confirmed result. The command stopped before making changes.")
            }
            try run.budget.checkControl()
        }
        try run.budget.reserve()
        stepIndex = run.budget.used
        apply(.toolStarted(spec), run: run)
        do {
            let request = spec.compactObservation ? UUID() : nil
            if let request { run.observationRequests[spec.serverID] = request }
            var output = try await ownedOperation(run: run) { [router] in
                try await router.execute(spec: spec, argumentsJSON: argumentsJSON, dictated: dictated)
            }
            try requireCurrent(run)
            if let request {
                let result = try await processObservation(output, spec: spec, request: request, focus: run.focusTerms, run: run)
                output = result.output ?? ""
            }
            if spec.risk.meansChange { run.invalidateObservations() }
            if cacheable {
                run.toolResults[cacheKey] = .init(output: output, mutating: spec.risk.meansChange,
                                                  idempotent: !spec.risk.meansChange || reopensApp, clauseIndex: run.clauseIndex)
            }
            if spec.serverID == NativeOpenAction.serverID, spec.toolName == "open_app", let launched = NativeLaunchedApp(summary: output) {
                run.openedApps.removeAll { $0.processIdentifier == launched.processIdentifier }
                run.openedApps.append(launched)
            }
            run.lastToolFailure = nil
            stepIndex = run.budget.used
            apply(.toolFinished(spec, output), run: run)
            return output
        } catch {
            if spec.risk.meansChange {
                run.invalidateObservations()
                run.failedChange = error
            }
            run.lastToolFailure = error
            if !Task.isCancelled && !ActionErrorHandling.isCancellation(error) {
                if let action = error as? ActionExecutionError, case .approvalDenied = action {
                    apply(.toolDenied(spec), run: run)
                } else {
                    apply(.toolFailed(spec, ActionErrorHandling.userFacingMessage(for: error)), run: run)
                }
            }
            throw error
        }
    }

    private func isFrontmostLaunch(_ output: String) -> Bool {
        guard let launched = NativeLaunchedApp(summary: output), let front = frontmostApp() else { return false }
        return AppResolver.normalizedName(front) == AppResolver.normalizedName(launched.name)
    }

    private func speculativeLaunch(satisfying spec: ActionToolSpec, argumentsJSON: String, run: RunContext) -> NativeLaunchedApp? {
        guard let prior = run.speculative, let launched = prior.launched,
              run.clauseIndex == 0 || isFrontmostLaunch(launched.summary),
              spec.serverID == NativeOpenAction.serverID, spec.toolName == "open_app",
              case .openApp(let name)? = try? NativeOpenAction.decode(toolName: spec.toolName, argumentsJSON: argumentsJSON),
              let url = resolveApp(name) else { return nil }
        guard url.standardizedFileURL.path == prior.action.app.url.standardizedFileURL.path else { return nil }
        return run.windowReadyProcesses.contains(launched.processIdentifier) ? launched.withWindowReady(true) : launched
    }

    private func requireCurrent(_ run: RunContext) throws {
        dispatchPrecondition(condition: .onQueue(.main))
        try Task.checkCancellation()
        guard activeRun === run else { throw ActionExecutionError.cancelled }
        try run.budget.checkDeadline()
    }

    private func ownedOperation<Value: Sendable>(
        run: RunContext, operation: @escaping @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
        try requireCurrent(run)
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { throw ActionExecutionError.cancelled }
            try self.requireCurrent(run)
            return try await ActionDispatch.$budget.withValue(run.budget) {
                try await ActionDispatch.$clauseIndex.withValue(run.clauseIndex) { try await operation() }
            }
        }
        run.cancelOperations[id] = { task.cancel() }
        defer { run.cancelOperations[id] = nil }
        let value = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try requireCurrent(run)
        return value
    }

    private func apply(_ event: ActionPlanEvent, run: RunContext) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard activeRun === run else { return }
        checklist.apply(event)
        switch event {
        case .planning:
            phase = .planning
            settings.actionStatusText = "Thinking…"
        case .message(let text):
            liveMessage = text
        case .toolStarted(let spec):
            phase = .running
            activityLog.append("Running \(spec.displayName)…")
            settings.actionStatusText = "Running \(spec.displayName)…"
        case .toolFinished(let spec, _):
            activityLog.append("Finished \(spec.displayName)")
            settings.actionStatusText = "Working…"
        case .toolFailed(let spec, let message):
            activityLog.append("Failed \(spec.displayName): \(message)")
            settings.actionStatusText = "Failed \(spec.displayName)"
        case .toolDenied(let spec):
            activityLog.append("Denied \(spec.displayName)")
            settings.actionStatusText = "Denied \(spec.displayName)"
        case .toolReused(let spec):
            activityLog.append("Reused \(spec.displayName)")
            settings.actionStatusText = "Working…"
        }
    }

    private func finish(_ phase: Phase, run: RunContext) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard activeRun === run else { return }
        activeRun = nil
        runTask?.cancel()
        runTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        run.handoff?.cancelSteps()
        let cancellations = Array(run.cancelOperations.values)
        run.cancelOperations.removeAll()
        for cancel in cancellations { cancel() }
        run.toolResults.removeAll()
        if case .guided = run.directStep {
            guidance.onTargetLost = nil
            guidance.dismiss()
        }
        router.cancelPendingApprovals()
        audit.endTimeline()
        settings.isActionSessionActive = false
        settings.actionStatusText = ""
        switch phase {
        case .finished: checklist.finish(.succeeded)
        case .failed(let message): checklist.finish(.failed(message: message))
        default: checklist.finish(.cancelled)
        }
        if isListeningSessionActive(), let last = run.lastApp ?? run.openedApps.last ?? run.speculative?.launched {
            carriedApp = last.withWindowReady(true)
        }
        if case .finished(let message) = phase { liveMessage = message }
        if case .failed(let message) = phase {
            let issue = "Actions Mode: \(message)"
            settings.runtimeIssue = issue
            reportedRuntimeIssue = issue
        }
        self.phase = phase
        agentLog.info("Action session finished: \(String(describing: phase), privacy: .private)")
        startNextCommand()
    }

    private func startNextCommand() {
        guard !queue.isEmpty else { return }
        let next = queue.removeFirst()
        startCommand(next.text, handoff: next.handoff, request: next.guidance, pid: next.pid)
    }

    @MainActor
    final class StepBudget {
        let id = UUID()
        let inputRevision = UserInputActivity.shared.actionRevision
        let limit: Int
        let deadlineSeconds: Int
        let deadline: ContinuousClock.Instant
        private(set) var used = 0

        init(limit: Int, deadlineSeconds: Int = 180) {
            self.limit = max(1, limit)
            self.deadlineSeconds = max(minimumRunDeadlineSeconds, deadlineSeconds)
            deadline = .now + .seconds(self.deadlineSeconds)
        }

        convenience init(settings: AppSettings) {
            self.init(limit: settings.actionMaxSteps, deadlineSeconds: settings.actionRunDeadlineSeconds)
        }

        func checkDeadline() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw ActionExecutionError.runDeadlineExceeded(seconds: deadlineSeconds)
            }
        }

        func checkControl() throws {
            try checkDeadline()
            guard inputRevision == UserInputActivity.shared.actionRevision else {
                throw ActionExecutionError.unsafeTarget("You took control. The command stopped.")
            }
        }

        func reserve() throws {
            try checkDeadline()
            guard consume() else { throw ActionExecutionError.stepBudgetExceeded }
        }

        func early<Value: Sendable>(
            timeout: Int, operation: @escaping @MainActor @Sendable () async throws -> Value
        ) async throws -> Value {
            try reserve()
            let remaining = ContinuousClock.now.duration(to: deadline) / .seconds(1)
            let error: ActionExecutionError = remaining <= Double(timeout)
                ? .runDeadlineExceeded(seconds: deadlineSeconds) : .timedOut
            return try await AsyncTimeout.run(seconds: min(remaining, Double(timeout)), timeoutError: error) {
                try Task.checkCancellation()
                return try await operation()
            }
        }

        var remaining: Int { max(0, limit - used) }

        func consume() -> Bool {
            guard used < limit else { return false }
            used += 1
            return true
        }
    }
}
