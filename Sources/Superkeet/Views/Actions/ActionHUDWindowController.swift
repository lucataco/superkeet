import AppKit
import Combine
import SwiftUI

@MainActor
final class ActionHUDWindowController {
    static let shared = ActionHUDWindowController()

    struct Visibility: Equatable {
        enum AutoHideAction: Equatable {
            case hide
            case dismissOutcome
        }

        var hasPendingApproval = false
        var hasPendingPlan = false
        var phase = AgentSessionController.Phase.idle
        var hasSpeculativeActivity = false
        var isListening = false
        var hasQueuedCommands = false
        /// The compact pill is on (Settings ▸ Actions). Failures during a listening session then
        /// clear themselves instead of waiting for Dismiss.
        var compact = false
        /// The command ended in an answer from the planner rather than an action.
        var hasReply = false

        var typingFollowUp = false
        var guidance = ShowMeController.State.idle

        var isShown: Bool { guidance != .idle || hasPendingApproval || hasPendingPlan || phase.showsHUD || hasSpeculativeActivity || isListening }

        var wantsKeyboard: Bool { guidance == .entry || typingFollowUp || hasPendingApproval || hasPendingPlan }

        var autoHideAction: AutoHideAction? {
            guard guidance == .idle, !wantsKeyboard else { return nil }
            switch phase {
            case .finished: return isListening ? .dismissOutcome : .hide
            case .failed: return compact && isListening ? .dismissOutcome : nil
            default: return nil
            }
        }

        var autoHides: Bool { autoHideAction == .hide }

        var autoHideDelay: TimeInterval {
            if case .failed = phase { return ActionPillContent.failureDuration }
            if compact, hasReply, case .finished = phase { return ActionPillContent.replyDuration }
            if compact { return isListening ? ActionPillContent.confirmationDuration : 2.5 }
            return isListening || hasQueuedCommands ? 2 : 8
        }
    }

    private struct LiveInputs: Equatable {
        var hasSpeculativeActivity: Bool
        var isListening: Bool
        var hasQueuedCommands: Bool
    }

    private let highlights = ShowMeOverlay()
    private var panel: NSPanel?
    private var cancellables: Set<AnyCancellable> = []
    private var autoHideWorkItem: DispatchWorkItem?
    private var started = false
    private var visibility = Visibility()

    func start() {
        guard !started else { return }
        started = true

        let liveInputs = Publishers.CombineLatest4(
            SpeculativeLaunchCoordinator.shared.$activity,
            SpeculativeLaunchCoordinator.shared.$listening,
            AgentSessionController.shared.$queuedCommands,
            ListeningSessionController.shared.$isActive
        )
        .map { activity, listening, queued, sessionActive in
            LiveInputs(
                hasSpeculativeActivity: activity != nil,
                isListening: listening != nil || sessionActive,
                hasQueuedCommands: !queued.isEmpty
            )
        }
        .eraseToAnyPublisher()

        Publishers.CombineLatest4(
            ActionApprovalController.shared.$pending,
            ActionApprovalController.shared.$pendingPlan,
            AgentSessionController.shared.$phase,
            liveInputs.combineLatest(AgentSessionController.shared.guidance.$state, AgentSessionController.shared.guidance.$typingFollowUp)
        )
        .map { pending, plan, phase, pair in
            let (live, guidance, typingFollowUp) = pair
            return Visibility(
                hasPendingApproval: pending != nil,
                hasPendingPlan: plan != nil,
                phase: phase,
                hasSpeculativeActivity: live.hasSpeculativeActivity,
                isListening: live.isListening,
                hasQueuedCommands: live.hasQueuedCommands,
                compact: AppSettings.shared.actionHUDCompactPill,
                hasReply: !AgentSessionController.shared.checklist.replies.isEmpty,
                typingFollowUp: typingFollowUp,
                guidance: guidance
            )
        }
        .removeDuplicates()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.update($0) }
        .store(in: &cancellables)

        Publishers.CombineLatest4(
            AgentSessionController.shared.$checklist,
            AgentSessionController.shared.$queuedCommands,
            SpeculativeLaunchCoordinator.shared.$listening,
            AppSettings.shared.$isRecording
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.resizeIfShown() }
        .store(in: &cancellables)

