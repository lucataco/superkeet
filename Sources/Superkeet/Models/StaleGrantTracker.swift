import Foundation

/// Notices an Accessibility grant that macOS is not honouring. After a reinstall or a re-signed
/// build, System Settings can show Superkeet switched on while the system still refuses it, and
/// nothing the user does in that list helps. The sign is that they went to System Settings, came
/// back, and access is still off; from then on a reset is offered.
struct StaleGrantTracker: Equatable, Sendable {
    private(set) var openedSettings = false
    private(set) var offersReset = false

    mutating func noteOpenedSettings() {
        openedSettings = true
    }

    /// Call when the user comes back to Superkeet, with whether access is granted now.
    mutating func noteReturned(granted: Bool) {
        if granted {
            self = StaleGrantTracker()
        } else if openedSettings {
            offersReset = true
        }
    }

    /// The reset removed the old entry, so the next visit to System Settings starts clean.
    mutating func noteReset() {
        self = StaleGrantTracker()
    }
}
