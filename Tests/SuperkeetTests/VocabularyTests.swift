import XCTest
@testable import Superkeet

final class VocabularyTests: XCTestCase {
    private func entry(_ term: String, _ soundsLike: String...) -> VocabularyEntry {
        VocabularyEntry(term: term, soundsLike: soundsLike)
    }

    private func fixed(_ text: String, _ entries: VocabularyEntry...) -> String {
        VocabularyCorrector.apply(text, entries: entries)
    }

    // MARK: - Sounds-like spellings

    func testSoundsLikeSpellingBecomesTheTermInAnyLetterCase() {
        let keet = entry("Superkeet", "super kate", "super kid")
        XCTAssertEqual(fixed("I opened Superkate and Super Kid.", entry("Superkeet", "superkate", "super kid")),
                       "I opened Superkeet and Superkeet.")
        XCTAssertEqual(fixed("SUPER KATE works", keet), "Superkeet works")
    }

    func testSpellingsMatchWholeWordsOnly() {
        let zed = entry("Zed", "z")
        XCTAssertEqual(fixed("Open it in Z before lunch.", zed), "Open it in Zed before lunch.")
        XCTAssertEqual(fixed("The zebra and the jazz.", zed), "The zebra and the jazz.")
    }

    func testSpellingOfSeveralWordsToleratesExtraSpace() {
        XCTAssertEqual(fixed("check the tail   scale node", entry("Tailscale", "tail scale")), "check the Tailscale node")
    }

    func testLongerSpellingWinsOverAShorterOneInsideIt() {
        XCTAssertEqual(
            fixed("ask cloud code to help", entry("Claude", "cloud"), entry("Claude Code", "cloud code")),
            "ask Claude Code to help"
        )
    }

    func testSpellingNeverFiresInsideATermThatIsAlreadyThere() {
        XCTAssertEqual(fixed("Open Notion AI now.", entry("Notion AI", "notion")), "Open Notion AI now.")
        XCTAssertEqual(fixed("my notion of it", entry("Notion AI", "notion")), "my Notion AI of it",
                       "outside the term the spelling applies as the user asked")
    }

    func testReplacementsDoNotCascade() {
        // "kit" becomes "Keet"; the result is not then read as a spelling of something else.
        XCTAssertEqual(fixed("a kit", entry("Keet", "kit"), entry("Parakeet", "keet")), "a Keet")
    }

    // MARK: - Automatic fixes

    func testTermInAnotherLetterCaseIsRewritten() {
        XCTAssertEqual(fixed("superkeet and SUPERKEET", entry("Superkeet")), "Superkeet and Superkeet")
        XCTAssertEqual(fixed("Kubectl get pods", entry("kubectl")), "kubectl get pods")
    }

    func testTermSplitBySpacesOrHyphensIsJoined() {
        XCTAssertEqual(fixed("the tail scale node and Tail-Scale", entry("Tailscale")), "the Tailscale node and Tailscale")
        XCTAssertEqual(fixed("install black hole first", entry("BlackHole")), "install BlackHole first")
        XCTAssertEqual(fixed("open visual studiocode", entry("Visual Studio Code")), "open Visual Studio Code")
    }

    func testJoiningStopsAtWordEdgesAndPunctuation() {
        let tailscale = entry("Tailscale")
        XCTAssertEqual(fixed("the tail scales well", tailscale), "the tail scales well")
        XCTAssertEqual(fixed("a long tail. Scale it up", tailscale), "a long tail. Scale it up")
        XCTAssertEqual(fixed("retail scale", tailscale), "retail scale")
    }

    func testPunctuationInsideATermMayBeMissing() {
        XCTAssertEqual(fixed("a node js server and nodejs", entry("Node.js")), "a Node.js server and Node.js")
    }

    func testShortTermsChangeOnlyThroughTheirSpellings() {
        XCTAssertEqual(fixed("go to the zed store", entry("Go"), entry("Zed")), "go to the zed store")
        XCTAssertEqual(fixed("written in go lang", entry("Go", "go lang")), "written in Go")
        XCTAssertEqual(fixed("written in Go lang", entry("Go", "go lang")), "written in Go",
                       "a spelling that reaches past the term replaces it")
    }

