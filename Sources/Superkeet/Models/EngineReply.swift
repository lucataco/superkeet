import Foundation

struct EngineReply: Decodable, Equatable {
    let status: String
    let state: String?
    let sessionID: String?
    let protocolVersion: Int?
    let message: String?
    /// Optional abilities the engine names in its replies (parakeet-cli 0.1.14+); older engines
    /// send none.
    var features: [String]?

    enum CodingKeys: String, CodingKey {
        case status, state, message, features
        case sessionID = "session_id"
        case protocolVersion = "protocol_version"
    }

    init?(decoding response: String?) {
        guard let data = response?.data(using: .utf8),
              let reply = try? JSONDecoder().decode(EngineReply.self, from: data) else { return nil }
        self = reply
    }

    var isOK: Bool { status == "ok" }

    /// The engine accepts a `vocabulary` list with `start` and favours those words.
    var favoursVocabulary: Bool { features?.contains("vocabulary") == true }

    /// The engine answered but refused the command, so it is alive and must not be restarted.
    var rejection: String? {
        guard status == "error" else { return nil }
        let reason = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? "Dictation couldn't handle that request." : reason
    }
}
