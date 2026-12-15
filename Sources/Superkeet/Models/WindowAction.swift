import Foundation

/// Only explicit actions on the current window. A location question never carries an action.
enum WindowAction: Equatable, Sendable {
    enum Direction: String, Sendable {
        case up, down, top, bottom

        func destination(from position: Double) -> Double {
            switch self {
            case .up: return max(0, position - 0.15)
            case .down: return min(1, position + 0.15)
            case .top: return 0
            case .bottom: return 1
            }
        }
    }

    case press, focus, openMenu
    case choose(menu: String)
    case fill(String)
    case scroll(Direction)

    static func validValue(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.count <= 500
            && value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    var toolName: String {
        switch self {
        case .press: return "press_control"
        case .focus: return "focus_field"
        case .fill: return "fill_field"
        case .scroll: return "scroll_area"
        case .openMenu: return "open_menu"
        case .choose: return "choose_menu_item"
        }
    }

    var title: String {
        switch self {
        case .press: return "Press"
        case .focus: return "Focus"
        case .fill: return "Replace field contents"
        case .scroll(let direction):
            let edge = direction == .top || direction == .bottom
            return "Scroll " + (edge ? "to the " : "") + direction.rawValue
        case .openMenu: return "Open menu"
        case .choose: return "Choose menu item"
        }
    }

    var isMenu: Bool {
        switch self {
        case .openMenu, .choose: return true
        default: return false
        }
    }

    func accepts(_ control: ShowMeControl) -> Bool {
        switch self {
        case .press: return control.canRequestPress
        case .focus, .fill: return ["AXTextField", "AXSearchField", "AXTextArea"].contains(control.role)
        case .scroll: return control.role == "AXScrollArea"
        case .openMenu: return control.role == "AXMenuBarItem"
        case .choose(let menu):
            return control.role == "AXMenuItem" && control.menu?.localizedCaseInsensitiveCompare(menu) == .orderedSame
        }
    }

    func result(_ label: String, in app: String) -> String {
        switch self {
        case .press: return "Sent a press to “\(label)” in \(app)."
        case .focus: return "Focused “\(label)” in \(app)."
        case .fill: return "Filled “\(label)” in \(app)."
        case .scroll: return "Scrolled in \(app)."
        case .openMenu, .choose: return "Sent the menu request for “\(label)” in \(app)."
        }
    }
}

extension ShowMeRequest {
    static func windowCommand(_ text: String) -> Self? {
        let phrase = CommandLeadIn.strip(text)
        let words = phrase.lowercased().hasPrefix("fill ") ? phrase : phrase.trimmingCharacters(in: CharacterSet(charactersIn: ".?!"))
        let lower = words.lowercased()
        guard let verb = lower.split(separator: " ").first,
              ["focus", "fill", "click", "press", "choose", "select", "open", "scroll"].contains(verb) else { return nil }
        if verb == "scroll" {
            switch lower {
            case "scroll up": return Self(query: "Scroll area", action: .scroll(.up))
            case "scroll down": return Self(query: "Scroll area", action: .scroll(.down))
            case "scroll to top", "scroll to the top": return Self(query: "Scroll area", action: .scroll(.top))
            case "scroll to bottom", "scroll to the bottom": return Self(query: "Scroll area", action: .scroll(.bottom))
            default: return nil
            }
        }
        if verb == "open", !lower.hasSuffix(" menu") { return nil }
        let tail = String(words.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
        let target = tail.lowercased().hasPrefix("the ") ? String(tail.dropFirst(4)) : tail
        func named(_ label: String, _ action: WindowAction) -> Self? {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 180, !CommandClauses.hasSequence(trimmed) else { return nil }
            return Self(query: trimmed, action: action)
        }
        if verb == "fill", let split = target.range(of: " with ", options: .caseInsensitive) {
            var label = String(target[..<split.lowerBound])
            if label.lowercased().hasSuffix(" field") { label = String(label.dropLast(6)) }
            // Preserve dictated case, spaces, punctuation and connectors inside the value.
            var value = String(target[split.upperBound...])
            if let first = value.first, first == "\"" || first == "“",
               let end = value.lastIndex(of: first == "“" ? "”" : "\""), end > value.startIndex,
               value[value.index(after: end)...].allSatisfy({ ".!?".contains($0) }) {
                value = String(value[value.index(after: value.startIndex)..<end])
            }
            return named(label, .fill(value))
        }
        guard !CommandClauses.hasSequence(words) else { return nil }
        if verb == "choose" || (verb == "select" && lower.hasSuffix(" menu")) {
            for divider in [" from the ", " from ", " in the ", " in "] {
                guard let split = target.range(of: divider, options: [.caseInsensitive, .backwards]) else { continue }
                var menu = String(target[split.upperBound...])
                if menu.lowercased().hasSuffix(" menu") { menu = String(menu.dropLast(5)) }
                guard !menu.isEmpty else { return nil }
                return named(String(target[..<split.lowerBound]), .choose(menu: menu))
            }
        }
        if verb == "open", target.lowercased().hasSuffix(" menu") {
            return named(String(target.dropLast(5)), .openMenu)
        }
        if verb == "focus", target.lowercased().hasSuffix(" field") {
            return named(String(target.dropLast(6)), .focus)
        }
        if verb == "click" || verb == "press", target.lowercased().hasSuffix(" button") {
            return named(String(target.dropLast(7)), .press)
        }
        return nil
    }
}
