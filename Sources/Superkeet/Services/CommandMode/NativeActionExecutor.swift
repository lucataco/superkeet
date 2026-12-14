import AppKit
import Foundation
import os.log

private let nativeActionLog = Logger(subsystem: "com.superkeet.app", category: "NativeActions")

@MainActor
protocol NativeActionExecuting: AnyObject, Sendable {
    func execute(_ action: NativeOpenAction) async throws -> String
}

@MainActor
protocol NativeAppLaunching: AnyObject {
    func launch(applicationAt url: URL, awaitWindow: Bool) async throws -> NativeLaunchedApp
}

extension NativeAppLaunching {
    func launch(applicationAt url: URL) async throws -> NativeLaunchedApp {
        try await launch(applicationAt: url, awaitWindow: true)
    }
}

@MainActor
protocol NativeWorkspaceOpening {
    func applicationURL(bundleIdentifier: String) -> URL?
    func openApplication(at url: URL) async throws -> NativeLaunchedApp
    func waitForWindow(processIdentifier: Int32) async throws -> Bool
    func openURL(_ url: URL, in application: URL?) async throws
}

@MainActor
protocol NativeShortcutPressing: AnyObject {
    func press(_ shortcut: KeyboardShortcut, inApplicationAt url: URL) async throws -> Int32
}

@MainActor
protocol NativeTextTyping: AnyObject {
    func type(_ text: String, inApplicationAt url: URL) async throws -> Int32
}

@MainActor
final class NativeActionExecutor: NativeActionExecuting, NativeAppLaunching {
    static let shared = NativeActionExecutor()
    nonisolated static let serverID = NativeOpenAction.serverID

    private let injectedResolver: AppResolver?
    private let workspace: any NativeWorkspaceOpening
    private let shortcuts: any NativeShortcutPressing
    private let typer: any NativeTextTyping

    init(
        resolver: AppResolver? = nil,
        workspace: any NativeWorkspaceOpening = SystemNativeWorkspace(),
        shortcuts: any NativeShortcutPressing = SystemShortcutPresser(),
        typer: any NativeTextTyping = SystemTextTyper()
    ) {
        self.injectedResolver = resolver
        self.workspace = workspace
        self.shortcuts = shortcuts
        self.typer = typer
    }

    private static let fallbackResolver = AppResolver().memoized()

    private func currentResolver() -> AppResolver {
        if let injectedResolver { return injectedResolver }
        let inventory = InstalledAppInventory.shared
        if let resolver = inventory.resolver { return resolver }
        inventory.refresh()
        return Self.fallbackResolver
    }

