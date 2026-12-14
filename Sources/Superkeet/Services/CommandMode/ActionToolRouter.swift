import AppKit
import Foundation

/// Recovery attempts belong to the command which initiated the tool call.
enum ActionDispatch {
    @TaskLocal static var clauseIndex: Int?
    @TaskLocal static var budget: AgentSessionController.StepBudget?
}

@MainActor
protocol ActionMCPManaging: AnyObject, Sendable {
    func connectionGeneration(for id: UUID) -> UUID?
    func isConnected(to server: MCPServerConfiguration) -> Bool
    func connectIfNeeded(_ server: MCPServerConfiguration) async
    func allTools() -> [MCPToolDescriptor]
    func callTool(serverID: UUID, toolName: String, argumentsJSON: String, structured: Bool) async throws -> String
}

@MainActor
final class ActionToolRouter: ActionRouting {
    static let shared = ActionToolRouter()

    private let discoveryTimeout: Double
    private let manager: any ActionMCPManaging
    private let injectedConfigStore: MCPServerConfigStore?
    private var configStore: MCPServerConfigStore { injectedConfigStore ?? .shared }
    private let approvals: ActionApprovalController
    private let audit: ActionAuditStore
    private let settings: AppSettings
    private let nativeExecutor: any NativeActionExecuting
    private let callTool: @Sendable (UUID, String, String, Bool) async throws -> String

    init(
        discoveryTimeout: Double = 1.5,
        manager: (any ActionMCPManaging)? = nil,
        approvals: ActionApprovalController? = nil,
        audit: ActionAuditStore? = nil,
        settings: AppSettings? = nil,
        callTool: (@Sendable (UUID, String, String, Bool) async throws -> String)? = nil,
        nativeExecutor: (any NativeActionExecuting)? = nil,
        configStore: MCPServerConfigStore? = nil
    ) {
        self.discoveryTimeout = discoveryTimeout
        self.manager = manager ?? MCPClientManager.shared
        self.injectedConfigStore = configStore
        self.approvals = approvals ?? .shared
        self.audit = audit ?? .shared
        self.settings = settings ?? .shared
        self.nativeExecutor = nativeExecutor ?? NativeActionExecutor.shared
        let resolvedManager = self.manager
        self.callTool = callTool ?? { serverID, name, arguments, structured in
            try await resolvedManager.callTool(serverID: serverID, toolName: name, argumentsJSON: arguments, structured: structured)
        }
    }

    func prepareTools() async throws -> [ActionToolSpec] {
        try await prepareTools(for: ActionIntent(goal: "", action: .other))
    }

    func prepareTools(for intent: ActionIntent) async throws -> [ActionToolSpec] {
        dispatchPrecondition(condition: .onQueue(.main))
        try Task.checkCancellation()
        var servers = settings.actionsEnabled ? configStore.enabledServers : []
        guard !servers.isEmpty else { throw ActionExecutionError.noMCPServersEnabled }
        if intent.scope == .activeTab {
            servers = servers.filter { ActionToolFilter.isChromeAutomation($0.trimmedName) }
            guard ActionIntentPolicy.targetsActiveChromeTab(intent), servers.count == 1 else {
                throw ActionExecutionError.activeChromeTabUnavailable
            }
        }
        let pending = servers.filter { !manager.isConnected(to: $0) }
        if !pending.isEmpty, !hasReadyObserver(servers, for: intent) {
            await withTaskGroup(of: Void.self) { group in
                for server in pending {
                    group.addTask { [self] in await discover(server) }
                }
                for await _ in group where hasReadyObserver(servers, for: intent) {
                    group.cancelAll()
                    break
                }
            }
        }
        try Task.checkCancellation()
        let enabled = settings.actionsEnabled ? configStore.enabledServers : []
        guard !enabled.isEmpty else { throw ActionExecutionError.noMCPServersEnabled }
        let current = servers.filter { enabled.contains($0) && manager.isConnected(to: $0) }
        if intent.scope == .activeTab {
            guard current.count == 1, enabled.filter({ ActionToolFilter.isChromeAutomation($0.trimmedName) }).count == 1 else {
                throw ActionExecutionError.activeChromeTabUnavailable
            }
        }
        let enabledIDs = Set(current.map(\.id))
        let tools = manager.allTools().filter { enabledIDs.contains($0.serverID) }.map(ActionToolSpec.init(descriptor:))
        guard !tools.isEmpty else { throw ActionExecutionError.noTools }
        return ActionObservationPolicy.markingLiveObservations(tools).map { tool in
            var spec = tool
            spec.connectionGeneration = manager.connectionGeneration(for: spec.serverID)
            return spec
        }
    }

