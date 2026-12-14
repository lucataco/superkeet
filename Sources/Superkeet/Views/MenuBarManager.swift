import SwiftUI
import AppKit
import Combine
import os.log

private let menuBarLog = Logger(subsystem: "com.superkeet.app", category: "MenuBar")

@MainActor
final class MenuBarManager: NSObject, ObservableObject, NSMenuDelegate {
    static let shared = MenuBarManager()

    private var statusItem: NSStatusItem?
    private let parakeetService = ParakeetService.shared
    private let settings = AppSettings.shared
    private let hotkeyManager = HotkeyManager.shared
    private let speculation = SpeculativeLaunchCoordinator.shared
    private let listeningSession = ListeningSessionController.shared
    private var settingsWindowController: NSWindowController?
    private var historyWindowController: NSWindowController?
    private var didShowMicrophoneDeniedAlert = false
    /// A take the user can still stop or cancel: asked for, starting, or recording.
    private var recordingRequested: Bool { parakeetService.take?.isOpen == true }
    private var isTakePending: Bool { parakeetService.take?.isPending == true }
    private var isWaitingForEngine: Bool { isTakePending && !settings.isDaemonRunning }
    private var recordingStateCancellable: AnyCancellable?
    private var sessionStatusCancellable: AnyCancellable?
    private var actionStateCancellable: AnyCancellable?

    /// A push-to-talk press too young to know whether it was meant. The take records from the
    /// first moment, but nothing is shown or played until the hold has lasted
    /// `PTTHotkeyPolicy.provisionalWindow`, so fn+arrow or a brushed key leaves no trace.
    private struct ProvisionalPress {
        let takeID: UUID
        var feedback: [@MainActor () -> Void] = []
    }
    private var provisionalPress: ProvisionalPress?
    private var provisionalConfirmation: DispatchWorkItem?

    func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Superkeet")
            button.image?.size = NSSize(width: 18, height: 18)
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem?.menu = menu

        recordingStateCancellable = settings.$isRecording
            .scan((false, false)) { ($0.1, $1) }
            .filter { $0.0 && !$0.1 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // A newer take may already be recording by the time this arrives.
                guard let self, !self.settings.isRecording else { return }
                self.updateMenuBarIcon(recording: false)
                AudioLevelMonitor.shared.stopMonitoring()
            }