    func execute(_ action: NativeOpenAction) async throws -> String {
        dispatchPrecondition(condition: .onQueue(.main))
        try Task.checkCancellation()
        try action.validate()
        let result: String
        do {
            switch action {
            case .openApp(let name):
                let app = try resolve(name)
                try Task.checkCancellation()
                result = try await launch(applicationAt: app).summary
            case .openURL(let url, let browser):
                let app = try browser.map(resolve)
                try Task.checkCancellation()
                try await workspace.openURL(url, in: app)
                let destination = app.map { " in \($0.deletingPathExtension().lastPathComponent)" } ?? " in the default browser"
                result = "Opened \(url.absoluteString)\(destination)."
            case .pressShortcut(let name, let shortcut):
                let app = try resolve(name)
                try Task.checkCancellation()
                let pid = try await shortcuts.press(shortcut, inApplicationAt: app)
                result = "Pressed \(shortcut.displayName) in \(app.deletingPathExtension().lastPathComponent) (pid \(pid))."
            case .typeText(let name, let text):
                let app = try resolve(name)
                try Task.checkCancellation()
                let pid = try await typer.type(text, inApplicationAt: app)
                result = "Typed “\(Self.clip(text))” in \(app.deletingPathExtension().lastPathComponent) (pid \(pid))."
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ActionExecutionError {
            throw error
        } catch let error as NativeOpenActionError {
            throw error
        } catch {
            if ActionErrorHandling.isCancellation(error) { throw CancellationError() }
            throw NativeOpenActionError.openFailed(error.localizedDescription)
        }
        try Task.checkCancellation()
        return result
    }

    func launch(applicationAt url: URL, awaitWindow: Bool) async throws -> NativeLaunchedApp {
        dispatchPrecondition(condition: .onQueue(.main))
        try Task.checkCancellation()
        do {
            var launched = try await workspace.openApplication(at: url)
            if awaitWindow, !launched.windowReady {
                launched = launched.withWindowReady(try await workspace.waitForWindow(processIdentifier: launched.processIdentifier))
            }
            return launched
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ActionExecutionError {
            throw error
        } catch let error as NativeOpenActionError {
            throw error
        } catch {
            if ActionErrorHandling.isCancellation(error) { throw CancellationError() }
            throw NativeOpenActionError.openFailed(error.localizedDescription)
        }
    }

    func waitForWindow(processIdentifier: Int32) async -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        return (try? await workspace.waitForWindow(processIdentifier: processIdentifier)) ?? false
    }

    func resolve(_ name: String) throws -> URL {
        dispatchPrecondition(condition: .onQueue(.main))
        guard NativeOpenAction.isPlausibleAppName(name) else { throw NativeOpenActionError.appNotFound(name) }
        guard let url = currentResolver().resolve(name, bundleLookup: { workspace.applicationURL(bundleIdentifier: $0) }, fuzzy: true) else {
            throw NativeOpenActionError.appNotFound(name)
        }
        return url
    }

    nonisolated static func clip(_ text: String, limit: Int = 60) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}

@MainActor
struct SystemNativeWorkspace: NativeWorkspaceOpening {
    private struct LaunchedProcess: Sendable {
        let processIdentifier: Int32
        let bundleIdentifier: String?
        let name: String?
    }

    var launchWaiter = NativeLaunchWaiter()
    var restoreWindows: @MainActor (NSRunningApplication) -> Void = SystemNativeWorkspace.restoreWindows

    func applicationURL(bundleIdentifier: String) -> URL? {
        dispatchPrecondition(condition: .onQueue(.main))
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
    }

    func openApplication(at url: URL) async throws -> NativeLaunchedApp {
        dispatchPrecondition(condition: .onQueue(.main))
        try Task.checkCancellation()
        // "Open Chrome" when Chrome is running but minimized must bring its window back. The reopen
        // event macOS sends to a running app does not un-minimize windows in most apps, so do it
        // ourselves before asking the workspace to open (which also activates the app).
        if let running = Self.runningApplication(at: url) {
            restoreWindows(running)
        }
        let process: LaunchedProcess = try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { app, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let app {
                    continuation.resume(returning: LaunchedProcess(
                        processIdentifier: app.processIdentifier, bundleIdentifier: app.bundleIdentifier, name: app.localizedName
                    ))
                } else {
                    continuation.resume(throwing: NativeOpenActionError.openFailed("No application was returned."))
                }
            }
        }
        let pid = process.processIdentifier
        return NativeLaunchedApp(
            name: process.name ?? url.deletingPathExtension().lastPathComponent,
            bundleIdentifier: process.bundleIdentifier,
            processIdentifier: pid,
            windowReady: Self.isWindowReady(processIdentifier: pid)
        )
    }

    func waitForWindow(processIdentifier pid: Int32) async throws -> Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        if Self.isWindowReady(processIdentifier: pid) { return true }
        let changes = WindowReadiness()
        defer { changes.close() }
        changes.observeActivation(of: pid)
        changes.observeEditor(in: pid)
        return try await changes.wait(using: launchWaiter) { Self.isWindowReady(processIdentifier: pid) }
    }

