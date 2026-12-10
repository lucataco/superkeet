import CoreGraphics
import XCTest
@testable import Superkeet

final class HotkeyDeciderTests: XCTestCase {
    private let optionSpace = 524_288
    private let optionShiftSpace = 655_360

    private func config(
        toggle: (Int, Int) = (49, 524_288),
        ptt: (Int, Int) = (63, 0),
        command: (Int, Int) = (49, 655_360),
        commandPTT: (Int, Int) = (49, 393_216),
        actionsEnabled: Bool = false,
        isRecording: Bool = false,
        actionActive: Bool = false,
        capture: Bool = false
    ) -> HotkeyConfig {
        HotkeyConfig(
            toggleKeyCode: toggle.0, toggleModifiers: toggle.1,
            pttKeyCode: ptt.0, pttModifiers: ptt.1,
            commandKeyCode: command.0, commandModifiers: command.1,
            commandPTTKeyCode: commandPTT.0, commandPTTModifiers: commandPTT.1,
            actionsEnabled: actionsEnabled,
            isRecording: isRecording,
            isActionSessionActive: actionActive,
            captureActive: capture
        )
    }

    private var now: TimeInterval = 0

    /// Events are a second apart unless a test gives a time, so every hold is long enough to count.
    private func time(_ at: TimeInterval?) -> TimeInterval {
        now = at ?? now + 1
        return now
    }

    private func key(
        _ code: Int64, _ flags: CGEventFlags = [], down: Bool = true, repeat isRepeat: Bool = false, at: TimeInterval? = nil
    ) -> HotkeyEvent {
        HotkeyEvent(type: down ? .keyDown : .keyUp, keyCode: code, flags: flags, isRepeat: isRepeat, timestamp: time(at))
    }

    private func fn(pressed: Bool, at: TimeInterval? = nil) -> HotkeyEvent {
        HotkeyEvent(type: .flagsChanged, keyCode: 63, flags: pressed ? .maskSecondaryFn : [], isRepeat: false, timestamp: time(at))
    }

    private func modifier(_ code: Int64, _ flags: CGEventFlags, at: TimeInterval) -> HotkeyEvent {
        HotkeyEvent(type: .flagsChanged, keyCode: code, flags: flags, isRepeat: false, timestamp: time(at))
    }

    private let discardAndPassOn = HotkeyDecision(consume: false, actions: [.pushToTalkDiscard])

    // MARK: - Provisional push-to-talk