        sessionStatusCancellable = parakeetService.$sessionStatus
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in self?.showSessionStatus(status) }

        actionStateCancellable = Publishers.CombineLatest(
            Publishers.CombineLatest4(
                settings.$isActionSessionActive,
                speculation.$listening.map { $0 != nil }.removeDuplicates(),
                settings.$isRecording,
                parakeetService.$take.map { $0?.phase }.removeDuplicates()
            ),
            listeningSession.$isActive
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            guard let self else { return }
            self.updateMenuBarIcon(recording: self.settings.isRecording)
        }
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusText: String
        if settings.isActionSessionActive {
            statusText = settings.actionStatusText.isEmpty ? "Working on it…" : settings.actionStatusText
        } else if isWaitingForEngine {
            statusText = EngineStatusText.whileStopped(daemonState: .starting, model: ModelProvisioning.shared.state, runtimeIssue: nil)
        } else if speculation.listening != nil || listeningSession.isActive {
            statusText = "Listening…"
        } else if parakeetService.take?.phase == .transcribing {
            statusText = "Transcribing…"
        } else if settings.isRecording {
            statusText = "Recording…"
        } else if !hotkeyManager.isListening {
            statusText = "Shortcuts are off. Turn on Accessibility."
        } else if !settings.isDaemonRunning {
            statusText = EngineStatusText.whileStopped(
                daemonState: parakeetService.daemonState, model: ModelProvisioning.shared.state, runtimeIssue: settings.runtimeIssue
            )
        } else {
            statusText = parakeetService.sessionStatus
        }
        let statusItem = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        let statusColor: NSColor = hotkeyManager.isListening ? .secondaryLabelColor : .systemOrange
        if let font = NSFont.systemFont(ofSize: 11, weight: .medium) as NSFont? {
            statusItem.attributedTitle = NSAttributedString(
                string: statusText,
                attributes: [.font: font, .foregroundColor: statusColor]
            )
        }
        menu.addItem(statusItem)

        if !hotkeyManager.isListening {
            let helpItem = NSMenuItem(title: "Open Accessibility Settings...", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            helpItem.target = self
            helpItem.image = NSImage(systemSymbolName: "lock.open", accessibilityDescription: "Accessibility")
            menu.addItem(helpItem)
        }

        menu.addItem(NSMenuItem.separator())

        if settings.isActionSessionActive || listeningSession.isActive || parakeetService.take?.kind == .command || AgentSessionController.shared.guidance.state != .idle {
            let stopItem = NSMenuItem(title: "Stop All Actions", action: #selector(stopAction), keyEquivalent: "")
            stopItem.target = self
            stopItem.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop All Actions")
            menu.addItem(stopItem)
            menu.addItem(NSMenuItem.separator())
        }

        let recordingShortcut = MenuKeyEquivalent(keyCode: settings.toggleHotkeyKeyCode, modifierFlags: settings.toggleHotkeyModifierFlags)
        if settings.isRecording {
            let stopItem = NSMenuItem(title: "Stop Recording", action: #selector(stopRecording), keyEquivalent: "")
            stopItem.target = self
            stopItem.image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop")
            recordingShortcut?.apply(to: stopItem)
            menu.addItem(stopItem)
        } else if recordingRequested {
            let cancelItem = NSMenuItem(title: "Cancel Starting Recording", action: #selector(cancelRecording), keyEquivalent: "")
            cancelItem.target = self
            menu.addItem(cancelItem)
        } else {
            let startItem = NSMenuItem(title: "Start Recording", action: #selector(startRecording), keyEquivalent: "")
            startItem.target = self
            startItem.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Record")
            startItem.isEnabled = parakeetService.take == nil
            recordingShortcut?.apply(to: startItem)
            menu.addItem(startItem)
        }

        menu.addItem(NSMenuItem.separator())

        addRecoveryItems(to: menu)

        if settings.actionsEnabled {
            let sessionActive = listeningSession.isActive
            let commandTitle = sessionActive ? "Stop Listening" : (settings.actionListeningSessionEnabled ? "Start Listening for Actions" : "Run an Action…")
            let commandItem = NSMenuItem(title: commandTitle, action: #selector(askSuperkeet), keyEquivalent: "")
            commandItem.target = self
            commandItem.image = NSImage(systemSymbolName: sessionActive ? "ear.trianglebadge.exclamationmark" : "wand.and.stars", accessibilityDescription: commandTitle)
            MenuKeyEquivalent(keyCode: settings.commandHotkeyKeyCode, modifierFlags: settings.commandHotkeyModifierFlags)?.apply(to: commandItem)
            menu.addItem(commandItem)

            let guide = NSMenuItem(title: "Show Me…", action: #selector(showMe), keyEquivalent: "")
            guide.target = self
            guide.image = NSImage(systemSymbolName: "scope", accessibilityDescription: "Locate a control")
            guide.isEnabled = !settings.isActionSessionActive && parakeetService.take?.kind != .dictation
            menu.addItem(guide)

            let autoApproveItem = NSMenuItem(title: "Auto-Approve Actions", action: #selector(toggleAutoApproveActions), keyEquivalent: "")
            autoApproveItem.target = self
            autoApproveItem.state = settings.actionApprovalPolicy == .autoApprove ? .on : .off
            menu.addItem(autoApproveItem)
        }

        if AppleIntelligenceAvailability.osSupportsActionsMode, !settings.actionsEnabled {
            let tryActions = NSMenuItem(title: "Try Actions Mode…", action: #selector(openActionsSettings), keyEquivalent: "")
            tryActions.target = self
            tryActions.image = NSImage(systemSymbolName: "wand.and.stars", accessibilityDescription: "Actions Mode")
            menu.addItem(tryActions)
        }

        let historyItem = NSMenuItem(title: "History", action: #selector(openHistory), keyEquivalent: "h")
        historyItem.target = self
        historyItem.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: "History")
        menu.addItem(historyItem)

        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")
        menu.addItem(settingsItem)

        let setupItem = NSMenuItem(title: "Run Setup Again...", action: #selector(runSetupAgain), keyEquivalent: "")
        setupItem.target = self
        setupItem.image = NSImage(systemSymbolName: "arrow.counterclockwise", accessibilityDescription: "Setup")
        menu.addItem(setupItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit Superkeet", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    private func addRecoveryItems(to menu: NSMenu) {
        let raw = parakeetService.lastRawTranscription
        let pasteItem = NSMenuItem(title: "Paste Last Transcript", action: #selector(pasteLastTranscript), keyEquivalent: "")
        pasteItem.target = self
        pasteItem.isEnabled = !parakeetService.lastTranscription.isEmpty && parakeetService.take == nil && hotkeyManager.accessibilityGranted
        MenuKeyEquivalent(keyCode: settings.pasteLastHotkeyKeyCode, modifierFlags: settings.pasteLastHotkeyModifierFlags)?.apply(to: pasteItem)
        menu.addItem(pasteItem)
        let actions: [(String, Selector, Bool)] = [
            ("Copy Last Transcript", #selector(copyLastTranscript), !parakeetService.lastTranscription.isEmpty),
            ("Copy Original Transcript", #selector(copyOriginalTranscript), !raw.isEmpty && raw != parakeetService.lastTranscription),
            ("Undo Text Changes and Copy", #selector(undoTextChanges), parakeetService.canUndoTextChanges)
        ]
        for (title, action, enabled) in actions {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }
        menu.addItem(.separator())
    }

    @objc private func copyLastTranscript() {
        PasteService.shared.copyToClipboard(parakeetService.lastTranscription)
    }

    /// Pastes the most recent transcript into the frontmost app, from the shortcut or the menu.
    @MainActor
    @objc func pasteLastTranscript() {
        guard parakeetService.take == nil, !parakeetService.lastTranscription.isEmpty,
              let target = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            NSSound.beep()
            return
        }
        Task { @MainActor in
            await Self.waitForModifiersToLift()
            self.parakeetService.pasteLastTranscription(into: target)
        }
    }

    /// The shortcut's own modifiers are still down when it fires, and a ⌘V posted on top of them
    /// can reach the app as a different shortcut. Waits for them, but not for long.
    private static func waitForModifiersToLift(timeout: Duration = .milliseconds(600)) async {
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline,
              !CGEventSource.flagsState(.combinedSessionState).isDisjoint(with: modifiers) {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @objc private func copyOriginalTranscript() {
        PasteService.shared.copyToClipboard(parakeetService.lastRawTranscription)
    }

    @objc private func undoTextChanges() {
        parakeetService.undoLastTextChanges()
    }

    @MainActor
    @objc func showMe() {
        guard settings.actionsEnabled, !AgentSessionController.shared.isRunning,
              parakeetService.take?.kind != .dictation else { return }
        if listeningSession.isActive || parakeetService.take?.kind == .command {
            listeningSession.stopAll()
        }
        AgentSessionController.shared.beginShowMeEntry()
    }

    @MainActor
    @objc private func askSuperkeet() {
        toggleCommandRecording()
    }

    @objc private func toggleAutoApproveActions() {
        dispatchPrecondition(condition: .onQueue(.main))
        let result = ActionApprovalPolicy.togglingAutoApprove(
            current: settings.actionApprovalPolicy,
            remembered: settings.actionApprovalPolicyBeforeAutoApprove
        )
        settings.actionApprovalPolicy = result.policy
        settings.actionApprovalPolicyBeforeAutoApprove = result.remembered
    }

    private func showSessionStatus(_ status: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let button = statusItem?.button else { return }
        button.title = ""
        button.toolTip = status
        button.setAccessibilityLabel("Superkeet: \(status)")
        NSAccessibility.post(element: button, notification: .announcementRequested, userInfo: [
            .announcement: status, .priority: NSAccessibilityPriorityLevel.high.rawValue
        ])
    }

    @MainActor
    @objc private func startRecording() {
        beginTake(kind: .dictation, trigger: .toggle)
    }

    @MainActor
    private func beginTake(kind: Take.Kind, trigger: Take.Trigger, provisional: Bool = false) {
        guard let take = parakeetService.requestTake(kind: kind, trigger: trigger) else {
            if parakeetService.take?.phase == .transcribing {
                menuBarLog.info("Recording requested while the previous take is still transcribing")
                NSSound.beep()
                parakeetService.sessionStatus = "Still transcribing the last recording…"
            }
            return
        }
        if provisional { beginProvisionalPress(for: take.id) }
        updateMenuBarIcon(recording: false)
        whenConfirmed(take.id) { [weak self] in
            // Starting the engine can take seconds (a model load, or the download on first use).
            guard let self, self.parakeetService.take?.id == take.id, self.isWaitingForEngine else { return }
            self.parakeetService.sessionStatus = RecordingStartFeedback.waitingForEngine.status
            if !self.listeningSession.isActive { RecordingOverlayWindowController.shared.showStarting() }
        }

        Task { @MainActor in
            await self.startRecordingFlow(take)
        }
    }

    @MainActor
    private func startRecordingFlow(_ take: Take) async {
        // False once this take was cancelled or replaced while the flow was waiting.
        let isCurrent = { self.parakeetService.take?.id == take.id }

        guard await MicrophoneAccess.ensureAccess() else {
            menuBarLog.error("Recording blocked: microphone access denied")
            guard isCurrent() else { return }
            whenConfirmed(take.id) { [weak self] in
                self?.startFailed(.microphoneDenied)
                self?.reportMicrophoneDenied()
            }
            return
        }
        guard isCurrent() else { return }

        do {
            if !settings.isDaemonRunning {
                try await parakeetService.startDaemon()
            }
        } catch {
            menuBarLog.error("Failed to restart daemon for recording: \(error.localizedDescription, privacy: .public)")
            guard isCurrent() else { return }
            if error is CancellationError {
                teardownRecordingUI(hideOverlay: true)
            } else {
                whenConfirmed(take.id) { [weak self] in self?.startFailed(.engineFailed) }
            }
            return
        }
        guard isCurrent() else { return }

        switch await parakeetService.startRecording(take.id) {
        case .started:
            break
        case .superseded:
            return
        case .failed:
            whenConfirmed(take.id) { [weak self] in self?.startFailed(.notStarted) }
            return
        }

        whenConfirmed(take.id) { [weak self] in self?.presentRecordingStarted(take) }
    }

    @MainActor
    private func presentRecordingStarted(_ take: Take) {
        guard parakeetService.take?.id == take.id else { return }
        updateMenuBarIcon(recording: true)
        guard !listeningSession.isActive else { return }
        CaptureSoundPlayer.play(.start)

        let style = settings.overlayAnimationStyle
        if style.showsOverlay {
            AudioLevelMonitor.shared.startMonitoring()
            RecordingOverlayWindowController.shared.show()
        }
    }

    // MARK: - Provisional push-to-talk

    private func beginProvisionalPress(for takeID: UUID) {
        provisionalConfirmation?.cancel()
        provisionalPress = ProvisionalPress(takeID: takeID)
        let confirmation = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.confirmProvisionalPress(takeID) }
        }
        provisionalConfirmation = confirmation
        DispatchQueue.main.asyncAfter(deadline: .now() + PTTHotkeyPolicy.provisionalWindow, execute: confirmation)
    }

    /// Runs `feedback` now, or once the press that opened the take has lasted long enough. A
    /// discarded press drops it.
    private func whenConfirmed(_ takeID: UUID, _ feedback: @escaping @MainActor () -> Void) {
        if provisionalPress?.takeID == takeID {
            provisionalPress?.feedback.append(feedback)
        } else {
            feedback()
        }
    }

    /// The press was meant: shows and plays whatever was held back. With no take named, confirms
    /// whichever press is open.
    private func confirmProvisionalPress(_ takeID: UUID? = nil) {
        guard let press = provisionalPress, takeID == nil || press.takeID == takeID else { return }
        dropProvisionalPress()
        press.feedback.forEach { $0() }
        updateMenuBarIcon(recording: settings.isRecording)
    }

    private func dropProvisionalPress() {
        provisionalConfirmation?.cancel()
        provisionalConfirmation = nil
        provisionalPress = nil
    }

    /// The push-to-talk press was a tap or the start of another shortcut. Ends its take without a
    /// sound or a notice.
    @MainActor
    func discardPushToTalk() {
        dropProvisionalPress()
        guard let take = parakeetService.take, take.trigger == .pushToTalk, take.isOpen else { return }
        menuBarLog.info("Discarding a push-to-talk take that was not meant")
        parakeetService.cancelRecording()
        parakeetService.sessionStatus = "Ready"
        teardownRecordingUI(hideOverlay: true)
    }

    /// A listening session ends here, since no engine state change would come to re-arm it.
    @MainActor
    private func startFailed(_ feedback: RecordingStartFeedback) {
        teardownRecordingUI()
        parakeetService.sessionStatus = feedback.status
        if listeningSession.isActive {
            listeningSession.startFailed()
        } else {
            NSSound.beep()
        }
        RecordingOverlayWindowController.shared.showNotice(feedback)
    }

    @MainActor
    private func reportMicrophoneDenied() {
        settings.runtimeIssue = MicrophoneAccess.deniedMessage
        guard !didShowMicrophoneDeniedAlert else { return }
        didShowMicrophoneDeniedAlert = true

        let alert = NSAlert()
        alert.messageText = "Microphone Access Needed"
        alert.informativeText = MicrophoneAccess.deniedMessage
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Microphone Settings")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            SystemSettingsLinks.openMicrophone()
        }
    }

    @MainActor
    private func teardownRecordingUI(hideOverlay: Bool = false) {
        // A take that never reached recording has nothing to transcribe; drop it.
        if isTakePending { parakeetService.cancelRecording() }
        updateMenuBarIcon(recording: false)
        AudioLevelMonitor.shared.stopMonitoring()
        if hideOverlay {
            RecordingOverlayWindowController.shared.hide()
        }
    }

    @MainActor
    @objc private func stopRecording() {
        stopTake(keepMicWarm: false)
    }

    @MainActor
    private func stopTake(keepMicWarm: Bool) {
        parakeetService.stopRecording(keepMicWarm: keepMicWarm)
        if !listeningSession.isActive { CaptureSoundPlayer.play(.stop) }
        // If the engine did not actually enter transcribing (nothing was recording), there is no
        // completion coming to dismiss the overlay, so hide it now.
        teardownRecordingUI(hideOverlay: parakeetService.take?.phase != .transcribing)
    }

    @MainActor
    @objc private func cancelRecording() {
        cancelTake(statusIfPending: "Recording cancelled")
    }

    @MainActor
    private func cancelTake(statusIfPending: String) {
        dropProvisionalPress()
        let wasPending = isTakePending
        parakeetService.cancelRecording()
        if wasPending { parakeetService.sessionStatus = statusIfPending }
        if !listeningSession.isActive { CaptureSoundPlayer.play(.stop) }
        teardownRecordingUI(hideOverlay: true)
    }

    @objc private func openHistory() {
        if let existingWindow = historyWindowController?.window, existingWindow.isVisible {
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hostingController = NSHostingController(rootView: HistoryView())
        let window = NSWindow(contentViewController: hostingController)
        window.setContentSize(NSSize(width: 480, height: 520))
        window.styleMask = [.titled, .closable, .resizable]
        window.title = "Superkeet - History"
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let controller = NSWindowController(window: window)
        self.historyWindowController = controller

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(historyWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
    }

    @objc private func historyWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === historyWindowController?.window else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.historyWindowController?.window === window else { return }
            self.historyWindowController = nil
        }
    }

    @objc private func openActionsSettings() {
        SettingsNavigation.shared.requestedTab = .actions
        openSettings()
    }

    @objc func openSettings() {
        if let existingWindow = settingsWindowController?.window, existingWindow.isVisible {
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hostingController = NSHostingController(rootView: SettingsView())
        let window = NSWindow(contentViewController: hostingController)
        window.setContentSize(NSSize(width: 800, height: 620))
        window.styleMask = [.titled, .closable, .resizable]
        window.title = ""
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 720, height: 540)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let controller = NSWindowController(window: window)
        self.settingsWindowController = controller

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsWindowWillClose),
            name: NSWindow.willCloseNotification,
            object: window
        )
    }

    @objc private func settingsWindowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === settingsWindowController?.window else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.settingsWindowController?.window === window else { return }
            self.settingsWindowController = nil
        }
    }

    @objc private func runSetupAgain() {
        SetupWindowSession.shared.present {
            SetupWindowSession.shared.close()
            NSApp.setActivationPolicy(.accessory)
        }
    }

    @objc private func openAccessibilitySettings() {
        _ = hotkeyManager.checkAccessibility()
        SystemSettingsLinks.openAccessibility()
        AccessibilityGrantRecovery.shared.noteOpenedSettings()
        hotkeyManager.accessibilityGranted = hotkeyManager.checkAccessibilitySilently()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    func updateMenuBarIcon(recording: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        // A press that may yet be discarded must not flash the icon.
        guard provisionalPress == nil else { return }
        if recording, speculation.listening == nil, !listeningSession.isActive {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            if let image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Superkeet - Recording")?
                .withSymbolConfiguration(config) {
                image.size = NSSize(width: 16, height: 18)
                image.isTemplate = false
                statusItem?.button?.image = image
            }
            statusItem?.button?.contentTintColor = nil
        } else {
            updateMenuBarIconForAction(active: settings.isActionSessionActive)
        }
    }

    func updateMenuBarIconForAction(active: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard provisionalPress == nil else { return }
        let listening = speculation.listening != nil || listeningSession.isActive
        guard !settings.isRecording || listening else { return }
        if active {
            setStatusImage("wand.and.stars", tint: .systemPurple, description: "Superkeet - Working")
        } else if isWaitingForEngine {
            setStatusImage("hourglass", tint: .systemOrange, description: "Superkeet - Getting ready")
        } else if listening {
            setStatusImage("waveform", tint: .systemBlue, description: "Superkeet - Listening")
        } else if parakeetService.take?.phase == .transcribing {
            setStatusImage("waveform", tint: .systemOrange, description: "Superkeet - Transcribing")
        } else {
            let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Superkeet")
            image?.size = NSSize(width: 18, height: 18)
            statusItem?.button?.image = image
            statusItem?.button?.contentTintColor = nil
        }
    }

    private func setStatusImage(_ symbolName: String, tint: NSColor, description: String) {
        let config = NSImage.SymbolConfiguration(paletteColors: [tint])
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: description)?
            .withSymbolConfiguration(config) {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = false
            statusItem?.button?.image = image
        }
        statusItem?.button?.contentTintColor = nil
    }

    @MainActor
    @objc private func stopAction() {
        listeningSession.stopAll()
    }

    @MainActor
    func toggleRecording() {
        if settings.isRecording {
            stopRecording()
        } else if recordingRequested {
            cancelRecording()
        } else {
            startRecording()
        }
    }

    @MainActor
    func startRecordingOnly() {
        guard !settings.isRecording && !recordingRequested else { return }
        beginTake(kind: .dictation, trigger: .pushToTalk, provisional: true)
    }

    @MainActor
    func stopPushToTalk() {
        // A release this handler sees was a real hold, even if the confirmation has not fired yet.
        confirmProvisionalPress()
        guard let take = parakeetService.take, take.trigger == .pushToTalk, take.isOpen else { return }
        if take.isPending {
            cancelTake(statusIfPending: RecordingStartFeedback.releasedEarly.status)
            RecordingOverlayWindowController.shared.showNotice(.releasedEarly)
            return
        }
        stopRecordingOnly()
    }

    @MainActor
    func stopRecordingOnly(keepMicWarm: Bool = false) {
        guard settings.isRecording || recordingRequested else { return }
        stopTake(keepMicWarm: keepMicWarm)
    }

    @MainActor
    func cancelRecordingOnly() {
        guard let take = parakeetService.take, take.phase != .cancelling else { return }
        cancelRecording()
    }

    @MainActor
    func startCommandPushToTalk() {
        guard settings.actionsEnabled, !settings.isRecording, !recordingRequested else { return }
        beginTake(kind: .command, trigger: .pushToTalk, provisional: true)
    }

    var isRecordingStartPending: Bool { recordingRequested }

    @MainActor
    func startCommandRecording() {
        guard settings.actionsEnabled, parakeetService.take == nil else { return }
        beginTake(kind: .command, trigger: .toggle)
        AgentSessionController.shared.prewarmPlanner()
    }

    @MainActor
    func toggleCommandRecording() {
        if settings.actionsEnabled, settings.actionListeningSessionEnabled {
            ListeningSessionController.shared.toggle()
            return
        }
        switch CommandModeTogglePolicy.action(
            actionsEnabled: settings.actionsEnabled,
            isRecording: settings.isRecording,
            recordingRequested: recordingRequested
        ) {
        case .ignore:
            return
        case .stop:
            if settings.isRecording {
                stopRecording()
            } else {
                cancelRecording()
            }
        case .start:
            beginTake(kind: .command, trigger: .toggle)
        }
    }
}
