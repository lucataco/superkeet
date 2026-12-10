import Foundation

enum TakeCompletionNotice: Equatable {
    case transcribed
    case partial
    /// The microphone went away mid-take and the audio up to then was transcribed.
    case microphoneLost
    case noSpeech

    static func resolve(isPartial: Bool, processedText: String, microphoneLost: Bool = false) -> TakeCompletionNotice {
        if processedText.isEmpty { return .noSpeech }
        if microphoneLost { return .microphoneLost }
        return isPartial ? .partial : .transcribed
    }

    /// What to tell the user when the microphone went away before any words were recognised.
    static let microphoneLostWithNothingHeard = "The microphone disconnected before anything was recorded. Check it and try again."

    var statusText: String {
        switch self {
        case .transcribed: return "Transcription complete"
        case .partial: return "Part of the recording couldn't be transcribed."
        case .microphoneLost: return "The microphone disconnected during the recording. What it heard up to then was transcribed."
        case .noSpeech: return TranscriptOutcome.noSpeech.label
        }
    }

    var settingsDetail: String? {
        self == .partial || self == .microphoneLost ? statusText : nil
    }
}
