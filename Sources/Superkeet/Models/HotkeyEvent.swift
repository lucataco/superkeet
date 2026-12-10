import CoreGraphics
import Foundation

struct HotkeyEvent: Sendable {
    let type: CGEventType
    let keyCode: Int64
    let flags: CGEventFlags
    let isRepeat: Bool
    /// Seconds on a monotonic clock, taken when the event tap received the event. Only
    /// differences between events are meaningful.
    var timestamp: TimeInterval = 0
}
