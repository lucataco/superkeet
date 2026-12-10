import Foundation

enum PTTKeyAction: Equatable {
    case ignore
    case start
    case consumeRepeat
    case stop
}

enum PTTHotkeyPolicy {
    /// How long a push-to-talk press stays provisional. A release inside this window was a tap,
    /// and another key inside it means the press was the start of a different shortcut (fn+arrow,
    /// fn+Delete); either way the take is dropped without a sound or a notice.
    static let provisionalWindow: TimeInterval = 0.3

    static func keyAction(isKeyDown: Bool, pttAlreadyDown: Bool, modifiersMatch: Bool) -> PTTKeyAction {
        if isKeyDown {
            if pttAlreadyDown { return .consumeRepeat }
            return modifiersMatch ? .start : .ignore
        }
        return pttAlreadyDown ? .stop : .ignore
    }
}
