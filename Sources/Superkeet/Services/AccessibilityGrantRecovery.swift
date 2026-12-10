import AppKit
import Foundation
import os.log

private let grantLog = Logger(subsystem: "com.superkeet.app", category: "AccessibilityGrant")

enum AccessibilityGrantResetError: LocalizedError, Equatable {
    case noBundleIdentifier
    case couldNotRun(String)
    case failed(status: Int32)

    var errorDescription: String? {
        switch self {
        case .noBundleIdentifier:
            return "Accessibility access can only be reset for the installed Superkeet app."
        case .couldNotRun(let detail):
            return "Superkeet couldn't reset Accessibility access: \(detail)"
        case .failed(let status):
            return "macOS refused to reset Accessibility access (tccutil exited with \(status)). Remove Superkeet from the Accessibility list in System Settings with the minus button, then add it again."
        }
    }
}

/// Clears Superkeet's own Accessibility entry so it can be granted afresh. Only this app's entry
/// for this one permission is touched.
enum AccessibilityGrantReset {
    static let tccutil = URL(fileURLWithPath: "/usr/bin/tccutil")

    static func arguments(bundleIdentifier: String) -> [String] {
        ["reset", "Accessibility", bundleIdentifier]
    }

    static func run(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        launch: (URL, [String]) throws -> Int32 = launchAndWait
    ) throws {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            throw AccessibilityGrantResetError.noBundleIdentifier
        }
        let status: Int32
        do {
            status = try launch(tccutil, arguments(bundleIdentifier: bundleIdentifier))
        } catch {
            throw AccessibilityGrantResetError.couldNotRun(error.localizedDescription)
        }
        guard status == 0 else { throw AccessibilityGrantResetError.failed(status: status) }
    }

    static func launchAndWait(_ executable: URL, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// The wording shared by the places that offer the reset.
enum AccessibilityResetCopy {
    static let buttonTitle = "Reset…"
    static let offer = "Still off after turning it on? macOS may be holding on to access granted to an older copy of Superkeet. Resetting removes that entry so you can add Superkeet again."
    static let confirmation = "This removes Superkeet from the Accessibility list in System Settings, and nothing else. Superkeet then asks for access again: turn it on in the list. If shortcuts still don't work after that, quit and reopen Superkeet."
}

/// Offers the reset once a grant looks stuck, and carries it out. Shared by onboarding, Settings
/// and the menu bar so a visit to System Settings from any of them counts.
@MainActor
final class AccessibilityGrantRecovery: ObservableObject {
    static let shared = AccessibilityGrantRecovery()

    @Published private(set) var tracker = StaleGrantTracker()
    @Published private(set) var resetError: String?
    @Published private(set) var isResetting = false

    /// Only an installed app has an entry to reset; `swift run` has no bundle identifier.
    var canReset: Bool { Bundle.main.bundleIdentifier?.isEmpty == false }
    var offersReset: Bool { tracker.offersReset && canReset }

    func noteOpenedSettings() {
        tracker.noteOpenedSettings()
    }

    func noteReturned(granted: Bool) {
        tracker.noteReturned(granted: granted)
        if granted { resetError = nil }
    }

    /// Removes the old entry, then asks macOS to list Superkeet again and opens the pane.
    func resetAndRequestAgain() async {
        guard !isResetting else { return }
        isResetting = true
        defer { isResetting = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try AccessibilityGrantReset.run()
            }.value
        } catch {
            grantLog.error("Accessibility reset failed: \(error.localizedDescription, privacy: .public)")
            resetError = error.localizedDescription
            return
        }
        grantLog.info("Accessibility entry reset; requesting access again")
        resetError = nil
        tracker.noteReset()
        HotkeyManager.shared.checkAccessibility()
        SystemSettingsLinks.openAccessibility()
        tracker.noteOpenedSettings()
        HotkeyManager.shared.startRetryTimer()
    }
}