    func testPossessivesAndPunctuationAroundATermAreKept() {
        XCTAssertEqual(fixed("superkeet's menu, (superkeet).", entry("Superkeet")), "Superkeet's menu, (Superkeet).")
    }

    func testNonEnglishLettersCountAsLetters() {
        XCTAssertEqual(fixed("la señora peña llegó", entry("Peña")), "la señora Peña llegó")
        XCTAssertEqual(fixed("campeña", entry("Peña")), "campeña")
    }

    func testNothingToDoLeavesTextUntouched() {
        XCTAssertEqual(fixed("plain text", entry("Superkeet", "super kate")), "plain text")
        XCTAssertEqual(VocabularyCorrector.apply("plain text", entries: []), "plain text")
        XCTAssertEqual(fixed("", entry("Superkeet")), "")
        XCTAssertEqual(fixed("text", entry("  ")), "text")
    }

    // MARK: - Entries

    func testSpellingsAreSplitOnCommasAndLinesAndDeduplicated() {
        XCTAssertEqual(
            VocabularyEntry.spellings(from: " super  kate, Super Kate ,\nsuper kid,, "),
            ["super kate", "super kid"]
        )
    }

    func testEngineTermsAreCleanUniqueAndBounded() {
        let long = String(repeating: "a", count: VocabularyCorrector.maximumEngineTermLength + 1)
        XCTAssertEqual(
            VocabularyCorrector.engineTerms(from: [entry(" Super  keet "), entry("Superkeet"), entry("Super keet"), entry(""), entry(long)]),
            ["Super keet", "Superkeet"]
        )
        let many = (0..<300).map { entry("Term\($0)") }
        XCTAssertEqual(VocabularyCorrector.engineTerms(from: many).count, VocabularyCorrector.maximumEngineTerms)
    }

    func testEntryDecodesLeniently() throws {
        let decoded = try JSONDecoder().decode([VocabularyEntry].self, from: Data(#"[{"term":"Superkeet"}]"#.utf8))
        XCTAssertEqual(decoded.first?.term, "Superkeet")
        XCTAssertEqual(decoded.first?.soundsLike, [])
    }

    // MARK: - Pipeline

    func testVocabularyRunsBeforeTheOtherTextSteps() {
        let text = TranscriptTextProcessor.process(
            "Open super kate.", removeFillers: false,
            replacements: [PhraseReplacement(phrase: "Superkeet", replacement: "the app")],
            bundleID: "", spokenCommands: false, vocabulary: [entry("Superkeet", "super kate")]
        )
        XCTAssertEqual(text, "Open the app.", "a phrase replacement can build on the corrected name")
    }

    func testCommandsGetTheVocabularyToo() {
        let event = TranscriptEvent(type: "complete", sessionID: "s", text: "open super kate", status: "ok")
        XCTAssertEqual(
            CommandTranscriptDelivery.decide(
                event: event, commandMode: true, replacements: [], bundleID: "",
                vocabulary: [entry("Superkeet", "super kate")]
            ),
            .command("open Superkeet")
        )
    }

    // MARK: - Store

    func testStoreRoundTripsAndPreservesAFileItCannotRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("vocabulary.json")

        let entries = [entry("Superkeet", "super kate"), entry("Tailscale")]
        let store = VocabularyStore(fileURL: url)
        XCTAssertTrue(store.entries.isEmpty)
        store.save(entries)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(VocabularyStore(fileURL: url).entries, entries)

        try Data("not json".utf8).write(to: url)
        let damaged = VocabularyStore(fileURL: url)
        XCTAssertTrue(damaged.entries.isEmpty)
        XCTAssertNotNil(damaged.errorMessage)
        damaged.save(entries)
        let backup = try XCTUnwrap(damaged.recoveryBackupURL)
        XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "not json")
        XCTAssertEqual(VocabularyStore(fileURL: url).entries, entries)
    }
}
