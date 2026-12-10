import XCTest
@testable import Superkeet

final class DictationContinuationTests: XCTestCase {
    func testADictationJoinsThePasteBeforeItWithASpace() {
        XCTAssertEqual(DictationContinuation.join("Second one.", after: "First one."), " Second one.")
        XCTAssertEqual(DictationContinuation.join("Next", after: "First one.\n"), "Next", "a new line needs no space")
        XCTAssertEqual(DictationContinuation.join("Next", after: "First one. "), "Next")
        XCTAssertEqual(DictationContinuation.join("inside)", after: "(open"), " inside)")
        XCTAssertEqual(DictationContinuation.join("inside", after: "("), "inside")
        XCTAssertEqual(DictationContinuation.join(", and more", after: "First"), ", and more")
        XCTAssertEqual(DictationContinuation.join("", after: "First."), "")
        XCTAssertEqual(DictationContinuation.join("Next", after: ""), "Next")
    }

    func testAnUnfinishedSentenceIsContinuedInLowerCase() {
        XCTAssertEqual(
            DictationContinuation.join("And if you see it.", after: "Because if I don't do that,"),
            " and if you see it."
        )
        XCTAssertEqual(DictationContinuation.join("The rest.", after: "We shipped"), " the rest.")
        XCTAssertEqual(DictationContinuation.join("Then he said \"No.\"", after: "She said \"Yes.\""), " Then he said \"No.\"")
    }

    func testNamesAndTheWordIKeepTheirCapitalMidSentence() {
        XCTAssertEqual(DictationContinuation.join("Paris is lovely.", after: "We flew to"), " Paris is lovely.")
        XCTAssertEqual(DictationContinuation.join("I think so.", after: "Well,"), " I think so.")
        XCTAssertEqual(DictationContinuation.join("Andy agreed.", after: "Well,"), " Andy agreed.", "only whole words count")
        XCTAssertEqual(DictationContinuation.join("AND that.", after: "Well,"), " AND that.", "said in capitals")
        XCTAssertEqual(DictationContinuation.join("A plan.", after: "We need"), " a plan.")
    }

    func testOnlyAnUninterruptedPasteIntoTheSameAppIsContinued() {
        var continuation = DictationContinuation()
        XCTAssertEqual(continuation.joined("Hello.", processIdentifier: 7, inputRevision: 3), "Hello.", "nothing to continue yet")

        continuation.record(text: "Hello.", processIdentifier: 7, inputRevision: 3)
        XCTAssertEqual(continuation.joined("Again.", processIdentifier: 7, inputRevision: 3), " Again.")
        XCTAssertEqual(continuation.joined("Again.", processIdentifier: 7, inputRevision: 4), "Again.", "a key or click since")
        XCTAssertEqual(continuation.joined("Again.", processIdentifier: 8, inputRevision: 3), "Again.", "another app")
        XCTAssertEqual(continuation.joined("Again.", processIdentifier: nil, inputRevision: 3), "Again.")

        continuation.clear()
        XCTAssertEqual(continuation.joined("Again.", processIdentifier: 7, inputRevision: 3), "Again.")
    }

    func testInputActivityRevisionChangesWithEveryKeyOrClick() {
        let activity = UserInputActivity()
        let before = activity.revision
        activity.noteInput()
        XCTAssertNotEqual(activity.revision, before)
    }
}