        AgentSessionController.shared.guidance.$hint
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resizeIfShown() }
            .store(in: &cancellables)

        let pill = ActionPillModel.shared
        pill.start()
        pill.$presentation
            .map(\.isPill)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.resizeIfShown() }
            .store(in: &cancellables)

        // New words replace a failure line at once, so the outcome they cover is put away too.
        SpeculativeLaunchCoordinator.shared.$listening
            .map { !($0?.transcript.isEmpty ?? true) }
            .removeDuplicates()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.dismissFailureForNewSpeech()
            }
            .store(in: &cancellables)
    }

    private func dismissFailureForNewSpeech() {
        guard visibility.compact, case .failed = AgentSessionController.shared.phase, !visibility.wantsKeyboard,
              ActionPillModel.shared.presentation.isPill else { return }
        AgentSessionController.shared.reset()
    }

    private func update(_ visibility: Visibility) {
        let previous = self.visibility
        self.visibility = visibility
        if previous.guidance != visibility.guidance {
            if (previous.guidance == .idle) != (visibility.guidance == .idle) {
                HotkeyManager.shared.noteGuidanceActive(visibility.guidance != .idle)
            }
            highlights.update(visibility.guidance.controls)
        }
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil

        guard visibility.isShown else {
            hide()
            return
        }

        show(takingKeyboard: visibility.wantsKeyboard, releasingKeyboard: previous.wantsKeyboard && !visibility.wantsKeyboard)
        if visibility.autoHideAction != nil {
            scheduleAutoHide()
        }
    }

    private func scheduleAutoHide() {
        let expectedPhase = visibility.phase
        let item = DispatchWorkItem { [weak self] in
            guard let self, AgentSessionController.shared.phase == expectedPhase else { return }
            var current = self.visibility
            current.hasPendingApproval = ActionApprovalController.shared.pending != nil
            current.hasPendingPlan = ActionApprovalController.shared.pendingPlan != nil
            current.isListening = SpeculativeLaunchCoordinator.shared.listening != nil || ListeningSessionController.shared.isActive
            switch current.autoHideAction {
            case .hide:
                self.hide()
            case .dismissOutcome:
                AgentSessionController.shared.reset()
            case nil:
                break
            }
        }
        autoHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + visibility.autoHideDelay, execute: item)
    }

    private func show(takingKeyboard: Bool, releasingKeyboard: Bool) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        resize(panel)
        position(panel)
        if releasingKeyboard, panel.isKeyWindow {
            panel.orderOut(nil)
        }
        if takingKeyboard {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    private func resizeIfShown() {
        guard let panel, panel.isVisible else { return }
        resize(panel)
        position(panel)
    }

    private func resize(_ panel: NSPanel) {
        if let hosting = panel.contentView as? NSHostingView<ActionHUDView> {
            hosting.layoutSubtreeIfNeeded()
            panel.setContentSize(hosting.fittingSize)
        }
    }

    private func hide() {
        panel?.orderOut(nil)
        ActionPillModel.shared.hudHidden()
    }

    private func makePanel() -> NSPanel {
        let hosting = NSHostingView(rootView: ActionHUDView())
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.becomesKeyOnlyIfNeeded = true
        panel.contentView = hosting
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let settings = AppSettings.shared
        let clearance = Self.recordingOverlayClearance(
            isRecording: settings.isRecording, style: settings.overlayAnimationStyle
        )
        let isPill = visibility.guidance == .idle && ActionPillModel.shared.presentation.isPill
        panel.isMovableByWindowBackground = !isPill
        if isPill {
            let metrics = OverlayGeometry.notchMetrics(
                screenFrame: screen.frame,
                visibleFrame: visible,
                topSafeInset: screen.safeAreaInsets.top,
                auxiliaryTopLeft: screen.auxiliaryTopLeftArea,
                auxiliaryTopRight: screen.auxiliaryTopRightArea
            )
            panel.setFrameOrigin(OverlayGeometry.notchPillOrigin(
                size: size, screenFrame: screen.frame, visibleFrame: visible, metrics: metrics, clearance: clearance
            ))
            return
        }
        let x = visible.midX - size.width / 2
        let top = NSPoint(x: x, y: visible.maxY - size.height - 12 - clearance)
        let frame = NSRect(origin: top, size: size)
        let overlaps = highlights.frames.contains { $0.intersects(frame) }
        panel.setFrameOrigin(overlaps ? NSPoint(x: x, y: visible.minY + 12) : top)
    }

    static func recordingOverlayClearance(isRecording: Bool, style: OverlayAnimationStyle) -> CGFloat {
        isRecording && style.anchorsToTop ? 72 : 0
    }
}
