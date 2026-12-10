import CoreGraphics
import Foundation

struct HotkeyConfig: Equatable, Sendable {
    var toggleKeyCode: Int
    var toggleModifiers: Int
    var pttKeyCode: Int
    var pttModifiers: Int
    var commandKeyCode: Int
    var commandModifiers: Int
    var commandPTTKeyCode: Int
    var commandPTTModifiers: Int
    var actionsEnabled: Bool
    var isRecording: Bool
    var isActionSessionActive: Bool
    var captureActive: Bool
    var pasteLastKeyCode: Int = -1
    var pasteLastModifiers: Int = 0

    static let fnKeyCode = 63
    static let escapeKeyCode = 53
}

enum HotkeyAction: Equatable, Sendable {
    case escape
    case toggle
    case pushToTalkStart
    case pushToTalkEnd
    /// The push-to-talk press turned out to be a tap or the start of another shortcut. The take it
    /// opened, dictation or command, is dropped without feedback.
    case pushToTalkDiscard
    case command
    case commandPushToTalkStart
    case commandPushToTalkEnd
    case pasteLast
}

struct HotkeyDecision: Equatable, Sendable {
    var consume: Bool
    var actions: [HotkeyAction]

    static let passThrough = HotkeyDecision(consume: false, actions: [])
    static func consumed(_ actions: HotkeyAction...) -> HotkeyDecision {
        HotkeyDecision(consume: true, actions: actions)
    }
}

/// Pure hotkey state machine. Owns the held-key state (push-to-talk, fn) so it can be driven from
/// the event tap thread; the consume/pass-through verdict must be returned synchronously to the
/// system, so nothing in here may block or hop threads.
struct HotkeyDecider: Sendable {
    private(set) var pttKeyDown = false
    private(set) var commandPTTKeyDown = false
    private(set) var fnKeyDown = false
    /// The push-to-talk press being held, kept so its first moments can still be taken back.
    private var hold: Hold?
    /// A key whose press was discarded while it is still physically down. Its repeats and its
    /// release are swallowed so a discarded press cannot start a second take.
    private var discardedKeyCode: Int?

    private struct Hold: Sendable {
        let keyCode: Int
        let isCommand: Bool
        let since: TimeInterval
        let modifiers: CGEventFlags
    }

    private static let significantModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    mutating func releasePushToTalk() -> [HotkeyAction] {
        fnKeyDown = false
        hold = nil
        var actions: [HotkeyAction] = []
        if pttKeyDown {
            pttKeyDown = false
            actions.append(.pushToTalkEnd)
        }
        if commandPTTKeyDown {
            commandPTTKeyDown = false
            actions.append(.commandPushToTalkEnd)
        }
        return actions
    }

    mutating func reset() {
        pttKeyDown = false
        commandPTTKeyDown = false
        fnKeyDown = false
        hold = nil
        discardedKeyCode = nil
    }

    private mutating func beginHold(keyCode: Int, isCommand: Bool, event: HotkeyEvent) {
        hold = Hold(
            keyCode: keyCode, isCommand: isCommand, since: event.timestamp,
            modifiers: event.flags.intersection(Self.significantModifiers)
        )
    }

    /// Ends the hold `keyCode` started. True when it was released too soon to have been meant.
    private mutating func endHold(keyCode: Int, at timestamp: TimeInterval) -> Bool {
        guard let held = hold, held.keyCode == keyCode else { return false }
        hold = nil
        return timestamp - held.since < PTTHotkeyPolicy.provisionalWindow
    }

    /// Another key pressed right after the push-to-talk key makes the pair a shortcut of its own.
    /// The other key is passed on untouched.
    private mutating func discardHoldForChord(_ event: HotkeyEvent, keyCode: Int) -> HotkeyDecision? {
        guard let held = hold, keyCode != held.keyCode,
              event.timestamp - held.since < PTTHotkeyPolicy.provisionalWindow else { return nil }
        switch event.type {
        case .keyDown:
            guard !event.isRepeat else { return nil }
        case .flagsChanged:
            // A modifier going down joins the chord; one coming up was held before the press.
            guard !event.flags.intersection(Self.significantModifiers).isSubset(of: held.modifiers) else { return nil }
        default:
            return nil
        }
        hold = nil
        if held.isCommand {
            commandPTTKeyDown = false
        } else {
            pttKeyDown = false
        }
        if held.keyCode != HotkeyConfig.fnKeyCode { discardedKeyCode = held.keyCode }
        return HotkeyDecision(consume: false, actions: [.pushToTalkDiscard])
    }

