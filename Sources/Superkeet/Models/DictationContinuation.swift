import Foundation

/// The last automatic paste, kept so the next dictation can continue it. Two dictations in a row
/// with no typing or clicking between them land in the same place, so the second is joined to the
/// first with a space and reads as part of the same text.
struct DictationContinuation: Equatable, Sendable {
    struct Paste: Equatable, Sendable {
        let text: String
        let processIdentifier: pid_t
        /// `UserInputActivity.revision` when the paste landed. Any later typing or click changes it.
        let inputRevision: UInt64
    }

    private(set) var previous: Paste?

    mutating func record(text: String, processIdentifier: pid_t, inputRevision: UInt64) {
        previous = Paste(text: text, processIdentifier: processIdentifier, inputRevision: inputRevision)
    }

    mutating func clear() {
        previous = nil
    }

    /// `next` as it should be pasted: joined to the previous paste when it goes to the same app
    /// and the user has not typed or clicked since, otherwise unchanged.
    func joined(_ next: String, processIdentifier: pid_t?, inputRevision: UInt64) -> String {
        guard let previous, previous.processIdentifier == processIdentifier,
              previous.inputRevision == inputRevision else { return next }
        return Self.join(next, after: previous.text)
    }

    static func join(_ next: String, after previous: String) -> String {
        guard let last = previous.last, let first = next.first else { return next }
        let joined = endsSentence(previous) ? next : lowercasingSentenceOpener(next)
        return needsSpace(between: last, and: first) ? " " + joined : joined
    }

    private static let closers: Set<Character> = ["'", "\"", "”", "’", ")", "]", "}"]
    private static let sentenceEnds: Set<Character> = [".", "?", "!", "…"]
    private static let openingMarks: Set<Character> = ["(", "[", "{", "“"]
    private static let closingMarks: Set<Character> = [",", ".", "?", "!", ";", ":", ")", "]", "}", "”"]

    /// Words a sentence often opens with that are only capitalised because they came first. Names
    /// and "I" are not here, so they keep their capital mid-sentence.
    private static let sentenceOpeners: Set<String> = [
        "a", "an", "and", "as", "because", "but", "for", "if", "nor", "or", "so", "the", "then",
        "though", "to", "when", "while", "yet"
    ]

    private static func endsSentence(_ text: String) -> Bool {
        if text.last?.isNewline == true { return true }
        var trimmed = Substring(text)
        while let last = trimmed.last, last.isWhitespace || closers.contains(last) {
            trimmed.removeLast()
        }
        return trimmed.last.map(sentenceEnds.contains) ?? true
    }

    private static func needsSpace(between previous: Character, and first: Character) -> Bool {
        !(previous.isWhitespace || first.isWhitespace || openingMarks.contains(previous) || closingMarks.contains(first))
    }

    private static func lowercasingSentenceOpener(_ text: String) -> String {
        guard let start = text.firstIndex(where: \.isLetter), text[start].isUppercase else { return text }
        let word = text[start...].prefix { $0.isLetter || $0 == "'" || $0 == "’" }
        // "And" was capitalised for its position; "AND" was said that way.
        guard word.dropFirst().allSatisfy(\.isLowercase), sentenceOpeners.contains(word.lowercased()) else { return text }
        return text.replacingCharacters(in: start...start, with: text[start].lowercased())
    }
}
