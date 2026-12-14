import Foundation
import AppKit
import Carbon
import Combine
import os

private let hotkeyLog = Logger(subsystem: "com.superkeet.app", category: "HotkeyManager")

/// Global shortcut listener.
///
/// The CGEvent tap is a synchronous filter for every keystroke on the system, so it runs on its
/// own thread: a busy main thread (settings UI, readiness probes, SwiftUI layout) must never delay
/// typing in other apps or trip macOS's tap-timeout watchdog. The tap thread reads a lock-protected
/// `HotkeyConfig` snapshot, runs the pure `HotkeyDecider`, returns the consume verdict immediately,
/// and hops only the resulting actions back to the main thread.
final class HotkeyManager: ObservableObject, @unchecked Sendable {
    static let shared = HotkeyManager()

    @Published var isListening: Bool = false
    @Published var accessibilityGranted: Bool = false

    var onToggleHotkeyPressed: (() -> Void)?
    var onPushToTalkStarted: (() -> Void)?
    var onPushToTalkEnded: (() -> Void)?
    /// A push-to-talk press, for dictation or a command, that turned out not to be one.
    var onPushToTalkDiscarded: (() -> Void)?
    var onPasteLastHotkeyPressed: (() -> Void)?
    var onCommandHotkeyPressed: (() -> Void)?
    var onCommandPushToTalkStarted: (() -> Void)?
    var onCommandPushToTalkEnded: (() -> Void)?
    var onEscapePressed: (@MainActor () -> Void)?

    private let settings = AppSettings.shared
    private var retryTimer: Timer?
    private var permissionHealthTimer: Timer?
    private var pushToTalkWatchdogTimer: Timer?
    private var pushToTalkWatchdog = PushToTalkReleaseWatchdog()
    private var retainedSelf: Unmanaged<HotkeyManager>?
    private var tapThread: EventTapThread?
    private var configObservers: Set<AnyCancellable> = []
    private var hotkeyCaptureCount: Int = 0
    /// Tap-thread copy of `ListeningSessionController.isActive`. The controller is main-actor
    /// isolated; the snapshot lock is how Escape still sees an open session between utterances.
    private let listeningSessionActive = OSAllocatedUnfairLock(initialState: false)

    // Shared with the tap thread.
    private let decider = OSAllocatedUnfairLock(initialState: HotkeyDecider())
    private let config = OSAllocatedUnfairLock(initialState: HotkeyConfig.placeholder)
    private let tapPort = NSLock()
    private var eventTapStorage: CFMachPort?
    private let tapHealth = OSAllocatedUnfairLock(initialState: TapHealth())

    private struct TapHealth: Sendable {
        var reEnableCount = 0
        var windowStart = Date.distantPast
    }

    private init() {
        self.accessibilityGranted = checkAccessibilitySilently()
    }

    private var eventTap: CFMachPort? {
        get { tapPort.withLock { eventTapStorage } }
        set { tapPort.withLock { eventTapStorage = newValue } }
    }

    func checkAccessibilitySilently() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    func checkAccessibility() -> Bool {
        let trusted = AXIsProcessTrustedWithOptions(
            ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        )
        self.accessibilityGranted = trusted
        return trusted
    }

    func startListening() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard eventTap == nil else {
            hotkeyLog.info("Already listening, skipping startListening()")
            return
        }

        let accessible = checkAccessibilitySilently()
        hotkeyLog.info("Accessibility check: \(accessible ? "granted" : "NOT granted", privacy: .public)")
        guard accessible else {
            hotkeyLog.warning("Cannot create event tap without Accessibility permission")
            return
        }