    private mutating func swallowDiscardedKey(_ event: HotkeyEvent, keyCode: Int) -> HotkeyDecision? {
        guard keyCode == discardedKeyCode, event.type != .flagsChanged else { return nil }
        if event.type == .keyDown, !event.isRepeat {
            // A fresh press: the discarded one must have been released without the tap seeing it.
            discardedKeyCode = nil
            return nil
        }
        if event.type == .keyUp { discardedKeyCode = nil }
        return .consumed()
    }

    mutating func decide(_ event: HotkeyEvent, config: HotkeyConfig) -> HotkeyDecision {
        if config.captureActive { return .passThrough }

        let keyCode = Int(event.keyCode)
        let flags = event.flags
        let isKeyDown = event.type == .keyDown

        let escapeModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift, .maskSecondaryFn]
        switch EscapeHotkeyPolicy.action(
            isKeyDown: isKeyDown,
            matchesEscape: keyCode == HotkeyConfig.escapeKeyCode && flags.isDisjoint(with: escapeModifiers),
            isRepeat: event.isRepeat,
            isRecording: config.isRecording,
            actionSessionActive: config.isActionSessionActive
        ) {
        case .ignore: break
        case .cancelAndPassThrough: return HotkeyDecision(consume: false, actions: [.escape])
        case .cancelAndConsume: return .consumed(.escape)
        }

        if let chord = discardHoldForChord(event, keyCode: keyCode) { return chord }
        if let swallowed = swallowDiscardedKey(event, keyCode: keyCode) { return swallowed }

        if event.type == .flagsChanged && keyCode == HotkeyConfig.fnKeyCode {
            return decideFnKey(event, config: config)
        }

        if config.actionsEnabled, keyCode == config.commandKeyCode, config.commandKeyCode != HotkeyConfig.fnKeyCode {
            switch ToggleHotkeyPolicy.action(
                isKeyDown: isKeyDown,
                matchesShortcut: Self.modifiersMatch(flags, required: config.commandModifiers),
                isRepeat: event.isRepeat
            ) {
            case .toggle: return .consumed(.command)
            case .consumeRepeat: return .consumed()
            case .ignore: break
            }
        }

        // Hold-to-talk for Actions Mode. A release always ends a recording the key started, even
        // if Actions Mode was switched off mid-press.
        if keyCode == config.commandPTTKeyCode, config.commandPTTKeyCode != HotkeyConfig.fnKeyCode,
           config.actionsEnabled || commandPTTKeyDown {
            switch PTTHotkeyPolicy.keyAction(
                isKeyDown: isKeyDown,
                pttAlreadyDown: commandPTTKeyDown,
                modifiersMatch: config.actionsEnabled && Self.modifiersMatch(flags, required: config.commandPTTModifiers)
            ) {
            case .ignore: break
            case .start:
                commandPTTKeyDown = true
                beginHold(keyCode: keyCode, isCommand: true, event: event)
                return .consumed(.commandPushToTalkStart)
            case .consumeRepeat: return .consumed()
            case .stop:
                commandPTTKeyDown = false
                return .consumed(endHold(keyCode: keyCode, at: event.timestamp) ? .pushToTalkDiscard : .commandPushToTalkEnd)
            }
        }

        switch ToggleHotkeyPolicy.action(
            isKeyDown: isKeyDown,
            matchesShortcut: keyCode == config.toggleKeyCode && Self.modifiersMatch(flags, required: config.toggleModifiers),
            isRepeat: event.isRepeat
        ) {
        case .toggle: return .consumed(.toggle)
        case .consumeRepeat: return .consumed()
        case .ignore: break
        }

