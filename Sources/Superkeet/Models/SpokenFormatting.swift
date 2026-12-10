import Foundation

/// Spoken formatting phrases: "new line", "line break" and "new paragraph" become line breaks,
/// "open quote" … "close quote" and "quote" … "unquote" become quotation marks. A phrase must be
/// whole words, so "newline" and "new liner" stay as they are, and the commas, periods and spaces
/// the speech model puts around a phrase go with it.
enum SpokenFormatting {
    private enum Command {
        case lineBreak(String)
        case openQuote
        case closeQuote
    }

    private static let commands: [(words: [String], command: Command)] = [
        (["new", "paragraph"], .lineBreak("\n\n")),
        (["new", "line"], .lineBreak("\n")),
        (["line", "break"], .lineBreak("\n")),
        (["open", "quote"], .openQuote),
        (["close", "quote"], .closeQuote)
    ]

    private static let sentenceMarks: Set<Character> = [".", "?", "!"]
    /// The longest run of words "quote" … "unquote" may wrap. Past this the pair is more likely
    /// two unrelated uses of the words than one quotation.
    private static let maximumQuotedWords = 12

    static func apply(_ transcript: String) -> String {
        let chars = Array(transcript)
        var out = ""
        var index = 0
        // Where the "unquote" that closes an open "quote" starts and ends.
        var pendingUnquote: (start: Int, end: Int)?
        while index < chars.count {
            let startsWord = index == 0 || !(isWordCharacter(chars[index - 1]) || isWordJoiner(chars[index - 1]))
            if let pending = pendingUnquote, pending.start == index {
                pendingUnquote = nil
                // The model may put the same sentence mark on the quoted words and on the closing
                // phrase. Keep the one inside the quotation.
                var end = pending.end
                if end < chars.count, sentenceMarks.contains(chars[end]),
                   let last = out.last(where: { !isSpace($0) }), sentenceMarks.contains(last) {
                    end += 1
                }
                index = emit(.closeQuote, into: &out, chars: chars, end: end)
                continue
            }
            if startsWord, let (command, end) = command(in: chars, at: index) {
                index = emit(command, into: &out, chars: chars, end: end)
                continue
            }
            if startsWord, pendingUnquote == nil, let end = word("quote", in: chars, at: index),
               let close = unquote(in: chars, after: end) {
                pendingUnquote = close
                index = emit(.openQuote, into: &out, chars: chars, end: end)
                continue
            }
            out.append(chars[index])
            index += 1
        }
        return out
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    private static func isWordJoiner(_ character: Character) -> Bool {
        character == "-" || character == "'" || character == "’"
    }

    /// Whitespace within a line. Line breaks are kept: they are what the commands produce.
    private static func isSpace(_ character: Character) -> Bool {
        character.isWhitespace && !character.isNewline
    }

    /// The command whose words start at `start`, and where they end.
    private static func command(in chars: [Character], at start: Int) -> (Command, Int)? {
        for (words, command) in commands {
            var position = start
            var matched = true
            for (number, expected) in words.enumerated() {
                if number > 0 {
                    let afterSpaces = skip(chars, from: position, also: [])
                    guard afterSpaces > position else { matched = false; break }
                    position = afterSpaces
                }
                guard let end = prefix(expected, in: chars, at: position) else { matched = false; break }
                position = end
            }
            if matched, position == chars.count || !isWordCharacter(chars[position]) {
                return (command, position)
            }
        }
        return nil
    }

    /// Where `text` ends when `chars` continues with it at `start`, ignoring case.
    private static func prefix(_ text: String, in chars: [Character], at start: Int) -> Int? {
        var position = start
        for expected in text {
            guard position < chars.count, chars[position].lowercased() == String(expected) else { return nil }
            position += 1
        }
        return position
    }

    /// Where the whole word `text` starting at `start` ends, if it is there.
    private static func word(_ text: String, in chars: [Character], at start: Int) -> Int? {
        guard let end = prefix(text, in: chars, at: start),
              end == chars.count || !isWordCharacter(chars[end]) else { return nil }
        return end
    }

    /// Where the first "unquote" or "end quote" after `from` starts and ends, when some words come
    /// between. "Quote unquote experts" is a figure of speech, not a quotation.
    private static func unquote(in chars: [Character], after from: Int) -> (start: Int, end: Int)? {
        var words = 0
        var index = from
        while index < chars.count {
            let character = chars[index]
            if character.isNewline { return nil }
            if sentenceMarks.contains(character) {
                let close = skip(chars, from: index + 1, also: [])
                guard words > 0, let end = closing(in: chars, at: close) else { return nil }
                return (close, end)
            }
            guard isWordCharacter(character) else {
                index += 1
                continue
            }
            // "The end quote" names a quotation; it is not a spoken closing phrase.
            if word("end", in: chars, at: index) != nil, lastWord(of: chars[from..<index]) == "the" {
                return nil
            }
            if let end = closing(in: chars, at: index) {
                return (1...maximumQuotedWords).contains(words) ? (index, end) : nil
            }
            // A second "quote" inside the first makes the pairing ambiguous.
            if word("quote", in: chars, at: index) != nil || words == maximumQuotedWords { return nil }
            words += 1
            while index < chars.count, isWordCharacter(chars[index]) || isWordJoiner(chars[index]) {
                index += 1
            }
        }
        return nil
    }

    private static func lastWord(of chars: ArraySlice<Character>) -> String? {
        String(chars).split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() }
    }

    private static func closing(in chars: [Character], at index: Int) -> Int? {
        if let end = word("unquote", in: chars, at: index) { return end }
        guard let end = word("end", in: chars, at: index) else { return nil }
        let quote = skip(chars, from: end, also: [])
        return quote > end ? word("quote", in: chars, at: quote) : nil
    }

    private static func trimEnd(_ out: inout String, also: Set<Character>) {
        while let last = out.last, isSpace(last) || also.contains(last) {
            out.removeLast()
        }
    }

    private static func skip(_ chars: [Character], from start: Int, also: Set<Character>) -> Int {
        var index = start
        while index < chars.count, isSpace(chars[index]) || also.contains(chars[index]) {
            index += 1
        }
        return index
    }

    /// Writes `command` and returns where the transcript continues.
    private static func emit(_ command: Command, into out: inout String, chars: [Character], end: Int) -> Int {
        switch command {
        case .lineBreak(let breaks):
            trimEnd(&out, also: [",", ";"])
            out += breaks
            return skip(chars, from: end, also: [",", ".", ";", ":"])
        case .openQuote:
            trimEnd(&out, also: [])
            if let last = out.last, !last.isNewline, last != "(", last != "[", last != "\"" {
                out.append(" ")
            }
            out.append("\"")
            return skip(chars, from: end, also: [",", ".", ":"])
        case .closeQuote:
            trimEnd(&out, also: [","])
            out.append("\"")
            let next = skip(chars, from: end, also: [])
            if next < chars.count, isWordCharacter(chars[next]) {
                out.append(" ")
            }
            return next
        }
    }
}
