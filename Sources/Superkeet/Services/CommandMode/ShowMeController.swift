import AppKit

/// Each observer owns one window for one question. It has no input or tool execution API.
protocol ShowMeObserving: Sendable {
    func capture() async throws
    func find(_ request: ShowMeRequest) async throws -> [ShowMeControl]
    func refresh(_ controls: [ShowMeControl]) async throws -> [ShowMeControl]
}

/// The separate capability keeps location-only observers and visual hints read-only.
protocol WindowActing: Sendable {
    func perform(_ action: WindowAction, on control: ShowMeControl, revision: UInt64) async throws
}

protocol WindowTextFinding: Sendable {
    func findText(_ request: ShowMeRequest) async throws -> [ShowMeControl]
}

struct GuidedAction: Sendable {
    let operation: WindowAction
    let generation: UUID
    let control: ShowMeControl
    let appName: String
    let revision: UInt64

    var request: ActionApprovalRequest {
        var tool = ActionToolSpec(descriptor: MCPToolDescriptor(
            serverID: NativeOpenAction.serverID, serverName: "superkeet", name: operation.toolName,
            title: operation.title + " in " + appName, description: "Use the highlighted control once with Accessibility.",
            risk: .mutating, inputSchemaJSON: "{}"
        ))
        tool.observedTarget = control.title
        tool.requiresReview = true
        var request = ActionApprovalRequest(tool: tool, argumentsJSON: "{}")
        if case .fill(let value) = operation { request.replacementText = value }
        return request
    }
}

enum ShowMeError: LocalizedError {
    case permission, window, changed, limit, unsupported, unconfirmed, captureDenied, invalidValue, boundary

    var errorDescription: String? {
        switch self {
        case .permission: return "Allow Superkeet in System Settings → Privacy & Security → Accessibility, then try again."
        case .window: return "Focus an app window and try again."
        case .changed: return "The window or control changed. Ask again to locate it."
        case .unsupported: return "This control doesn’t support that action. Use the app directly."
        case .unconfirmed: return "I couldn’t verify the result. Check the app before trying again."
        case .captureDenied: return "Allow Screen Recording for Superkeet to find visible text in this window."
        case .invalidValue: return "Use a nonempty single line of up to 500 characters in a nonsecure field."
        case .boundary: return "The scroll area is already at that edge."
        case .limit: return "I couldn’t finish inspecting this window. Try a smaller window or open the relevant panel."
        }
    }
}

@MainActor
final class ShowMeController: ObservableObject {
    enum State: Equatable {
        case idle
        case capturing
        case entry
        case searching
        case showing([ShowMeControl])
        case message(String)

        var controls: [ShowMeControl] {
            if case .showing(let controls) = self { return controls }
            return []
        }
    }

    @Published private(set) var state = State.idle
    @Published private(set) var typingFollowUp = false
    @Published private(set) var hint: String?
    var hasWindowAction: Bool { requestedAction != nil }
    var onWindowActionEnded: (() -> Void)?
    private var requestedAction: WindowAction?
    private var review: ((GuidedAction) -> Void)?
    private var matches: [ShowMeControl] = []
    var canSwitch: Bool { matches.count == 2 && state.controls.count == 1 }
    var onTargetLost: (() -> Void)?
    private(set) var appName = ""
    private(set) var generation = UUID()
    private var task: Task<Void, Never>?
    private var observer: (any ShowMeObserving)?
    private var target: pid_t?
    private let frontmost: () -> pid_t?
    private let makeObserver: (pid_t) -> any ShowMeObserving
    private let interval: Duration
    private let lifetime: Duration

    init(
        frontmost: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        makeObserver: @escaping (pid_t) -> any ShowMeObserving = { ShowMeObserver(pid: $0) },
        interval: Duration = .milliseconds(125), lifetime: Duration = .seconds(15)
    ) {
        self.frontmost = frontmost
        self.makeObserver = makeObserver
        self.interval = interval
        self.lifetime = lifetime
    }

