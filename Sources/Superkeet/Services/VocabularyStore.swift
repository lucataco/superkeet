import Foundation
import os.log

/// The user's vocabulary, kept as JSON in Application Support.
final class VocabularyStore: ObservableObject, @unchecked Sendable {
    static let shared = VocabularyStore()
    @Published private(set) var entries: [VocabularyEntry] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var recoveryBackupURL: URL?
    private let fileURL: URL
    private let storeFile: RecoverableStoreFile
    private let log = Logger(subsystem: "com.superkeet.app", category: "VocabularyStore")

    init(fileURL: URL = AppPaths.applicationSupportDirectory.appendingPathComponent("vocabulary.json")) {
        self.fileURL = fileURL
        self.storeFile = RecoverableStoreFile(url: fileURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            entries = try JSONDecoder().decode([VocabularyEntry].self, from: Data(contentsOf: fileURL))
        } catch {
            // Never let the next save silently replace a file we couldn't read: back it up first.
            storeFile.needsRecoveryBackup = true
            errorMessage = "Could not load your vocabulary. The original file will be preserved before any changes are saved. \(error.localizedDescription)"
            log.error("Failed to load vocabulary: \(error.localizedDescription, privacy: .public)")
        }
    }

    func save(_ updated: [VocabularyEntry]) {
        dispatchPrecondition(condition: .onQueue(.main))
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let backup = try storeFile.write(JSONEncoder().encode(updated))
            entries = updated
            recoveryBackupURL = backup
            errorMessage = backup.map { "An earlier vocabulary could not be loaded. The original file is preserved at \($0.path)." }
        } catch {
            errorMessage = "Could not save your vocabulary: \(error.localizedDescription)"
            log.error("Failed to save vocabulary: \(error.localizedDescription, privacy: .public)")
        }
    }
}
