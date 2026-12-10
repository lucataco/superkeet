import Foundation

enum CommandTranscriptDelivery: Equatable {
    case dictation
    case command(String)
    case empty
    case ignored
    case failure(String)

    static func decide(
        event: TranscriptEvent, commandMode: Bool,
        replacements: [PhraseReplacement], bundleID: String,
        vocabulary: [VocabularyEntry] = []
    ) -> Self {
        guard commandMode else { return .dictation }
        if event.isPartial {
            let detail = event.message.map { " \($0)" } ?? ""
            return .failure("The command transcript was incomplete. Please try again.\(detail)")
        }
        let raw = event.text ?? ""
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty }
        let corrected = TranscriptTextProcessor.replacePhrases(
            VocabularyCorrector.apply(raw, entries: vocabulary), rules: replacements, bundleID: bundleID
        )
        guard !CommandLeadIn.isAcknowledgement(corrected) else { return .ignored }
        return .command(corrected)
    }
}