    private func discover(_ server: MCPServerConfiguration) async {
        guard settings.actionsEnabled, configStore.enabledServers.contains(server), !Task.isCancelled else { return }
        try? await AsyncTimeout.run(seconds: discoveryTimeout, timeoutError: MCPConnectionError.timedOut) { [manager] in
            await manager.connectIfNeeded(server)
        }
    }

    /// Only a known desktop capability can short-circuit discovery. A generic request
    /// or a named browser may need a different provider.
    private func hasReadyObserver(_ servers: [MCPServerConfiguration], for intent: ActionIntent) -> Bool {
        guard [.click, .scroll, .readScreen].contains(intent.action), intent.scope == nil, intent.browser == nil else { return false }
        let tools = manager.allTools()
        return servers.contains { server in
            guard manager.isConnected(to: server) else { return false }
            let names = Set(tools.filter { $0.serverID == server.id }.map(\.name))
            guard names.contains("get_window_state") else { return false }
            switch intent.action {
            case .click: return names.contains("click")
            case .scroll: return names.contains("scroll")
            default: return true
            }
        }
    }

    private func validateConnection(_ spec: ActionToolSpec) throws {
        guard let generation = spec.connectionGeneration else { return }
        guard settings.actionsEnabled, let server = configStore.enabledServers.first(where: { $0.id == spec.serverID }),
              manager.isConnected(to: server),
              manager.connectionGeneration(for: spec.serverID) == generation else {
            throw ActionExecutionError.unsafeTarget("The tool connection changed. Inspect the target again.")
        }
    }

    func execute(spec: ActionToolSpec, argumentsJSON: String) async throws -> String {
        try await execute(spec: spec, argumentsJSON: argumentsJSON, dictated: false)
    }

    func execute(spec: ActionToolSpec, argumentsJSON: String, dictated: Bool) async throws -> String {
        dispatchPrecondition(condition: .onQueue(.main))
        try Task.checkCancellation()
        try validateConnection(spec)
        let revision = UserInputActivity.shared.actionRevision
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let canonical = try canonicalSpec(spec)
        var argumentsJSON = ActionArgumentNormalizer.normalize(
            argumentsJSON: argumentsJSON,
            schemaJSON: canonical.inputSchemaJSON
        )
        if canonical.compactObservation {
            argumentsJSON = ActionArgumentNormalizer.applyingObservationDefaults(argumentsJSON: argumentsJSON, schemaJSON: canonical.inputSchemaJSON)
        }
        try ActionLimits.validateArguments(argumentsJSON)
        // Built-in actions decide their own approval exemption from their arguments (⌘N is
        // harmless, ⌘Q is not), so decode before consulting the policy.
        let nativeAction: NativeOpenAction? = canonical.serverID == NativeActionExecutor.serverID
            ? try NativeOpenAction.decode(toolName: canonical.toolName, argumentsJSON: argumentsJSON)
            : nil
        var resolved = nativeAction?.spec ?? canonical
        if let nativeAction, !dictated { resolved.approvalExempt = nativeAction.isApprovalExemptWhenChosenByModel }
        let spec = resolved

        var successOutcome = "succeeded"
        let asks = settings.actionApprovalPolicy.requiresApproval(for: spec)
        if asks {
            if approvals.isGranted(spec, argumentsJSON: argumentsJSON) {
                successOutcome = "succeeded (pre-approved)"
            } else {
                let request = ActionApprovalRequest(tool: spec, argumentsJSON: argumentsJSON)
                let decision = await approvals.request(request)
                guard !Task.isCancelled else {
                    record(spec, argumentsJSON, outcome: "cancelled")
                    throw ActionExecutionError.cancelled
                }
                guard decision == .approve else {
                    record(spec, argumentsJSON, outcome: "denied")
                    throw ActionExecutionError.approvalDenied(spec.displayName)
                }
            }
        } else if spec.risk.meansChange {
            successOutcome = "succeeded (auto-approved)"
        }

        let clock = ContinuousClock()
        let started = clock.now
        do {
            try Task.checkCancellation()
            try validateConnection(spec)
            if spec.risk.meansChange {
                try ActionDispatch.budget?.checkControl()
                guard UserInputActivity.shared.actionRevision == revision,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground else {
                    throw ActionExecutionError.unsafeTarget("Focus changed during approval. Review the target again.")
                }
            }
            let timeout = max(5, settings.actionTimeoutSeconds)
            let finalArguments = argumentsJSON
            let structured = spec.compactObservation
            let output = try await AsyncTimeout.run(
                seconds: Double(timeout),
                timeoutError: ActionExecutionError.timedOut
            ) { @MainActor [self] in
                try Task.checkCancellation()
                try validateConnection(spec)
                try ActionDispatch.budget?.checkDeadline()
                if spec.risk.meansChange { try ActionDispatch.budget?.checkControl() }
                if let nativeAction {
                    return try await nativeExecutor.execute(nativeAction)
                }
                do {
                    return try await callTool(spec.serverID, spec.toolName, finalArguments, structured)
                } catch {
                    try Task.checkCancellation()
                    guard spec.risk == .readOnly, !ActionErrorHandling.isCancellation(error), spec.toolName != "start_session",
                          let session = Self.endedSessionID(in: error.localizedDescription) else { throw error }
                    let arguments = try ActionJSON.encode(["session": session])
                    try validateConnection(spec)
                    try ActionDispatch.budget?.reserve()
                    _ = try await callTool(spec.serverID, "start_session", arguments, false)
                    try validateConnection(spec)
                    try ActionDispatch.budget?.reserve()
                    try Task.checkCancellation()
                    return try await callTool(spec.serverID, spec.toolName, finalArguments, structured)
                }
            }
            try validateConnection(spec)
            record(spec, argumentsJSON, outcome: successOutcome,
                   detail: ActionObservationPolicy.auditDetail(for: spec, output: output, structured: structured),
                   durationMs: Self.milliseconds(started.duration(to: clock.now)))
            if structured { return output }
            return ActionResultText.truncate(output, limit: ActionResultText.modelLimit)
        } catch {
            let cancelled = Task.isCancelled || ActionErrorHandling.isCancellation(error)
            record(spec, argumentsJSON, outcome: cancelled ? "cancelled" : "failed",
                   detail: ActionErrorHandling.userFacingMessage(for: error),
                   durationMs: Self.milliseconds(started.duration(to: clock.now)))
            throw error
        }
    }