        installConfigObservers()
        refreshConfigSnapshot()

        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let retained = Unmanaged.passRetained(self)
        let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: hotkeyCallback,
            userInfo: retained.toOpaque()
        )

        guard let tap = tap else {
            retained.release()
            hotkeyLog.error("Failed to create event tap. CGEvent.tapCreate returned nil.")
            return
        }

        self.retainedSelf = retained
        self.eventTap = tap
        tapHealth.withLock { $0 = TapHealth() }

        let thread = EventTapThread(tap: tap)
        thread.start()
        thread.waitUntilRunning()
        self.tapThread = thread

        hotkeyLog.info("Event tap listening on its own thread. Toggle=\(self.settings.toggleHotkeyDisplayName, privacy: .public), PTT=\(self.settings.pttHotkeyDisplayName, privacy: .public)")

        self.isListening = true
        startPermissionHealthCheck()
    }

    /// How often to confirm Accessibility is still granted while listening. Revoking it silently
    /// kills the event tap, so without this check shortcuts just stop working with no feedback.
    static let permissionHealthCheckInterval: TimeInterval = 30
    static let accessibilityRevokedMessage = "Accessibility access was turned off, so keyboard shortcuts stopped working. Turn it back on in System Settings → Privacy & Security → Accessibility."

    private func startPermissionHealthCheck() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard permissionHealthTimer == nil else { return }
        let timer = Timer(timeInterval: Self.permissionHealthCheckInterval, repeats: true) { [weak self] _ in
            self?.checkPermissionHealth()
        }
        // .common so the check still runs while a menu is open.
        RunLoop.main.add(timer, forMode: .common)
        permissionHealthTimer = timer
    }

    private func stopPermissionHealthCheck() {
        permissionHealthTimer?.invalidate()
        permissionHealthTimer = nil
    }

    private func checkPermissionHealth() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isListening, !checkAccessibilitySilently() else { return }
        hotkeyLog.error("Accessibility permission was revoked while listening; tearing down event tap")
        stopListening()
        accessibilityGranted = false
        settings.runtimeIssue = Self.accessibilityRevokedMessage
        startRetryTimer()
    }

    /// While a push-to-talk key is held, confirm it really is. Secure Event Input (password
    /// fields, 1Password, Terminal's Secure Keyboard Entry) hides key events from the tap, so the
    /// release can be missed and the recording would never stop. The physical key state is still
    /// readable, so poll it.
    static let pushToTalkWatchdogInterval: TimeInterval = 0.25

    private func startPushToTalkWatchdog() {
        dispatchPrecondition(condition: .onQueue(.main))
        pushToTalkWatchdog = PushToTalkReleaseWatchdog()
        guard pushToTalkWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: Self.pushToTalkWatchdogInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPushToTalkKeys() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pushToTalkWatchdogTimer = timer
    }

    private func stopPushToTalkWatchdog() {
        pushToTalkWatchdogTimer?.invalidate()
        pushToTalkWatchdogTimer = nil
    }

    private func checkPushToTalkKeys() {
        dispatchPrecondition(condition: .onQueue(.main))
        let (pttDown, commandDown) = decider.withLock { ($0.pttKeyDown, $0.commandPTTKeyDown) }
        guard pttDown || commandDown else {
            stopPushToTalkWatchdog()
            return
        }
        let snapshot = config.withLock { $0 }
        let held = (pttDown && PushToTalkReleaseWatchdog.isPhysicallyHeld(keyCode: snapshot.pttKeyCode))
            || (commandDown && PushToTalkReleaseWatchdog.isPhysicallyHeld(keyCode: snapshot.commandPTTKeyCode))
        guard pushToTalkWatchdog.observe(held: held) else { return }
        hotkeyLog.warning("Push-to-talk key is no longer held but its release was never seen (Secure Input: \(IsSecureEventInputEnabled())); stopping")
        stopPushToTalkWatchdog()
        let actions = decider.withLock { $0.releasePushToTalk() }
        MainActor.assumeIsolated { actions.forEach(perform) }
    }

    func stopListening() {
        dispatchPrecondition(condition: .onQueue(.main))
        stopRetryTimer()
        stopPermissionHealthCheck()
        stopPushToTalkWatchdog()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            tapThread?.stop()
            CFMachPortInvalidate(tap)
            retainedSelf?.release()
            retainedSelf = nil
        }
        tapThread = nil
        eventTap = nil
        self.isListening = false
        decider.withLock { $0.reset() }
    }

    func beginHotkeyCapture() {
        dispatchPrecondition(condition: .onQueue(.main))
        hotkeyCaptureCount += 1
        refreshConfigSnapshot()
        let actions = decider.withLock { $0.releasePushToTalk() }
        MainActor.assumeIsolated { actions.forEach(perform) }
    }

    func endHotkeyCapture() {
        dispatchPrecondition(condition: .onQueue(.main))
        hotkeyCaptureCount = max(0, hotkeyCaptureCount - 1)
        refreshConfigSnapshot()
    }

    func startRetryTimer() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard retryTimer == nil else { return }
        hotkeyLog.info("Starting accessibility retry timer (every 3s)")
        retryTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.isListening {
                self.stopRetryTimer()
                return
            }
            let trusted = AXIsProcessTrusted()
            if trusted {
                hotkeyLog.info("Accessibility now granted — retrying event tap creation")
                self.accessibilityGranted = true
                self.startListening()
                if self.isListening {
                    self.stopRetryTimer()
                    if self.settings.runtimeIssue == Self.accessibilityRevokedMessage {
                        self.settings.runtimeIssue = nil
                    }
                }
            }
        }
    }

    private func stopRetryTimer() {
        retryTimer?.invalidate()
        retryTimer = nil
    }

    private func installConfigObservers() {
        guard configObservers.isEmpty else { return }
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshConfigSnapshot() }
            .store(in: &configObservers)
        settings.$isRecording
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshConfigSnapshot() }
            .store(in: &configObservers)
        settings.$isActionSessionActive
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshConfigSnapshot() }
            .store(in: &configObservers)
    }

    private let showingGuidance = OSAllocatedUnfairLock(initialState: false)

    func noteGuidanceActive(_ active: Bool) {
        showingGuidance.withLock { $0 = active }
        refreshConfigSnapshot()
    }

    func noteListeningSessionActive(_ active: Bool) {
        listeningSessionActive.withLock { $0 = active }
        refreshConfigSnapshot()
    }

    private func refreshConfigSnapshot() {
        let snapshot = currentConfig()
        config.withLock { $0 = snapshot }
    }

    private func currentConfig() -> HotkeyConfig {
        HotkeyConfig(
            toggleKeyCode: settings.toggleHotkeyKeyCode,
            toggleModifiers: settings.toggleHotkeyModifierFlags,
            pttKeyCode: settings.pttHotkeyKeyCode,
            pttModifiers: settings.pttHotkeyModifierFlags,
            commandKeyCode: settings.commandHotkeyKeyCode,
            commandModifiers: settings.commandHotkeyModifierFlags,
            commandPTTKeyCode: settings.commandPTTHotkeyKeyCode,
            commandPTTModifiers: settings.commandPTTHotkeyModifierFlags,
            actionsEnabled: settings.actionsEnabled,
            isRecording: settings.isRecording || showingGuidance.withLock { $0 } || listeningSessionActive.withLock { $0 },
            isActionSessionActive: settings.isActionSessionActive,
            captureActive: hotkeyCaptureCount > 0,
            pasteLastKeyCode: settings.pasteLastHotkeyKeyCode,
            pasteLastModifiers: settings.pasteLastHotkeyModifierFlags
        )
    }

    @MainActor
    func handleEvent(_ event: HotkeyEvent) -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        let snapshot = currentConfig()
        let decision = decider.withLock { $0.decide(event, config: snapshot) }
        decision.actions.forEach(perform)
        return decision.consume
    }

    /// Tap-thread entry point. Must return without blocking; actions are dispatched to main.
    fileprivate nonisolated func handleTapEvent(_ event: HotkeyEvent, local: Bool) -> Bool {
        let snapshot = config.withLock { $0 }
        let decision = decider.withLock { $0.decide(event, config: snapshot) }
        if !decision.actions.isEmpty {
            let actions = decision.actions
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { actions.forEach { self?.perform($0) } }
            }
        }
        // A key that reaches another app may have moved its insertion point.
        if !decision.consume, event.type == .keyDown { UserInputActivity.shared.noteInput(local: local) }
        return decision.consume
    }

    fileprivate nonisolated func handleTapDisabled() {
        let released = decider.withLock { $0.releasePushToTalk() }
        if !released.isEmpty {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { released.forEach { self?.perform($0) } }
            }
        }

        let shouldReEnable: Bool = tapHealth.withLock { health in
            let now = Date()
            if now.timeIntervalSince(health.windowStart) > 10 {
                health.reEnableCount = 0
                health.windowStart = now
            }
            health.reEnableCount += 1
            return health.reEnableCount <= 5
        }

        if shouldReEnable {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
        } else {
            hotkeyLog.warning("Event tap disabled repeatedly, backing off. Will retry via timer.")
            DispatchQueue.main.async { [weak self] in
                self?.stopListening()
                self?.startRetryTimer()
            }
        }
    }

    @MainActor
    private func perform(_ action: HotkeyAction) {
        switch action {
        case .escape:
            hotkeyLog.info("Escape pressed while active — cancelling")
            onEscapePressed?()
        case .toggle:
            hotkeyLog.info("Toggle hotkey pressed")
            onToggleHotkeyPressed?()
        case .pushToTalkStart:
            hotkeyLog.info("PTT key pressed — starting recording")
            onPushToTalkStarted?()
            startPushToTalkWatchdog()
        case .pushToTalkEnd:
            hotkeyLog.info("PTT key released — stopping recording")
            onPushToTalkEnded?()
        case .pushToTalkDiscard:
            hotkeyLog.info("PTT press was a tap or part of another shortcut — discarding")
            onPushToTalkDiscarded?()
        case .pasteLast:
            hotkeyLog.info("Paste Last hotkey pressed")
            onPasteLastHotkeyPressed?()
        case .command:
            hotkeyLog.info("Command hotkey pressed")
            onCommandHotkeyPressed?()
        case .commandPushToTalkStart:
            hotkeyLog.info("Command PTT key pressed — starting command recording")
            onCommandPushToTalkStarted?()
            startPushToTalkWatchdog()
        case .commandPushToTalkEnd:
            hotkeyLog.info("Command PTT key released — stopping command recording")
            onCommandPushToTalkEnded?()
        }
    }
}