    static func isWindowReady(processIdentifier pid: Int32) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.isFinishedLaunching != false && hasOrdinaryWindow(processIdentifier: pid)
    }

    nonisolated static func runningApplication(at url: URL) -> NSRunningApplication? {
        let target = url.standardizedFileURL.path
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.standardizedFileURL.path == target && !$0.isTerminated }
    }

    static func restoreWindows(_ app: NSRunningApplication) {
        if app.isHidden { app.unhide() }
        if AXIsProcessTrusted() {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value) == .success,
               let windows = value as? [AXUIElement] {
                for window in windows {
                    var minimized: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized) == .success,
                          (minimized as? Bool) == true else { continue }
                    AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
            }
        }
        app.activate(options: [])
    }

    static func hasOrdinaryWindow(processIdentifier pid: Int32) -> Bool {
        !ordinaryWindowIdentifiers(processIdentifier: pid).isEmpty
    }

    nonisolated static func ordinaryWindowIdentifiers(processIdentifier pid: Int32) -> Set<CGWindowID> {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return Set(windows.compactMap { info -> CGWindowID? in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else { return nil }
            return (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
    }

    func openURL(_ url: URL, in application: URL?) async throws {
        dispatchPrecondition(condition: .onQueue(.main))
        try Task.checkCancellation()
        guard let app = application ?? NSWorkspace.shared.urlForApplication(toOpen: url) else {
            throw NativeOpenActionError.openFailed("No default application handles this URL.")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { running, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if running != nil {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: NativeOpenActionError.openFailed("No application accepted the URL."))
                }
            }
        }
    }
}

@MainActor
final class SystemShortcutPresser: NativeShortcutPressing {
    struct Environment {
        var accessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }
        var runningApplication: (URL) -> NSRunningApplication? = { SystemNativeWorkspace.runningApplication(at: $0) }
        var frontmostProcessIdentifier: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var post: (KeyboardShortcut) -> Bool = { SystemShortcutPresser.post($0) }
        var windowIdentifiers: (pid_t) -> Set<CGWindowID> = { SystemNativeWorkspace.ordinaryWindowIdentifiers(processIdentifier: $0) }
        var focus: (pid_t) -> TypingFocus? = TypingFocus.read
        var revision: () -> UInt64 = { UserInputActivity.shared.actionRevision }
        var activationTimeout: Duration = .milliseconds(1_500)
        var windowTimeout: Duration = .seconds(1)
        var observeEditor: @MainActor (WindowReadiness, pid_t) -> Void = { $0.observeEditor(in: $1) }
        var windowPollInterval: Duration = .milliseconds(20)
    }

    private let environment: Environment

    init(environment: Environment = Environment()) {
        self.environment = environment
    }

    func press(_ shortcut: KeyboardShortcut, inApplicationAt url: URL) async throws -> Int32 {
        dispatchPrecondition(condition: .onQueue(.main))
        let name = url.deletingPathExtension().lastPathComponent
        guard environment.accessibilityTrusted() else { throw NativeOpenActionError.accessibilityRequired }
        guard let app = environment.runningApplication(url) else { throw NativeOpenActionError.appNotRunning(name) }
        let pid = app.processIdentifier
        let revision = environment.revision()
        try Task.checkCancellation()
        if environment.frontmostProcessIdentifier() != pid {
            let changes = WindowReadiness()
            defer { changes.close() }
            changes.observeActivation(of: pid)
            _ = app.activate(options: [])
            let waiter = NativeLaunchWaiter(timeout: environment.activationTimeout, pollInterval: .milliseconds(50))
            guard try await changes.wait(using: waiter, until: { environment.frontmostProcessIdentifier() == pid }) else {
                throw NativeOpenActionError.openFailed("\(name) did not come to the front, so \(shortcut.displayName) was not sent.")
            }
        }
        try Task.checkCancellation()
        let makesWindow = shortcut.createsWindow
        let changes = WindowReadiness()
        defer { changes.close() }
        if makesWindow { environment.observeEditor(changes, pid) }
        try Task.checkCancellation()
        let windowsBefore = makesWindow ? environment.windowIdentifiers(pid) : []
        let editor = makesWindow ? environment.focus(pid) : nil
        guard environment.frontmostProcessIdentifier() == pid, revision == environment.revision() else {
            throw ActionExecutionError.unsafeTarget("Focus changed before the shortcut. The command stopped.")
        }
        guard environment.post(shortcut) else {
            throw NativeOpenActionError.openFailed("The keyboard event for \(shortcut.displayName) could not be created.")
        }
        if makesWindow {
            try await waitForNewWindow(pid: pid, shortcut: shortcut, before: (windowsBefore, editor), revision: revision, changes: changes)
        }
        return pid
    }

    /// A same-window editor must also show a transition before a dependent edit can run.
    private func waitForNewWindow(pid: pid_t, shortcut: KeyboardShortcut,
                                  before: (Set<CGWindowID>, TypingFocus?), revision: UInt64, changes: WindowReadiness) async throws {
        let (known, editor) = before
        let waiter = NativeLaunchWaiter(timeout: environment.windowTimeout, pollInterval: environment.windowPollInterval)
        let appeared = try await changes.wait(using: waiter) {
            if environment.revision() != revision || environment.frontmostProcessIdentifier() != pid { return true }
            if !environment.windowIdentifiers(pid).subtracting(known).isEmpty { return true }
            guard let current = environment.focus(pid) else { return false }
            guard let editor else { return true }
            return !editor.matches(current) || editor.selection?.location != current.selection?.location
        }
        guard appeared, environment.revision() == revision, environment.frontmostProcessIdentifier() == pid else {
            throw ActionExecutionError.unsafeTarget("Sent \(shortcut.displayName), but couldn’t verify a new window or editor. Check the app before continuing.")
        }
    }

    nonisolated static func post(_ shortcut: KeyboardShortcut) -> Bool {
        SyntheticKeyEvents.post(virtualKey: shortcut.keyCode, flags: shortcut.flags)
    }
}

/// Bind typing to an editable control without copying the contents of the document.
struct TypingFocus {
    let window: AXUIElement
    let field: AXUIElement
    let selection: CFRange?
    var multiline = true

    func matches(_ other: Self) -> Bool {
        CFEqual(window, other.window) && CFEqual(field, other.field)
    }