    func dismiss() {
        task?.cancel()
        task = nil
        observer = nil
        let wasAction = hasWindowAction
        requestedAction = nil
        review = nil
        matches.removeAll()
        typingFollowUp = false
        hint = nil
        target = nil
        generation = UUID()
        appName = ""
        let notify = onTargetLost
        onTargetLost = nil
        if state != .idle { state = .idle }
        notify?()
        if wasAction { onWindowActionEnded?() }
    }

    /// Capture before the text field becomes key. A submitted label cannot change the target.
    func begin(_ request: ShowMeRequest? = nil, expectedPID: pid_t? = nil, review: ((GuidedAction) -> Void)? = nil) {
        dismiss()
        self.review = review
        requestedAction = request?.action
        guard let pid = frontmost(), expectedPID == nil || expectedPID == pid else {
            message(ShowMeError.window.localizedDescription)
            return
        }
        target = pid
        appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Current window"
        let source = makeObserver(pid)
        observer = source
        state = .capturing
        task = Task { [weak self] in
            do {
                try await source.capture()
                guard let self, self.isCurrent() else { return }
                if let request { self.search(request) } else { self.state = .entry }
            } catch {
                if !Task.isCancelled { self?.message(error.localizedDescription) }
            }
        }
    }

    func submit(_ text: String) {
        guard state == .entry else { return }
        search(ShowMeRequest(typed: text))
    }

    func submitAction(_ text: String) {
        guard state == .entry else { return }
        guard let request = ShowMeRequest.windowCommand(text) else {
            hint = "Try “scroll down”, “click the Save button” or “fill Name with Ada”."
            return
        }
        search(request)
    }

    func submitVisual(_ text: String) {
        guard state == .entry else { return }
        search(ShowMeRequest(visibleText: text), visual: true)
    }

    private func search(_ request: ShowMeRequest, visual: Bool = false) {
        guard let observer, isCurrent() else { return }
        guard !request.query.isEmpty else {
            message("Name a control, such as “Show me the Export button”.")
            return
        }
        if case .fill(let value) = request.action, !WindowAction.validValue(value) {
            message(ShowMeError.invalidValue.localizedDescription)
            return
        }
        requestedAction = request.action
        hint = nil
        state = .searching
        task = Task { [weak self] in
            do {
                var controls: [ShowMeControl]
                if visual {
                    guard let finder = observer as? any WindowTextFinding else { throw ShowMeError.unsupported }
                    controls = try await AsyncTimeout.run(seconds: 10, timeoutError: ShowMeError.limit) {
                        try await finder.findText(request)
                    }
                } else {
                    controls = try await observer.find(request)
                    // Give newly opened panels a short chance to render. Never retry a write.
                    if controls.isEmpty, request.action != nil {
                        try await Task.sleep(for: .milliseconds(150))
                        guard self?.isCurrent() == true else { return }
                        controls = try await observer.find(request)
                    }
                }
                guard let self, self.isCurrent() else { return }
                if controls.isEmpty {
                    self.message("I couldn’t find that control in \(self.appName). Try its visible label or open the relevant menu.")
                } else if controls.count > 6 {
                    self.message("I found several matches. Try a more specific label.")
                } else {
                    self.matches = controls
                    self.track(controls)
                }
            } catch {
                if !Task.isCancelled { self?.message(error.localizedDescription) }
            }
        }
    }

    func editFollowUp(_ editing: Bool, generation: UUID) {
        guard self.generation == generation, !state.controls.isEmpty, onTargetLost == nil else { return }
        hint = nil
        typingFollowUp = editing
    }

    func followUp(_ text: String, generation: UUID) -> ActionSteering? {
        guard self.generation == generation, !state.controls.isEmpty, isCurrent(), onTargetLost == nil else { return nil }
        guard let command = ActionSteering.parse(text) else {
            hint = "Try a number, “the other one”, “click it” or “wait”."
            return nil
        }
        typingFollowUp = false
        return command
    }