extension HotkeyConfig {
    static let placeholder = HotkeyConfig(
        toggleKeyCode: -1, toggleModifiers: 0,
        pttKeyCode: -1, pttModifiers: 0,
        commandKeyCode: -1, commandModifiers: 0,
        commandPTTKeyCode: -1, commandPTTModifiers: 0,
        actionsEnabled: false, isRecording: false, isActionSessionActive: false, captureActive: false
    )
}

private final class EventTapThread: Thread {
    private let source: CFRunLoopSource
    private let running = DispatchSemaphore(value: 0)
    private let loopLock = NSLock()
    private var loop: CFRunLoop?

    init(tap: CFMachPort) {
        self.source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        super.init()
        name = "com.superkeet.hotkey-tap"
        qualityOfService = .userInteractive
    }

    override func main() {
        let current = CFRunLoopGetCurrent()
        loopLock.withLock { loop = current }
        CFRunLoopAddSource(current, source, .commonModes)
        running.signal()
        CFRunLoopRun()
        CFRunLoopRemoveSource(current, source, .commonModes)
    }

    func waitUntilRunning() {
        running.wait()
    }

    func stop() {
        CFRunLoopSourceInvalidate(source)
        if let loop = loopLock.withLock({ loop }) {
            CFRunLoopStop(loop)
        }
    }
}

