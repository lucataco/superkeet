import AppKit
import os

/// Counts the user's own typing and clicking. A dictation is joined to the paste before it only
/// while this has not changed, because any key or click may have moved the insertion point.
///
/// Keys are reported by the hotkey event tap, which already sees every one; Superkeet's own
/// shortcuts and the keys it posts itself are not counted. Clicks come from an event monitor.
final class UserInputActivity: Sendable {
    static let shared = UserInputActivity()

    private let count = OSAllocatedUnfairLock(initialState: UInt64(0))
    // Local clicks include approving and expanding Superkeet's HUD.
    private let external = OSAllocatedUnfairLock(initialState: UInt64(0))
    var actionRevision: UInt64 { external.withLock { $0 } }

    private let monitors = OSAllocatedUnfairLock<[Any]>(uncheckedState: [])

    var revision: UInt64 {
        count.withLock { $0 }
    }

    func noteInput(local: Bool = false) {
        count.withLock { $0 &+= 1 }
        if !local { external.withLock { $0 &+= 1 } }
    }

    @MainActor
    func startObservingClicks() {
        let alreadyObserving = monitors.withLockUnchecked { !$0.isEmpty }
        guard !alreadyObserving else { return }
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        var installed: [Any] = []
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.noteInput()
        }) {
            installed.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            self?.noteInput(local: true)
            return event
        }) {
            installed.append(local)
        }
        monitors.withLockUnchecked { $0 = installed }
    }
}
