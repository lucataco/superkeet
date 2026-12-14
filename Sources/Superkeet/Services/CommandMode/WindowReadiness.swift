import AppKit
import ApplicationServices

/// Observe before dispatch so a fast transition is buffered. Notifications only wake the
/// waiter. The caller still has to verify the actual window, editor and process.
@MainActor
final class WindowReadiness {
    private let events = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    private var activation: NSObjectProtocol?
    private var observer: AXObserver?
    private static var listeners: [ObjectIdentifier: AsyncStream<Void>.Continuation] = [:]

    func signal() { events.continuation.yield(()) }

    func observeActivation(of pid: pid_t) {
        let continuation = events.continuation
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.processIdentifier == pid { continuation.yield(()) }
        }
    }

    func observeEditor(in pid: pid_t) {
        guard AXIsProcessTrusted() else { return }
        var candidate: AXObserver?
        let status = AXObserverCreate(pid, { observer, _, _, _ in
            // The source is installed exclusively on the main run loop.
            let id = ObjectIdentifier(observer)
            MainActor.assumeIsolated { _ = WindowReadiness.listeners[id]?.yield(()) }
        }, &candidate)
        guard status == .success, let candidate else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        let notifications = [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                             kAXFocusedUIElementChangedNotification, kAXSelectedTextChangedNotification]
        var registered = false
        for name in notifications {
            let result = AXObserverAddNotification(candidate, app, name as CFString, nil)
            if result == .success { registered = true }
            if result == .cannotComplete { break }
        }
        guard registered else { return }
        observer = candidate
        Self.listeners[ObjectIdentifier(candidate)] = events.continuation
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(candidate), .commonModes)
    }

    func close() {
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            Self.listeners[ObjectIdentifier(observer)] = nil
        }
        observer = nil
        activation = nil
        events.continuation.finish()
    }

    func wait(using waiter: NativeLaunchWaiter, until ready: () -> Bool) async throws -> Bool {
        // Some apps accept registrations but omit events. Keep a bounded fallback.
        var fallback = waiter
        if observer != nil { fallback.pollInterval = max(.milliseconds(80), waiter.pollInterval) }
        return try await fallback.wait(events: events, until: ready)
    }
}