private func hotkeyCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo = userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        manager.handleTapDisabled()
        return Unmanaged.passUnretained(event)
    }
    if SyntheticKeyEvents.isSynthetic(event) {
        return Unmanaged.passUnretained(event)
    }

    let keyboard = HotkeyEvent(type: event.type, keyCode: event.getIntegerValueField(.keyboardEventKeycode),
                               flags: event.flags, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                               timestamp: ProcessInfo.processInfo.systemUptime)
    let local = event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(getpid())
    return manager.handleTapEvent(keyboard, local: local) ? nil : Unmanaged.passUnretained(event)
}

func displayNameForHotkey(keyCode: Int, modifierFlags: Int) -> String {
    var parts: [String] = []

    let flags = CGEventFlags(rawValue: UInt64(modifierFlags))
    if flags.contains(.maskControl) { parts.append("⌃") }
    if flags.contains(.maskAlternate) { parts.append("⌥") }
    if flags.contains(.maskShift) { parts.append("⇧") }
    if flags.contains(.maskCommand) { parts.append("⌘") }

    let keyName = keyCodeName(keyCode)
    parts.append(keyName)

    return parts.joined(separator: " ")
}

func keyCodeName(_ keyCode: Int) -> String {
    switch keyCode {
    case 0: return "A"
    case 1: return "S"
    case 2: return "D"
    case 3: return "F"
    case 4: return "H"
    case 5: return "G"
    case 6: return "Z"
    case 7: return "X"
    case 8: return "C"
    case 9: return "V"
    case 11: return "B"
    case 12: return "Q"
    case 13: return "W"
    case 14: return "E"
    case 15: return "R"
    case 16: return "Y"
    case 17: return "T"
    case 18: return "1"
    case 19: return "2"
    case 20: return "3"
    case 21: return "4"
    case 22: return "6"
    case 23: return "5"
    case 24: return "="
    case 25: return "9"
    case 26: return "7"
    case 27: return "-"
    case 28: return "8"
    case 29: return "0"
    case 30: return "]"
    case 31: return "O"
    case 32: return "U"
    case 33: return "["
    case 34: return "I"
    case 35: return "P"
    case 37: return "L"
    case 38: return "J"
    case 39: return "'"
    case 40: return "K"
    case 41: return ";"
    case 42: return "\\"
    case 43: return ","
    case 44: return "/"
    case 45: return "N"
    case 46: return "M"
    case 47: return "."
    case 36: return "Return"
    case 48: return "Tab"
    case 49: return "Space"
    case 51: return "Delete"
    case 53: return "Escape"
    case 63: return "fn"
    case 76: return "Enter"
    case 96: return "F5"
    case 97: return "F6"
    case 98: return "F7"
    case 99: return "F3"
    case 100: return "F8"
    case 101: return "F9"
    case 103: return "F11"
    case 105: return "F13"
    case 107: return "F14"
    case 109: return "F10"
    case 111: return "F12"
    case 113: return "F15"
    case 118: return "F4"
    case 119: return "End"
    case 120: return "F2"
    case 121: return "PageDown"
    case 122: return "F1"
    case 123: return "Left"
    case 124: return "Right"
    case 125: return "Down"
    case 126: return "Up"
    default: return "Key\(keyCode)"
    }
}

