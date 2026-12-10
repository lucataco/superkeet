import XCTest
@testable import Superkeet

final class SpokenFormattingTests: XCTestCase {
    func testBreaksReplaceTheirPhrasesAndThePunctuationAroundThem() {
        XCTAssertEqual(SpokenFormatting.apply("Hello. New line. Next"), "Hello.\nNext")
        XCTAssertEqual(SpokenFormatting.apply("One. New paragraph. Two."), "One.\n\nTwo.")
        XCTAssertEqual(SpokenFormatting.apply("one, line break, two"), "one\ntwo")
        XCTAssertEqual(SpokenFormatting.apply("a NEW LINE new line b"), "a\n\nb")
        XCTAssertEqual(SpokenFormatting.apply("Thanks. New line."), "Thanks.\n")
    }

    func testOpenAndCloseQuoteBecomeQuotationMarks() {
        XCTAssertEqual(SpokenFormatting.apply("He said open quote hi close quote."), "He said \"hi\".")
        XCTAssertEqual(
            SpokenFormatting.apply("He said, Open quote, hello, close quote, and left."),
            "He said, \"hello\", and left."
        )
        XCTAssertEqual(SpokenFormatting.apply("open quote yes close quote then"), "\"yes\" then")
    }

    func testQuoteUnquoteWrapsTheWordsBetween() {
        XCTAssertEqual(SpokenFormatting.apply("He said quote hello unquote."), "He said \"hello\".")
        XCTAssertEqual(SpokenFormatting.apply("Quote, something, unquote, and more"), "\"something\", and more")
        XCTAssertEqual(SpokenFormatting.apply("She wrote quote on my way end quote and left"), "She wrote \"on my way\" and left")
        XCTAssertEqual(
            SpokenFormatting.apply("open quote a close quote and quote b unquote"),
            "\"a\" and \"b\""
        )
        XCTAssertEqual(SpokenFormatting.apply("He said quote Stop. Unquote. Then left."), "He said \"Stop.\" Then left.")
    }

    func testOrdinaryUsesOfTheWordsStayAsSpoken() {
        for text in [
            "Can I get a quote for this",
            "quote unquote experts",
            "an unquote alone",
            "quotes and quoted text unquoted",
            "Use a newline here",
            "She is a new liner",
            "the brand-new line of products",
            "We need a renew line item",
            "I read the end quote twice",
            ""
        ] {
            XCTAssertEqual(SpokenFormatting.apply(text), text)
        }
    }

    func testTextAroundACommandKeepsItsOwnSpacing() {
        XCTAssertEqual(SpokenFormatting.apply("First\nnew line second"), "First\n\nsecond")
        XCTAssertEqual(SpokenFormatting.apply("Café, new line, naïve"), "Café\nnaïve")
    }
}
