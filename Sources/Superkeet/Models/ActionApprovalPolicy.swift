import Foundation

enum ActionToolRisk: String, CaseIterable, Identifiable {
    case readOnly
    case mutating
    case destructive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readOnly: return "Read-only"
        case .mutating: return "Changes state"
        case .destructive: return "Destructive"
        }
    }

    var meansChange: Bool {
        self != .readOnly
    }
}

enum ActionApprovalPolicy: String, CaseIterable, Identifiable {
    case alwaysAsk
    case readOnlyAuto
    case autoApprove

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alwaysAsk: return "Ask Before Every Tool"
        case .readOnlyAuto: return "Only Ask Before Changes"
        case .autoApprove: return "Just Do It (YOLO)"
        }
    }

    var subtitle: String {
        switch self {
        case .alwaysAsk:
            return "Confirm every tool call, including read-only ones."
        case .readOnlyAuto:
            return "Run read-only tools automatically; confirm anything that changes state."
        case .autoApprove:
            return "Run routine changes automatically. Review destructive tools, sensitive controls and unidentified clicks."
        }
    }

    func requiresApproval(for risk: ActionToolRisk) -> Bool {
        switch (self, risk) {
        case (.alwaysAsk, _):
            return true
        case (.readOnlyAuto, .readOnly):
            return false
        case (.readOnlyAuto, .mutating), (.readOnlyAuto, .destructive):
            return true
        case (.autoApprove, .destructive):
            return true
        case (.autoApprove, _):
            return false
        }
    }

    func requiresApproval(for spec: ActionToolSpec) -> Bool {
        if spec.risk == .destructive || spec.requiresReview { return true }
        if ["click", "double_click", "right_click", "middle_click"].contains(spec.toolName.lowercased()) {
            guard let label = spec.observedTarget else { return true }
            let words = label.lowercased().split { !$0.isLetter }
            let sensitive: Set<String> = ["delete", "remove", "erase", "send", "submit", "purchase", "buy", "pay", "allow", "grant", "authorize"]
            if words.contains(where: { sensitive.contains(String($0)) }) { return true }
        }
        return requiresApproval(for: spec.risk) && !(self == .readOnlyAuto && spec.approvalExempt)
    }

    static func togglingAutoApprove(
        current: ActionApprovalPolicy,
        remembered: ActionApprovalPolicy?
    ) -> (policy: ActionApprovalPolicy, remembered: ActionApprovalPolicy?) {
        if current == .autoApprove {
            let restored = remembered.flatMap { $0 == .autoApprove ? nil : $0 } ?? .readOnlyAuto
            return (restored, nil)
        }
        return (.autoApprove, current)
    }
}
