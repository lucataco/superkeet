import SwiftUI

struct VocabularyView: View {
    @ObservedObject private var store = VocabularyStore.shared
    @ObservedObject private var parakeetService = ParakeetService.shared
    @State private var term = ""
    @State private var soundsLike = ""

    private var draft: VocabularyEntry {
        VocabularyEntry(
            term: VocabularyCorrector.normalized(term),
            soundsLike: VocabularyEntry.spellings(from: soundsLike)
        )
    }

    /// A term that is already listed, in any letter case, would only shadow the first one.
    private var isDuplicate: Bool {
        let wanted = draft.term.lowercased()
        return store.entries.contains { VocabularyCorrector.normalized($0.term).lowercased() == wanted }
    }

    var body: some View {
        Section {
            ForEach(store.entries) { entry in
                HStack {
                    VStack(alignment: .leading) {
                        Text(entry.term)
                        if !entry.soundsLike.isEmpty {
                            Text("Sounds like: \(entry.soundsLike.joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Remove") { store.save(store.entries.filter { $0.id != entry.id }) }
                        .accessibilityLabel("Remove \(entry.term) from vocabulary")
                }
            }
            TextField("Word or name (for example, Superkeet)", text: $term)
            TextField("Sounds like, separated by commas (for example, super keet, super kit)", text: $soundsLike)
            Button("Add to Vocabulary") {
                store.save(store.entries + [draft])
                if store.errorMessage == nil { term = ""; soundsLike = "" }
            }
            .disabled(!draft.isValid || isDuplicate)
            if let error = store.errorMessage { Text(error).foregroundStyle(.orange) }
        } header: {
            Text("Vocabulary")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        let engine = parakeetService.engineFavoursVocabulary
            ? "The speech engine also favours these words while it listens."
            : "This version of the speech engine does not favour these words while it listens, so the corrections happen afterwards only."
        return "Names and jargon to write the way you spell them. A word is fixed when the transcript has it in another letter case or split up (‘super keet’), and wherever one of its ‘sounds like’ spellings appears. \(engine) A name made of everyday words, such as BlackHole, is also written when you say those words."
    }
}