    static func read(_ pid: pid_t) -> Self? {
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let focused = attribute(app, kAXFocusedUIElementAttribute), CFGetTypeID(focused) == AXUIElementGetTypeID(),
              let active = attribute(app, kAXFocusedWindowAttribute), CFGetTypeID(active) == AXUIElementGetTypeID() else { return nil }
        let field = unsafeDowncast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(field, 0.1)
        guard let parent = attribute(field, kAXWindowAttribute), CFEqual(parent, active),
              let role = attribute(field, kAXRoleAttribute) as? String,
              [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role),
              attribute(field, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              attribute(field, kAXEnabledAttribute) as? Bool != false else { return nil }
        var range = CFRange()
        var selection: CFRange?
        if let value = attribute(field, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID(),
           AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range) {
            selection = range
        }
        return Self(window: unsafeDowncast(active, to: AXUIElement.self), field: field,
                    selection: selection, multiline: role == kAXTextAreaRole)
    }
}

@MainActor
final class SystemTextTyper: NativeTextTyping {
    struct Environment {
        var accessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }
        var runningApplication: (URL) -> NSRunningApplication? = { SystemNativeWorkspace.runningApplication(at: $0) }
        var frontmostProcessIdentifier: () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var postText: (String) -> Bool = { SystemTextTyper.post($0) }
        var verificationTimeout: Duration = .milliseconds(200)
        var focus: (pid_t) -> TypingFocus? = TypingFocus.read
        var revision: () -> UInt64 = { UserInputActivity.shared.actionRevision }
        var activationTimeout: Duration = .milliseconds(1_500)
        var chunkDelay: Duration = .milliseconds(8)
    }

    nonisolated static let chunkLength = 20

    private let environment: Environment

    init(environment: Environment = Environment()) {
        self.environment = environment
    }

    func type(_ text: String, inApplicationAt url: URL) async throws -> Int32 {
        dispatchPrecondition(condition: .onQueue(.main))
        let name = url.deletingPathExtension().lastPathComponent
        guard environment.accessibilityTrusted() else { throw NativeOpenActionError.accessibilityRequired }
        guard let app = environment.runningApplication(url) else { throw NativeOpenActionError.appNotRunning(name) }
        let pid = app.processIdentifier
        let revision = environment.revision()
        try Task.checkCancellation()
        if environment.frontmostProcessIdentifier() != pid {
            let changes = WindowReadiness()
            defer { changes.close() }
            changes.observeActivation(of: pid)
            _ = app.activate(options: [])
            let waiter = NativeLaunchWaiter(timeout: environment.activationTimeout, pollInterval: .milliseconds(50))
            guard try await changes.wait(using: waiter, until: { environment.frontmostProcessIdentifier() == pid }) else {
                throw NativeOpenActionError.openFailed("\(name) did not come to the front, so nothing was typed.")
            }
        }
        guard let target = environment.focus(pid), target.multiline || !text.contains(where: \.isNewline) else {
            throw ActionExecutionError.unsafeTarget("Focus an editable field in \(name) before typing.")
        }
        func checkedFocus() throws -> TypingFocus {
            try Task.checkCancellation()
            guard let current = environment.focus(pid), current.matches(target),
                  environment.frontmostProcessIdentifier() == pid, revision == environment.revision() else {
                throw ActionExecutionError.unsafeTarget("Typing stopped because focus or user input changed. Check \(name) for partial text.")
            }
            return current
        }
        var selection = target.selection
        for chunk in Self.chunks(of: text) {
            let before = try checkedFocus()
            guard selection?.location == before.selection?.location, selection?.length == before.selection?.length,
                  environment.postText(chunk) else {
                throw ActionExecutionError.unsafeTarget("Typing stopped. Check \(name) for partial text.")
            }
            let deadline = ContinuousClock.now + environment.verificationTimeout
            repeat {
                try await Task.sleep(for: environment.chunkDelay)
                let current = try checkedFocus()
                if let start = selection, let end = current.selection, end.length == 0,
                   end.location == start.location + chunk.utf16.count {
                    selection = end
                    break
                }
                guard selection != nil, ContinuousClock.now < deadline else {
                    throw ActionExecutionError.unsafeTarget("Sent keystrokes to \(name), but couldn’t verify the text. Check the field before continuing.")
                }
            } while true
        }
        return pid
    }

    nonisolated static func chunks(of line: String) -> [String] {
        guard !line.isEmpty else { return [] }
        var result: [String] = []
        var current = ""
        for character in line {
            if current.utf16.count + String(character).utf16.count > chunkLength, !current.isEmpty {
                result.append(current)
                current = ""
            }
            current.append(character)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    nonisolated static func post(_ chunk: String) -> Bool {
        SyntheticKeyEvents.post(virtualKey: 0, text: chunk)
    }
}
