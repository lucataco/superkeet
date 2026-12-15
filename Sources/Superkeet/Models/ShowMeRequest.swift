import Foundation

/// A location question owns the whole utterance. Never pass its remainder to the action planner.
struct ShowMeRequest: Equatable, Sendable {
    let query: String
    let action: WindowAction?

    init(visibleText: String) {
        query = visibleText.trimmingCharacters(in: .whitespacesAndNewlines)
        action = nil
    }

    init(query: String, action: WindowAction) {
        self.query = query
        self.action = action
    }

    private static let location = try? NSRegularExpression(
        pattern: #"\A(?:(?:show me |tell me )?(?:where(?:'s| is| are| can i| do i| to| i can| i should)?|how (?:do i|can i|to))|point (?:out|to)|show me the location of)\b"#,
        options: .caseInsensitive
    )
    private static let control = try? NSRegularExpression(
        pattern: #"\s+(?:button|control|field|menu item|menu|checkbox|switch|tab|link|icon)\z"#,
        options: .caseInsensitive
    )

    private static func clean(_ text: String) -> String {
        let spoken = text.replacingOccurrences(of: #"\A(?:hello|hi there)\b[,!.\s]*"#, with: "", options: [.regularExpression, .caseInsensitive])
        return CommandLeadIn.trim(spoken).lowercased().replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: ":", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters)
    }

    /// "Show me Notes" may grow into "show me Notes' export button".
    static func defersEarlyActions(_ text: String) -> Bool {
        let words = clean(text)
        if words.hasPrefix("fill ") || words.hasPrefix("focus ") || words.hasPrefix("choose ") || words.hasPrefix("scroll ") { return true }
        if words.hasSuffix(" menu"), words.hasPrefix("open ") || words.hasPrefix("select ") { return true }
        if words.hasSuffix(" button"), words.hasPrefix("click ") || words.hasPrefix("press ") { return true }
        if words.hasPrefix("show me ") || words.hasPrefix("highlight ") { return true }
        return location?.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) != nil
    }

    static func spoken(_ text: String, installed: (String) -> Bool) -> Self? {
        let words = clean(text)
        let range = NSRange(words.startIndex..., in: words)
        if let match = location?.firstMatch(in: words, range: range), let prefix = Range(match.range, in: words) {
            return Self(target: String(words[prefix.upperBound...]))
        }
        if words.hasPrefix("show me ") {
            let target = String(words.dropFirst("show me ".count))
            if control?.firstMatch(in: words, range: range) == nil, installed(target) { return nil }
            return Self(target: target)
        }
        if words.hasPrefix("highlight "), control?.firstMatch(in: words, range: range) != nil {
            return Self(target: String(words.dropFirst("highlight ".count)))
        }
        return nil
    }

    /// The text field only takes search terms. Even "open Safari" is a label here.
    init(typed text: String) {
        self = Self.spoken(text, installed: { _ in false }) ?? Self(target: text)
    }

    private init(target: String) {
        action = nil
        var words = target.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        for prefix in ["i can ", "to ", "find ", "click ", "the "] where words.hasPrefix(prefix) {
            words.removeFirst(prefix.count)
        }
        if let match = Self.control?.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)),
           let suffix = Range(match.range, in: words) {
            words.removeSubrange(suffix)
        }
        query = words.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    func matches(in controls: [ShowMeControl]) -> [ShowMeControl] {
        if let action {
            return controls.filter { control in
                guard control.frame.isUsableControlFrame, action.accepts(control) else { return false }
                if case .scroll = action { return true }
                if action == .press, !["AXButton", "AXPopUpButton", "AXMenuButton"].contains(control.role) { return false }
                let dots = CharacterSet(charactersIn: "….")
                return control.label.trimmingCharacters(in: dots).localizedCaseInsensitiveCompare(query.trimmingCharacters(in: dots)) == .orderedSame
            }.sorted { ($0.frame.minY, $0.frame.minX, $0.id) < ($1.frame.minY, $1.frame.minX, $1.id) }
        }
        let wanted = Self.tokens(query)
        guard !wanted.isEmpty else { return [] }
        var exact: [ShowMeControl] = []
        var partial: [ShowMeControl] = []
        for control in controls where control.frame.isUsableControlFrame {
            let label = Self.tokens(control.label)
            if label == wanted {
                exact.append(control)
            } else if label.count > wanted.count, label.contains(wanted) {
                partial.append(control)
            }
        }
        return (exact.isEmpty ? partial : exact).sorted {
            ($0.frame.minY, $0.frame.minX, $0.id) < ($1.frame.minY, $1.frame.minX, $1.id)
        }
    }
}

/// Frames use Accessibility's global top-left origin, including on secondary displays.
struct ShowMeControl: Identifiable, Equatable, Sendable {
    let id: Int
    let label: String
    let role: String
    var frame: CGRect
    var enabled = true
    var menu: String?

    var isVisualHint: Bool { role == "VisualText" }
    var canRequestPress: Bool { enabled && menu == nil && !isVisualHint && role != "AXMenuBarItem" && role != "AXScrollArea" }

    var title: String {
        let path = menu.map { "\($0) › \(label)" } ?? label
        return enabled ? path : "\(path) (disabled)"
    }
}

extension CGRect {
    var isUsableControlFrame: Bool {
        !isNull && !isInfinite && width > 0 && height > 0 && [minX, minY, maxX, maxY].allSatisfy(\.isFinite)
    }

    func appKitFrame(primaryTop: CGFloat) -> CGRect {
        CGRect(x: minX, y: primaryTop - maxY, width: width, height: height)
    }
}