    nonisolated static func milliseconds(_ duration: Duration) -> Int {
        Int(duration / .milliseconds(1))
    }

    nonisolated static func endedSessionID(in message: String) -> String? {
        guard let expression = try? NSRegularExpression(pattern: #"\bsession '([^'\r\n]+)' has ended\b"#, options: .caseInsensitive),
              let match = expression.firstMatch(in: message, range: NSRange(message.startIndex..., in: message)),
              let range = Range(match.range(at: 1), in: message) else { return nil }
        return String(message[range])
    }

    func requestPlanApproval(_ plan: ActionPlanApprovalRequest) async -> ActionPlanApprovalDecision {
        dispatchPrecondition(condition: .onQueue(.main))
        let decision = await approvals.requestPlan(plan)
        if settings.actionAuditEnabled {
            let outcome: String
            switch decision {
            case .approveAll: outcome = "plan approved"
            case .stepByStep: outcome = "plan step by step"
            case .deny: outcome = "plan denied"
            }
            audit.record(serverName: "superkeet", toolName: "plan", risk: .mutating,
                         argumentsJSON: (try? ActionJSON.encode(["steps": plan.steps.map(\.summary)])) ?? "{}",
                         outcome: outcome, commandID: ActionDispatch.budget?.id)
        }
        return decision
    }

    func cancelPendingApprovals() {
        dispatchPrecondition(condition: .onQueue(.main))
        approvals.cancelPending()
    }

    private func canonicalSpec(_ spec: ActionToolSpec) throws -> ActionToolSpec {
        guard spec.serverID == NativeActionExecutor.serverID else { return spec }
        guard let native = NativeOpenAction.tools.first(where: { $0.toolName == spec.toolName }) else {
            throw NativeOpenActionError.invalidArguments("Unknown built-in open tool '\(spec.toolName)'.")
        }
        return native
    }

    private func record(_ spec: ActionToolSpec, _ argumentsJSON: String, outcome: String, detail: String? = nil, durationMs: Int? = nil) {
        guard settings.actionAuditEnabled else { return }
        audit.record(
            serverName: spec.serverName,
            toolName: spec.toolName,
            risk: spec.risk,
            argumentsJSON: argumentsJSON,
            outcome: outcome,
            detail: detail,
            durationMs: durationMs,
            commandID: ActionDispatch.budget?.id,
            clauseIndex: ActionDispatch.clauseIndex
        )
    }
}