let standaloneHotkeyKeyCodes: Set<Int> = [
    63, // fn
    122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, // F1–F12
    105, 107, 113, 106, 64, 79, 80, 90 // F13–F20
]

/// The event tap consumes a matching hotkey in every app, so a shortcut must not be a key the user
/// types. Requires ⌘, ⌥ or ⌃ unless the key is fn or a function key. Shift alone is not enough:
/// ⇧A or ⇧Space would still swallow ordinary typing.
func hotkeyIsSafeToAssign(keyCode: Int, modifiers: Int) -> Bool {
    let requiredMask = CGEventFlags.maskCommand.rawValue
        | CGEventFlags.maskAlternate.rawValue
        | CGEventFlags.maskControl.rawValue
    if UInt64(truncatingIfNeeded: modifiers) & requiredMask != 0 { return true }
    return standaloneHotkeyKeyCodes.contains(keyCode)
}

private let reservedShortcuts: [(keyCode: Int, modifiers: CGEventFlags, name: String)] = [
    (0, .maskCommand, "Select All"), (1, .maskCommand, "Save"), (3, .maskCommand, "Find"),
    (4, .maskCommand, "Hide"), (6, .maskCommand, "Undo"), (6, [.maskCommand, .maskShift], "Redo"),
    (7, .maskCommand, "Cut"), (8, .maskCommand, "Copy"), (9, .maskCommand, "Paste"),
    (12, .maskCommand, "Quit"), (13, .maskCommand, "Close Window"), (46, .maskCommand, "Minimize"),
    (48, .maskCommand, "App Switcher"), (50, .maskCommand, "Cycle Windows"),
    (49, .maskCommand, "Spotlight"), (49, .maskControl, "Switch Input Source"),
    (49, [.maskControl, .maskCommand], "Emoji & Symbols"),
    (20, [.maskCommand, .maskShift], "Screenshot"), (21, [.maskCommand, .maskShift], "Screenshot"),
    (23, [.maskCommand, .maskShift], "Screenshot")
]

/// Standard editing and system shortcuts that the event tap would take away from every app.
func reservedShortcutName(keyCode: Int, modifiers: Int) -> String? {
    let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
    let pressed = UInt64(truncatingIfNeeded: modifiers) & relevant.rawValue
    return reservedShortcuts.first { $0.keyCode == keyCode && $0.modifiers.rawValue == pressed }?.name
}

struct PushToTalkReleaseWatchdog {
    static let requiredMisses = 2
    private(set) var misses = 0

    mutating func observe(held: Bool) -> Bool {
        misses = held ? 0 : misses + 1
        return misses >= Self.requiredMisses
    }

    static func isPhysicallyHeld(keyCode: Int) -> Bool {
        guard keyCode >= 0 else { return false }
        if keyCode == HotkeyConfig.fnKeyCode {
            return CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn)
        }
        return CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
    }
}

func hotkeyAssignmentsConflict(
    firstKeyCode: Int,
    firstModifiers: Int,
    secondKeyCode: Int,
    secondModifiers: Int
) -> Bool {
    firstKeyCode == secondKeyCode && firstModifiers == secondModifiers
}
