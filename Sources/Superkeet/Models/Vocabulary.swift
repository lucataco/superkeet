import Foundation

/// A word or name the user expects to dictate, with the ways the speech model tends to
/// mishear it.
struct VocabularyEntry: Identifiable, Codable, Equatable {
    var id = UUID()
    /// The word as it should be written, for example "Superkeet".
    var term: String
    /// What the transcript says instead, for example "super keet" or "super kit".
    var soundsLike: [String] = []

    var isValid: Bool { !VocabularyCorrector.normalized(term).isEmpty }
}

extension VocabularyEntry {
    /// Lenient decoding, so a file written by another version still loads.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        term = try container.decodeIfPresent(String.self, forKey: .term) ?? ""
        soundsLike = try container.decodeIfPresent([String].self, forKey: .soundsLike) ?? []
    }

    /// Splits what the user typed into separate spellings: commas or line breaks between them.
    static func spellings(from typed: String) -> [String] {
        var seen = Set<String>()
        return typed.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { VocabularyCorrector.normalized(String($0)) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}

/// Writes vocabulary terms the way the user spelled them, after recognition.
///
/// Three things are rewritten to a term, each only as a whole word or phrase:
/// - one of its "sounds like" spellings, in any letter case;
/// - the term itself in another letter case ("superkeet");
/// - the term broken up by spaces or hyphens ("super keet", "tail-scale").
///
/// The last two need no spellings, but only apply to terms of at least
/// `minimumAutomaticLetters` letters and digits: a short name such as "Go" or "Zed" is also an
/// everyday word or syllable, so it changes only where a spelling says so.
enum VocabularyCorrector {
    static let minimumAutomaticLetters = 4
    /// What the engine accepts, mirrored here so the app never sends more.
    static let maximumEngineTerms = 256
    static let maximumEngineTermLength = 80

    static func apply(_ text: String, entries: [VocabularyEntry]) -> String {
        let entries = entries.filter(\.isValid)
        guard !entries.isEmpty, !text.isEmpty else { return text }
        let whole = NSRange(text.startIndex..., in: text)
        typealias Edit = (range: NSRange, replacement: String)
        let overlaps = { (range: NSRange, edits: [Edit]) in
            edits.contains { NSIntersectionRange($0.range, range).length > 0 }
        }

        // Where a term already stands, longest first. A spelling never fires inside one
        // ("notion" inside "Notion AI").
        var standing: [Edit] = []
        for term in entries.map({ normalized($0.term) }).sorted(by: { $0.count > $1.count }) {
            guard let regex = termRegex(term) else { continue }
            for match in regex.matches(in: text, range: whole) where !overlaps(match.range, standing) {
                standing.append((match.range, term))
            }
        }

        let spellings = entries
            .flatMap { entry in
                entry.soundsLike.map { (spelling: normalized($0), term: normalized(entry.term)) }
            }
            .filter { !$0.spelling.isEmpty && $0.spelling != $0.term }
            .sorted { $0.spelling.count > $1.spelling.count }
        var edits: [Edit] = []
        for (spelling, term) in spellings {
            guard let regex = phraseRegex(spelling) else { continue }
            for match in regex.matches(in: text, range: whole) where !overlaps(match.range, edits) {
                let insideTerm = standing.contains { NSUnionRange($0.range, match.range) == $0.range }
                if !insideTerm { edits.append((match.range, term)) }
            }
        }
        // A spelling that reaches past a standing term ("go lang" over "go") replaces it.
        edits += standing.filter { !overlaps($0.range, edits) }

        let result = NSMutableString(string: text)
        for edit in edits.sorted(by: { $0.range.location > $1.range.location }) {
            result.replaceCharacters(in: edit.range, with: edit.replacement)
        }
        return result as String
    }

    /// The terms to send to the speech engine so it favours them while decoding.
    static func engineTerms(from entries: [VocabularyEntry]) -> [String] {
        var seen = Set<String>()
        return entries.map { normalized($0.term) }
            .filter { !$0.isEmpty && $0.count <= maximumEngineTermLength && seen.insert($0).inserted }
            .prefix(maximumEngineTerms)
            .map { $0 }
    }

    /// Trimmed, with runs of whitespace collapsed to one space.
    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static let wordStart = "(?<![\\p{L}\\p{N}_])"
    private static let wordEnd = "(?![\\p{L}\\p{N}_])"

    /// Matches the term in any letter case, and when spaces or hyphens break it up. A term too
    /// short for that matches only exactly as written.
    private static func termRegex(_ term: String) -> NSRegularExpression? {
        let letters = term.filter { $0.isLetter || $0.isNumber }
        guard letters.count >= minimumAutomaticLetters else {
            return phraseRegex(term, options: [])
        }
        let pieces = term.filter { !$0.isWhitespace }.map { character -> String in
            let escaped = NSRegularExpression.escapedPattern(for: String(character))
            // Punctuation inside a term ("Node.js") may be missing from the transcript.
            return character.isLetter || character.isNumber ? escaped : "(?:\(escaped))?"
        }
        return try? NSRegularExpression(
            pattern: wordStart + pieces.joined(separator: "[ \\-]?") + wordEnd, options: .caseInsensitive
        )
    }

    private static func phraseRegex(
        _ phrase: String, options: NSRegularExpression.Options = .caseInsensitive
    ) -> NSRegularExpression? {
        let words = phrase.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
        guard !words.isEmpty else { return nil }
        return try? NSRegularExpression(
            pattern: wordStart + words.joined(separator: "\\s+") + wordEnd, options: options
        )
    }
}
