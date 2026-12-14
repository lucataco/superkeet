import Foundation

/// Recognize only complete utterances. In particular, never search inside dictated text.
enum ActionSteering: Equatable, Sendable {
    case stop, wait, other, press
    case choose(Int)
    case useApp(String)

    private static let ordinals = [
        ["one", "first", "1", "1st"], ["two", "second", "2", "2nd"], ["three", "third", "3", "3rd"],
        ["four", "fourth", "4", "4th"], ["five", "fifth", "5", "5th"], ["six", "sixth", "6", "6th"]
    ]

    private static let choices: [String: Int] = {
        var result: [String: Int] = [:]
        for (index, names) in ordinals.enumerated() {
            for name in names {
                for phrase in [name, "number \(name)", "the \(name)", "\(name) one", "the \(name) one",
                               "choose \(name)", "choose the \(name) one"] {
                    result[phrase] = index + 1
                }
            }
        }
        return result
    }()

    static func parse(_ text: String) -> Self? {
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?"))
        var phrase = CommandLeadIn.strip(text.trimmingCharacters(in: edges))
            .trimmingCharacters(in: edges).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if phrase.lowercased().hasSuffix(" please") {
            phrase = String(phrase.dropLast(" please".count)).trimmingCharacters(in: edges)
        }
        let lower = phrase.lowercased()
        switch lower {
        case "stop", "stop all", "stop everything", "stop listening", "cancel all": return .stop
        case "wait", "pause", "hold on", "cancel", "cancel that", "stop that": return .wait
        case "the other one", "other one", "the other", "no, the other one", "no the other one": return .other
        case "click it", "click that", "click that one", "press it", "press that one": return .press
        default: break
        }
        if let number = choices[lower] { return .choose(number) }
        for lead in ["actually use ", "actually, use ", "no, use ", "no use ", "use "] where lower.hasPrefix(lead) {
            let instead = lower.hasSuffix(" instead")
            guard lead != "use " || instead else { return nil }
            let name = String(phrase.dropFirst(lead.count).dropLast(instead ? " instead".count : 0))
            guard !name.isEmpty, !CommandClauses.hasSequence(name) else { return nil }
            return .useApp(name)
        }
        return nil
    }

    var interrupts: Bool { self == .stop || self == .wait }
}