        if keyCode == config.pttKeyCode, config.pttKeyCode != HotkeyConfig.fnKeyCode {
            switch PTTHotkeyPolicy.keyAction(
                isKeyDown: isKeyDown,
                pttAlreadyDown: pttKeyDown,
                modifiersMatch: Self.modifiersMatch(flags, required: config.pttModifiers)
            ) {
            case .ignore: break
            case .start:
                pttKeyDown = true
                beginHold(keyCode: keyCode, isCommand: false, event: event)
                return .consumed(.pushToTalkStart)
            case .consumeRepeat: return .consumed()
            case .stop:
                pttKeyDown = false
                return .consumed(endHold(keyCode: keyCode, at: event.timestamp) ? .pushToTalkDiscard : .pushToTalkEnd)
            }
        }

        // Last, so a shortcut the user already gave one of the keys above keeps its meaning.
        switch ToggleHotkeyPolicy.action(
            isKeyDown: isKeyDown,
            matchesShortcut: keyCode == config.pasteLastKeyCode && Self.modifiersMatch(flags, required: config.pasteLastModifiers),
            isRepeat: event.isRepeat
        ) {
        case .toggle: return .consumed(.pasteLast)
        case .consumeRepeat: return .consumed()
        case .ignore: break
        }

        return .passThrough
    }

    private mutating func decideFnKey(_ event: HotkeyEvent, config: HotkeyConfig) -> HotkeyDecision {
        let fnPressed = event.flags.contains(.maskSecondaryFn)
        let fnKeyCode = HotkeyConfig.fnKeyCode
        if config.toggleKeyCode == HotkeyConfig.fnKeyCode && config.toggleModifiers == 0 {
            if fnPressed && !fnKeyDown {
                fnKeyDown = true
                return .consumed(.toggle)
            } else if !fnPressed {
                fnKeyDown = false
            }
            return .passThrough
        }

        if config.pttKeyCode == HotkeyConfig.fnKeyCode && config.pttModifiers == 0 {
            if fnPressed && !fnKeyDown {
                fnKeyDown = true
                pttKeyDown = true
                beginHold(keyCode: fnKeyCode, isCommand: false, event: event)
                return .consumed(.pushToTalkStart)
            } else if !fnPressed && fnKeyDown {
                fnKeyDown = false
                // Not down any more when the press was discarded as part of another shortcut.
                guard pttKeyDown else { return .consumed() }
                pttKeyDown = false
                return .consumed(endHold(keyCode: fnKeyCode, at: event.timestamp) ? .pushToTalkDiscard : .pushToTalkEnd)
            }
            return .passThrough
        }

        if config.commandPTTKeyCode == HotkeyConfig.fnKeyCode && config.commandPTTModifiers == 0 && (config.actionsEnabled || commandPTTKeyDown) {
            if fnPressed && !fnKeyDown && config.actionsEnabled {
                fnKeyDown = true
                commandPTTKeyDown = true
                beginHold(keyCode: fnKeyCode, isCommand: true, event: event)
                return .consumed(.commandPushToTalkStart)
            } else if !fnPressed && commandPTTKeyDown {
                fnKeyDown = false
                commandPTTKeyDown = false
                return .consumed(endHold(keyCode: fnKeyCode, at: event.timestamp) ? .pushToTalkDiscard : .commandPushToTalkEnd)
            } else if !fnPressed && fnKeyDown {
                // The press was discarded as part of another shortcut; fn is free again.
                fnKeyDown = false
                return .consumed()
            }
            return .passThrough
        }

        return .passThrough
    }

    static func modifiersMatch(_ eventFlags: CGEventFlags, required: Int) -> Bool {
        let significant = significantModifiers
        if required == 0 {
            return eventFlags.isDisjoint(with: significant)
        }
        let requiredFlags = CGEventFlags(rawValue: UInt64(required))
        return eventFlags.intersection(significant) == requiredFlags.intersection(significant)
    }
}