    func choose(_ id: Int, generation: UUID) {
        guard self.generation == generation, state.controls.count > 1,
              let control = state.controls.first(where: { $0.id == id }) else { return }
        select([control])
    }

    func selectMatch(number: Int?, expectedPID: pid_t?) {
        guard !state.controls.isEmpty, isCurrent(), expectedPID == nil || target == expectedPID else {
            unavailable()
            return
        }
        if let number, number > 0, number <= matches.count {
            select([matches[number - 1]])
        } else if number == nil, canSwitch, let other = matches.first(where: { $0.id != state.controls.first?.id }) {
            select([other])
        } else {
            if matches.count > 1, state.controls.count == 1 { select(matches) }
            hint = matches.count == 1 ? "There’s only one match." : "Say a number from 1 to \(matches.count)."
        }
    }

    private func select(_ controls: [ShowMeControl]) {
        task?.cancel()
        generation = UUID()
        typingFollowUp = false
        hint = nil
        state = .searching
        track(controls)
    }

    private func unavailable() {
        dismiss()
        message("Ask me to show a control first.")
    }

    func prepareAction(_ operation: WindowAction, expectedPID: pid_t?) -> GuidedAction? {
        guard !state.controls.isEmpty, isCurrent(), expectedPID == nil || target == expectedPID else {
            unavailable()
            return nil
        }
        guard state.controls.count == 1, let control = state.controls.first else {
            hint = "Choose a number before asking me to click."
            return nil
        }
        guard control.enabled, !control.isVisualHint, operation.accepts(control),
              requestedAction == nil || requestedAction == operation, observer is any WindowActing else {
            hint = "This result is for guidance only. Use the app directly."
            return nil
        }
        hint = nil
        typingFollowUp = false
        return GuidedAction(operation: operation, generation: generation, control: control, appName: appName, revision: UserInputActivity.shared.actionRevision)
    }

    func perform(_ action: GuidedAction) async throws {
        try Task.checkCancellation()
        guard generation == action.generation, state.controls == [action.control],
              UserInputActivity.shared.actionRevision == action.revision, target == frontmost(),
              let driver = observer as? any WindowActing else { throw ShowMeError.changed }
        // Once committed, never retry or mistake a resulting window change for a stale approval.
        onTargetLost = nil
        task?.cancel()
        try await driver.perform(action.operation, on: action.control, revision: action.revision)
    }

    private func track(_ controls: [ShowMeControl]) {
        guard let observer else { return }
        let operation = requestedAction
        let deadline = ContinuousClock.now + (controls.count > 1 ? lifetime * 2 : lifetime)
        let interval = interval
        task = Task { [weak self] in
            var needsReview = controls.count == 1
            do {
                while ContinuousClock.now < deadline {
                    guard self?.isCurrent() == true else { return }
                    let current = try await observer.refresh(controls)
                    guard self?.isCurrent() == true else { return }
                    guard current.map(\.id) == controls.map(\.id) else { throw ShowMeError.changed }
                    if self?.state != .showing(current) {
                        if self?.onTargetLost != nil { self?.dismiss(); return }
                        self?.state = .showing(current)
                    }
                    if needsReview, let operation {
                        needsReview = false
                        if let action = self?.prepareAction(operation, expectedPID: nil) { self?.review?(action) }
                    }
                    try await Task.sleep(for: interval)
                }
                if !Task.isCancelled { self?.dismiss() }
            } catch {
                if !Task.isCancelled { self?.message(error.localizedDescription) }
            }
        }
    }

    private func isCurrent() -> Bool {
        guard !Task.isCancelled else { return false }
        guard let target, target == frontmost() else { dismiss(); return false }
        return true
    }

    private func message(_ text: String) {
        if onTargetLost != nil { dismiss(); return }
        let wasAction = hasWindowAction
        requestedAction = nil
        review = nil
        matches.removeAll()
        typingFollowUp = false
        hint = nil
        state = .message(text)
        observer = nil
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self?.dismiss() }
        }
        if wasAction { onWindowActionEnded?() }
    }
}