    func testATapOfThePushToTalkKeyIsDiscarded() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 10), config: config()), .consumed(.pushToTalkStart))
        XCTAssertEqual(decider.decide(fn(pressed: false, at: 10.29), config: config()), .consumed(.pushToTalkDiscard))
        XCTAssertFalse(decider.pttKeyDown)

        XCTAssertEqual(decider.decide(fn(pressed: true, at: 20), config: config()), .consumed(.pushToTalkStart))
        XCTAssertEqual(decider.decide(fn(pressed: false, at: 20.3), config: config()), .consumed(.pushToTalkEnd), "the window is exclusive")
    }

    func testAnotherKeyRightAfterFnMakesItAShortcutNotATake() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 10), config: config()), .consumed(.pushToTalkStart))
        // fn+Left: the arrow goes to the app untouched and the take is dropped.
        XCTAssertEqual(decider.decide(key(123, .maskSecondaryFn, at: 10.1), config: config()), discardAndPassOn)
        XCTAssertFalse(decider.pttKeyDown)
        XCTAssertEqual(decider.decide(key(123, .maskSecondaryFn, at: 10.15), config: config()), .passThrough, "discarded once")
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 10.2), config: config()), .passThrough, "fn is still down")
        XCTAssertEqual(decider.decide(fn(pressed: false, at: 11), config: config()), .consumed(), "its release ends nothing")
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 12), config: config()), .consumed(.pushToTalkStart), "and fn works again")
    }

    func testAKeyPressedLaterInTheHoldDoesNotEndIt() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 10), config: config()), .consumed(.pushToTalkStart))
        XCTAssertEqual(decider.decide(key(123, .maskSecondaryFn, at: 10.3), config: config()), .passThrough)
        XCTAssertTrue(decider.pttKeyDown)
        XCTAssertEqual(decider.decide(fn(pressed: false, at: 14), config: config()), .consumed(.pushToTalkEnd))
    }

    func testAKeyAlreadyRepeatingWhenThePressBeginsIsNotAChord() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 10), config: config()), .consumed(.pushToTalkStart))
        XCTAssertEqual(decider.decide(key(0, repeat: true, at: 10.05), config: config()), .passThrough)
        XCTAssertEqual(decider.decide(key(0, down: false, at: 10.1), config: config()), .passThrough)
        XCTAssertTrue(decider.pttKeyDown)
    }

    func testAModifierPressedRightAfterDiscardsButOneReleasedDoesNot() {
        var decider = HotkeyDecider()
        _ = decider.decide(fn(pressed: true, at: 10), config: config())
        XCTAssertEqual(decider.decide(modifier(56, [.maskSecondaryFn, .maskShift], at: 10.1), config: config()), discardAndPassOn)

        var held = HotkeyDecider()
        let cfg = config(ptt: (3, 262_144)) // ⌃F
        XCTAssertEqual(held.decide(key(3, .maskControl, at: 20), config: cfg), .consumed(.pushToTalkStart))
        XCTAssertEqual(held.decide(modifier(59, [], at: 20.1), config: cfg), .passThrough, "⌃ let go while F is held")
        XCTAssertTrue(held.pttKeyDown)
    }

    func testADiscardedKeyIsSwallowedUntilItIsReleased() {
        var decider = HotkeyDecider()
        let cfg = config(ptt: (3, 262_144)) // ⌃F
        XCTAssertEqual(decider.decide(key(3, .maskControl, at: 10), config: cfg), .consumed(.pushToTalkStart))
        XCTAssertEqual(decider.decide(key(0, .maskControl, at: 10.1), config: cfg), discardAndPassOn)
        XCTAssertEqual(decider.decide(key(3, .maskControl, repeat: true, at: 10.6), config: cfg), .consumed(), "a repeat must not start a second take")
        XCTAssertEqual(decider.decide(key(3, .maskControl, down: false, at: 11), config: cfg), .consumed())
        XCTAssertEqual(decider.decide(key(3, .maskControl, at: 12), config: cfg), .consumed(.pushToTalkStart))
    }

    func testCommandPushToTalkIsProvisionalToo() {
        var decider = HotkeyDecider()
        let cfg = config(actionsEnabled: true)
        let hold: CGEventFlags = [.maskControl, .maskShift]
        XCTAssertEqual(decider.decide(key(49, hold, at: 10), config: cfg), .consumed(.commandPushToTalkStart))
        XCTAssertEqual(decider.decide(key(49, hold, down: false, at: 10.2), config: cfg), .consumed(.pushToTalkDiscard))
        XCTAssertFalse(decider.commandPTTKeyDown)

        let fnConfig = config(ptt: (3, 0), commandPTT: (63, 0), actionsEnabled: true)
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 20), config: fnConfig), .consumed(.commandPushToTalkStart))
        XCTAssertEqual(decider.decide(key(123, .maskSecondaryFn, at: 20.1), config: fnConfig), discardAndPassOn)
        XCTAssertEqual(decider.decide(fn(pressed: false, at: 21), config: fnConfig), .consumed())
        XCTAssertEqual(decider.decide(fn(pressed: true, at: 22), config: fnConfig), .consumed(.commandPushToTalkStart))
    }

    func testAnExternalReleaseEndsTheHoldHoweverShort() {
        var decider = HotkeyDecider()
        _ = decider.decide(fn(pressed: true, at: 10), config: config())
        XCTAssertEqual(decider.releasePushToTalk(), [.pushToTalkEnd])
        XCTAssertEqual(decider.decide(key(123, .maskSecondaryFn, at: 10.1), config: config()), .passThrough, "no hold left to discard")
    }

    // MARK: - Paste Last

    func testPasteLastFiresOncePerPressAndYieldsToAnExistingShortcut() {
        var decider = HotkeyDecider()
        var cfg = config()
        cfg.pasteLastKeyCode = 9
        cfg.pasteLastModifiers = 655_360
        let press: CGEventFlags = [.maskAlternate, .maskShift]
        XCTAssertEqual(decider.decide(key(9, press), config: cfg), .consumed(.pasteLast))
        XCTAssertEqual(decider.decide(key(9, press, repeat: true), config: cfg), .consumed())
        XCTAssertEqual(decider.decide(key(9, press, down: false), config: cfg), .passThrough)
        XCTAssertEqual(decider.decide(key(9, .maskCommand), config: cfg), .passThrough, "⌘V is still paste")
        XCTAssertEqual(decider.decide(key(9, press), config: config()), .passThrough, "unset by default in a bare config")

        var clash = config(toggle: (9, 655_360))
        clash.pasteLastKeyCode = 9
        clash.pasteLastModifiers = 655_360
        XCTAssertEqual(decider.decide(key(9, press), config: clash), .consumed(.toggle))
    }

    func testToggleShortcutIsConsumedAndFiresOncePerPress() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(key(49, .maskAlternate), config: config()), .consumed(.toggle))
        XCTAssertEqual(decider.decide(key(49, .maskAlternate, repeat: true), config: config()), .consumed())
        XCTAssertEqual(decider.decide(key(49, .maskAlternate, down: false), config: config()), .passThrough)
        XCTAssertEqual(decider.decide(key(49), config: config()), .passThrough, "plain Space is not the shortcut")
    }

    func testCommandShortcutOnlyWorksWhenActionsAreEnabled() {
        var decider = HotkeyDecider()
        let press = key(49, [.maskAlternate, .maskShift])
        XCTAssertEqual(decider.decide(press, config: config(actionsEnabled: false)), .passThrough)
        XCTAssertEqual(decider.decide(press, config: config(actionsEnabled: true)), .consumed(.command))
    }

    func testCommandPushToTalkTracksPressAndReleaseOnlyWhenActionsAreEnabled() {
        var decider = HotkeyDecider()
        let hold = key(49, [.maskControl, .maskShift])
        let release = key(49, [.maskControl, .maskShift], down: false)
        XCTAssertEqual(decider.decide(hold, config: config(actionsEnabled: false)), .passThrough)
        XCTAssertEqual(decider.decide(release, config: config(actionsEnabled: false)), .passThrough)

        let cfg = config(actionsEnabled: true)
        XCTAssertEqual(decider.decide(hold, config: cfg), .consumed(.commandPushToTalkStart))
        XCTAssertTrue(decider.commandPTTKeyDown)
        XCTAssertEqual(decider.decide(key(49, [.maskControl, .maskShift], repeat: true), config: cfg), .consumed())
        XCTAssertEqual(decider.decide(release, config: cfg), .consumed(.commandPushToTalkEnd))
        XCTAssertFalse(decider.commandPTTKeyDown)
        XCTAssertEqual(decider.decide(key(49, [.maskAlternate, .maskShift]), config: cfg), .consumed(.command), "the toggle still works")
        XCTAssertEqual(decider.decide(key(49, .maskAlternate), config: cfg), .consumed(.toggle), "dictation toggle unaffected")
    }

    func testCommandPushToTalkReleaseStillEndsAfterActionsAreDisabledMidPress() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(key(49, [.maskControl, .maskShift]), config: config(actionsEnabled: true)), .consumed(.commandPushToTalkStart))
        XCTAssertEqual(decider.decide(key(49, [.maskControl, .maskShift], down: false), config: config(actionsEnabled: false)), .consumed(.commandPushToTalkEnd))
        XCTAssertEqual(decider.releasePushToTalk(), [])
    }

    func testReleasingExternallyEndsBothHeldKeys() {
        var decider = HotkeyDecider()
        let cfg = config(ptt: (3, 0), actionsEnabled: true)
        _ = decider.decide(key(3), config: cfg)
        _ = decider.decide(key(49, [.maskControl, .maskShift]), config: cfg)
        XCTAssertEqual(decider.releasePushToTalk(), [.pushToTalkEnd, .commandPushToTalkEnd])
        XCTAssertFalse(decider.pttKeyDown)
        XCTAssertFalse(decider.commandPTTKeyDown)
    }

    func testFnAsCommandPushToTalk() {
        var decider = HotkeyDecider()
        let cfg = config(ptt: (3, 0), commandPTT: (63, 0), actionsEnabled: true)
        XCTAssertEqual(decider.decide(fn(pressed: true), config: cfg), .consumed(.commandPushToTalkStart))
        XCTAssertEqual(decider.decide(fn(pressed: true), config: cfg), .passThrough)
        XCTAssertEqual(decider.decide(fn(pressed: false), config: cfg), .consumed(.commandPushToTalkEnd))
        XCTAssertEqual(decider.decide(fn(pressed: true), config: config(ptt: (3, 0), commandPTT: (63, 0), actionsEnabled: false)), .passThrough)
    }

    func testFnPushToTalkTracksPressAndRelease() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(fn(pressed: true), config: config()), .consumed(.pushToTalkStart))
        XCTAssertTrue(decider.pttKeyDown)
        XCTAssertEqual(decider.decide(fn(pressed: true), config: config()), .passThrough, "held fn does not re-fire")
        XCTAssertEqual(decider.decide(fn(pressed: false), config: config()), .consumed(.pushToTalkEnd))
        XCTAssertFalse(decider.pttKeyDown)
        XCTAssertEqual(decider.decide(fn(pressed: false), config: config()), .passThrough)
    }

    func testRegularKeyPushToTalkTracksPressAndRelease() {
        var decider = HotkeyDecider()
        let cfg = config(ptt: (3, 0)) // F
        XCTAssertEqual(decider.decide(key(3), config: cfg), .consumed(.pushToTalkStart))
        XCTAssertEqual(decider.decide(key(3, repeat: true), config: cfg), .consumed())
        XCTAssertEqual(decider.decide(key(3, down: false), config: cfg), .consumed(.pushToTalkEnd))
        XCTAssertEqual(decider.decide(key(3, .maskCommand), config: cfg), .passThrough, "⌘F is not bare F")
    }

    func testReleasingPushToTalkExternallyReportsTheEnd() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.releasePushToTalk(), [], "nothing held")
        _ = decider.decide(fn(pressed: true), config: config())
        XCTAssertEqual(decider.releasePushToTalk(), [.pushToTalkEnd])
        XCTAssertFalse(decider.pttKeyDown)
        XCTAssertFalse(decider.fnKeyDown)
    }

    func testShortcutRecorderCaptureSwallowsNothingAndFiresNothing() {
        var decider = HotkeyDecider()
        let cfg = config(actionsEnabled: true, isRecording: true, capture: true)
        XCTAssertEqual(decider.decide(key(49, .maskAlternate), config: cfg), .passThrough)
        XCTAssertEqual(decider.decide(key(53), config: cfg), .passThrough)
        XCTAssertEqual(decider.decide(fn(pressed: true), config: cfg), .passThrough)
    }

    func testEscapeIsConsumedWhileRecordingButPassedThroughDuringAnAction() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(key(53), config: config()), .passThrough, "idle Escape is untouched")
        XCTAssertEqual(decider.decide(key(53), config: config(isRecording: true)), .consumed(.escape))
        XCTAssertEqual(
            decider.decide(key(53), config: config(isRecording: true, actionActive: true)),
            HotkeyDecision(consume: false, actions: [.escape])
        )
        XCTAssertEqual(decider.decide(key(53, .maskCommand), config: config(isRecording: true)), .passThrough)
        XCTAssertEqual(decider.decide(key(53, repeat: true), config: config(isRecording: true)), .passThrough)
    }

    func testFnAsToggleFiresOnPressOnly() {
        var decider = HotkeyDecider()
        let cfg = config(toggle: (63, 0), ptt: (3, 0))
        XCTAssertEqual(decider.decide(fn(pressed: true), config: cfg), .consumed(.toggle))
        XCTAssertEqual(decider.decide(fn(pressed: true), config: cfg), .passThrough)
        XCTAssertEqual(decider.decide(fn(pressed: false), config: cfg), .passThrough)
        XCTAssertEqual(decider.decide(fn(pressed: true), config: cfg), .consumed(.toggle))
    }

    func testDeciderStateSurvivesConfigChangesBetweenEvents() {
        var decider = HotkeyDecider()
        XCTAssertEqual(decider.decide(fn(pressed: true), config: config()), .consumed(.pushToTalkStart))
        let rebound = config(isRecording: true)
        XCTAssertEqual(decider.decide(fn(pressed: false), config: rebound), .consumed(.pushToTalkEnd))
    }
}
