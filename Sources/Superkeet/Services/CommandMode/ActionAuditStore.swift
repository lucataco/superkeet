import Foundation
import os.log

struct ActionAuditEntry: Codable, Equatable {
    let timestamp: Date
    let serverName: String
    let toolName: String
    let risk: String
    let arguments: String
    let outcome: String
    let detail: String?
    var sinceCommandMs: Int?
    var durationMs: Int?
    var commandID: UUID?
    var clauseIndex: Int?
}

final class ActionAuditStore: @unchecked Sendable {
    static let shared = ActionAuditStore()

    static let defaultMaxEntries = 2_000
    static let defaultMaxBytes = 1_000_000

    private let fileURL: URL
    private let maxEntries: Int
    private let maxBytes: Int
    private let log = Logger(subsystem: "com.superkeet.app", category: "ActionAuditStore")
    /// Guards `timelineStart`, which callers read synchronously.
    private let lock = NSLock()
    /// All file I/O runs here, in order, so recording an entry never blocks the main thread.
    /// Reads go through the same queue and therefore see every entry recorded before them.
    private let io = DispatchQueue(label: "com.superkeet.action-audit", qos: .utility)
    private var entryCount: Int?
    private var timelineStart: Date?

    init(
        fileURL: URL = AppPaths.applicationSupportDirectory.appendingPathComponent("action-audit.log"),
        maxEntries: Int = ActionAuditStore.defaultMaxEntries,
        maxBytes: Int = ActionAuditStore.defaultMaxBytes
    ) {
        self.fileURL = fileURL
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1, maxBytes)
    }

    var logFileURL: URL { fileURL }

    func clear() {
        io.sync {
            try? FileManager.default.removeItem(at: fileURL)
            entryCount = 0
        }
    }

    func flush() {
        io.sync {}
    }

    private static func lineCount(at url: URL) -> Int {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        return contents.split(separator: "\n", omittingEmptySubsequences: true).count
    }

    func beginTimeline(at date: Date = Date(), replacing: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        if replacing || timelineStart == nil { timelineStart = date }
    }

    func endTimeline() {
        lock.lock()
        defer { lock.unlock() }
        timelineStart = nil
    }

    /// Display strings, tool errors, URLs and plan summaries can all echo speech.
    /// Serialize only known metadata, including when a tool returns malformed JSON.
    private static func metadata(server: String, tool: String, arguments: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else { return "{}" }
        var fields: [String: Any] = [:]
        if let text = object["text"] as? String { fields["textLength"] = text.count }
        if tool == "plan", let steps = object["steps"] as? [Any] { fields["stepCount"] = steps.count }
        if server == "superkeet" {
            if tool == "open_app" { fields["name"] = object["name"] as? String }
            if ["type_text", "press_shortcut"].contains(tool) { fields["app"] = object["app"] as? String }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    func record(
        serverName: String,
        toolName: String,
        risk: ActionToolRisk,
        argumentsJSON: String,
        outcome: String,
        detail: String? = nil,
        durationMs: Int? = nil,
        commandID: UUID? = nil,
        clauseIndex: Int? = nil,
        launchReason: String? = nil
    ) {
        let now = Date()
        lock.lock()
        let sinceCommand = timelineStart.map { max(0, Int(now.timeIntervalSince($0) * 1_000)) }
        lock.unlock()
        let entry = ActionAuditEntry(
            timestamp: now,
            serverName: serverName,
            toolName: toolName,
            risk: risk.rawValue,
            arguments: Self.metadata(server: serverName, tool: toolName, arguments: argumentsJSON),
            outcome: outcome,
            detail: launchReason ?? Self.returnCount(detail),
            sinceCommandMs: sinceCommand,
            durationMs: durationMs,
            commandID: commandID,
            clauseIndex: clauseIndex
        )
        append(entry)
    }

    private static func returnCount(_ detail: String?) -> String? {
        guard let detail, detail.range(of: #"\AReturned (?:nothing|[0-9]+ characters)\.\z"#, options: .regularExpression) != nil else { return nil }
        return detail
    }

    func entries() -> [ActionAuditEntry] {
        io.sync { readEntries() }
    }

    private func readEntries() -> [ActionAuditEntry] {
        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return contents
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                guard let data = line.data(using: .utf8) else { return nil }
                return try? decoder.decode(ActionAuditEntry.self, from: data)
            }
    }

    private func append(_ entry: ActionAuditEntry) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let encoded = try? encoder.encode(entry) else { return }
        let line = encoded + Data([0x0A])
        io.async { [self] in write(line) }
    }

    private func write(_ line: Data) {
        dispatchPrecondition(condition: .onQueue(io))
        do {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try line.write(to: fileURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
            if let known = entryCount {
                entryCount = known + 1
            } else {
                entryCount = Self.lineCount(at: fileURL)
            }
        } catch {
            log.error("Failed to append action audit entry: \(error.localizedDescription, privacy: .public)")
        }
        pruneIfNeeded()
    }

    static let pruneRetainFraction = 0.75

    static func pruneTarget(for limit: Int) -> Int {
        max(1, Int(Double(limit) * pruneRetainFraction))
    }

    private func pruneIfNeeded() {
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let size = (attributes?[.size] as? Int) ?? 0
        guard (entryCount ?? 0) > maxEntries || size > maxBytes else { return }

        guard let contents = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        let lines = contents
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        entryCount = lines.count

        // Trim to below the limits, not just under them. Stopping right at the limit made every
        // following append go over again and rewrite the whole (~1 MB) file.
        let targetEntries = Self.pruneTarget(for: maxEntries)
        let targetBytes = Self.pruneTarget(for: maxBytes)
        var totalBytes = lines.reduce(0) { $0 + $1.utf8.count + 1 }
        var start = 0
        while lines.count - start > 1, totalBytes > targetBytes || lines.count - start > targetEntries {
            totalBytes -= lines[start].utf8.count + 1
            start += 1
        }

        guard start > 0 else { return }
        let kept = lines[start...].joined(separator: "\n") + "\n"
        do {
            try kept.write(to: fileURL, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            entryCount = lines.count - start
        } catch {
            log.error("Failed to prune action audit log: \(error.localizedDescription, privacy: .public)")
        }
    }
}
