import AppKit

/// Each observer owns one window for one question. It has no input or tool execution API.
protocol ShowMeObserving: Sendable {
    func capture() async throws
    func find(_ request: ShowMeRequest) async throws -> [ShowMeControl]
    func refresh(_ controls: [ShowMeControl]) async throws -> [ShowMeControl]
}

/// A read-only observer cannot dispatch. Only an explicit, reviewed follow-up uses this capability.
protocol ShowMePressing: Sendable {
    func press(_ control: ShowMeControl, revision: UInt64) async throws
}

struct GuidedPress: Sendable {
    let generation: UUID
    let control: ShowMeControl
    let appName: String
    let revision: UInt64

    var request: ActionApprovalRequest {
        var tool = ActionToolSpec(descriptor: MCPToolDescriptor(
            serverID: NativeOpenAction.serverID, serverName: "superkeet", name: "press_control",
            title: "Press in " + appName, description: "Press the highlighted control once using Accessibility.",
            risk: .mutating, inputSchemaJSON: "{}"
        ))
        tool.observedTarget = control.title
        tool.requiresReview = true
        return ActionApprovalRequest(tool: tool, argumentsJSON: "{}")
    }
}

enum ShowMeError: LocalizedError {
    case permission, window, changed, limit, unsupported, unconfirmed

    var errorDescription: String? {
        switch self {
        case .permission: return "Allow Superkeet in System Settings → Privacy & Security → Accessibility, then try again."
        case .window: return "Focus an app window and try again."
        case .changed: return "The window or control changed. Ask again to locate it."
        case .unsupported: return "This control can’t be pressed here. Use the app directly."
        case .unconfirmed: return "The app didn’t confirm the press. Check it before trying again."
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
    }

    /// Capture before the text field becomes key. A submitted label cannot change the target.
    func begin(_ request: ShowMeRequest? = nil, expectedPID: pid_t? = nil) {
        dismiss()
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

    private func search(_ request: ShowMeRequest) {
        guard let observer, isCurrent() else { return }
        guard !request.query.isEmpty else {
            message("Name a control, such as “Show me the Export button”.")
            return
        }
        state = .searching
        task = Task { [weak self] in
            do {
                let controls = try await observer.find(request)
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

    func preparePress(expectedPID: pid_t?) -> GuidedPress? {
        guard !state.controls.isEmpty, isCurrent(), expectedPID == nil || target == expectedPID else {
            unavailable()
            return nil
        }
        guard state.controls.count == 1, let control = state.controls.first else {
            hint = "Choose a number before asking me to click."
            return nil
        }
        guard control.canRequestPress, observer is any ShowMePressing else {
            hint = "This is a location hint only. Open the menu or enable the control first."
            return nil
        }
        hint = nil
        typingFollowUp = false
        return GuidedPress(generation: generation, control: control, appName: appName, revision: UserInputActivity.shared.actionRevision)
    }

    func press(_ action: GuidedPress) async throws {
        try Task.checkCancellation()
        guard generation == action.generation, state.controls == [action.control],
              UserInputActivity.shared.actionRevision == action.revision, target == frontmost(),
              let driver = observer as? any ShowMePressing else { throw ShowMeError.changed }
        // Once committed, never retry or mistake a resulting window change for a stale approval.
        onTargetLost = nil
        task?.cancel()
        try await driver.press(action.control, revision: action.revision)
    }

    private func track(_ controls: [ShowMeControl]) {
        guard let observer else { return }
        let deadline = ContinuousClock.now + (controls.count > 1 ? lifetime * 2 : lifetime)
        let interval = interval
        task = Task { [weak self] in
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
        matches.removeAll()
        typingFollowUp = false
        hint = nil
        state = .message(text)
        observer = nil
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { self?.dismiss() }
        }
    }
}
