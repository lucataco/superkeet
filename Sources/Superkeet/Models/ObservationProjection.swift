import Foundation

enum ObservationProjection {
    static let defaultLimit = ActionResultText.modelLimit
    static let labelLimit = 48
    static let valueLimit = 32

    /// Bridge the Foundation containers once, then share them between binding and ranking.
    struct Snapshot {
        let root: [String: Any]
        let elements: [[String: Any]]?
        let windows: [[String: Any]]?
        let apps: [[String: Any]]?

        init?(_ json: String) {
            guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
            self.root = root
            elements = root["elements"] as? [[String: Any]]
            windows = root["windows"] as? [[String: Any]]
            apps = root["apps"] as? [[String: Any]]
        }
    }

    static func compact(json: String, focus: Set<String>, limit: Int = defaultLimit) -> String? {
        Snapshot(json).flatMap { compact(snapshot: $0, focus: focus, limit: limit) }
    }

    // The nonisolated async boundary keeps the decoded JSON on the generic executor.
    static func process(json: String, toolName: String, binding: ObservationBinding,
                        focus: Set<String>?) async throws -> (binding: ObservationBinding, output: String?) {
        try Task.checkCancellation()
        let snapshot = Snapshot(json)
        var updated = binding
        updated.absorb(snapshot: snapshot, toolName: toolName)
        try Task.checkCancellation()
        guard let focus else { return (updated, nil) }
        let output = snapshot.flatMap { compact(snapshot: $0, focus: focus, limit: defaultLimit) }
            ?? ActionResultText.truncate(json, limit: defaultLimit)
        return (updated, output)
    }

    private static func compact(snapshot: Snapshot, focus: Set<String>, limit: Int) -> String? {
        if let rows = snapshot.elements {
            return windowState(root: snapshot.root, rows: rows, focus: focus, limit: limit)
        }
        if let windows = snapshot.windows { return windowList(windows, focus: focus, limit: limit) }
        if let apps = snapshot.apps { return appList(apps, focus: focus, limit: limit) }
        return nil
    }

    private static let menuRoles: Set<String> = ["AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem"]
    private static let containerRoles: Set<String> = ["AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXToolbar", "AXList", "AXOutline", "AXTable", "AXRow", "AXCell", "AXColumn", "AXLayoutArea", "AXTabGroup"]
    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    private static let stopwords: Set<String> = ["the", "a", "an", "and", "then", "to", "in", "into", "on", "of", "for", "with", "my", "this", "that", "it", "please", "new", "create", "make", "open", "click", "press", "type", "app"]

    private struct Row {
        let index: Int
        let role: String
        let label: String
        let value: String?
        let enabled: Bool
        let menuPath: [String]
        let score: Int
    }

    private static func windowState(root: [String: Any], rows: [[String: Any]], focus: Set<String>, limit: Int) -> String {
        let byIndex = Dictionary(rows.compactMap { row in ActionJSON.integer(row["element_index"]).map { ($0, row) } },
                                 uniquingKeysWith: { first, _ in first })
        let terms = focusTerms(focus)
        var candidates: [Row] = []
        for row in rows {
            guard let index = ActionJSON.integer(row["element_index"]), let role = row["role"] as? String else { continue }
            let isMenu = menuRoles.contains(role)
            if isMenu && (role != "AXMenuItem" || terms.isEmpty || row["enabled"] as? Bool == false) { continue }
            let rawLabel = (row["label"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let value = (row["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isText = textRoles.contains(role)
            let label = isText && rawLabel.count > labelLimit && rawLabel == value ? "" : rawLabel
            guard !containerRoles.contains(role) || !label.isEmpty, !label.isEmpty || isText, !isInternalIdentifier(label) else { continue }
            let ancestors = terms.isEmpty ? [] : ancestorLabels(of: index, in: byIndex)
            let menuPath = isMenu ? ancestors : []
            let enabled = row["enabled"] as? Bool ?? true
            var score = terms.isEmpty ? 0 : terms.intersection(words(([label] + ancestors + [value ?? ""]).joined(separator: " "))).count * 10
            if isMenu {
                guard score > 0 else { continue }
                score -= 1
            } else if isText {
                score += 2
            } else if role == "AXButton" || role == "AXMenuButton" || role == "AXCheckBox" || role == "AXPopUpButton" || role == "AXTab" || role == "AXLink" {
                score += 3
            }
            if !enabled { score -= 5 }
            candidates.append(Row(index: index, role: role, label: label, value: value, enabled: enabled, menuPath: menuPath, score: score))
        }
        candidates.sort { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }

        let appName = root["app_name"] as? String
        var header = appName ?? "Window"
        if let title = root["window_title"] as? String, !title.isEmpty, title != appName { header += " — “\(clip(title, labelLimit))”" }
        var details: [String] = []
        if let snapshot = root["snapshot_id"] as? String { details.append("snapshot \(snapshot)") }
        details.append("\(rows.count) elements; use element_index or element_token")
        header += " (" + details.joined(separator: ", ") + ")"

        var lines = [header]
        var used = header.count
        var shown = 0
        for row in candidates {
            let line = render(row)
            guard used + line.count + 1 <= limit - 24 else { break }
            lines.append(line)
            used += line.count + 1
            shown += 1
        }
        if shown < candidates.count { lines.append("… \(candidates.count - shown) more elements not shown") }
        return lines.joined(separator: "\n")
    }

    private static func render(_ row: Row) -> String {
        var text = "[\(row.index)] \(row.role.replacingOccurrences(of: "AX", with: ""))"
        if !row.menuPath.isEmpty { text += " " + row.menuPath.joined(separator: " ▸ ") + " ▸" }
        if !row.label.isEmpty { text += " “\(clip(row.label, labelLimit))”" }
        if let value = row.value, !value.isEmpty, value != row.label {
            if row.role == "AXTextArea" || value.contains("\n") || value.count > valueLimit * 4 {
                text += " = (\(value.count) characters)"
            } else {
                text += " = “\(clip(value, valueLimit))”"
            }
        }
        if !row.enabled { text += " (disabled)" }
        return text
    }

    private static func ancestorLabels(of index: Int, in rows: [Int: [String: Any]]) -> [String] {
        var labels: [String] = []
        var current = index
        var visited = Set<Int>()
        while let parent = ActionJSON.integer(rows[current]?["parent_index"]), visited.insert(parent).inserted, let row = rows[parent] {
            if row["role"] as? String != "AXWindow", let label = row["label"] as? String, !label.isEmpty, !isInternalIdentifier(label) {
                labels.append(label)
            }
            current = parent
        }
        return labels.reversed()
    }

    private static let internalCell = try? NSRegularExpression(pattern: #"\A[A-Za-z]+[A-Z][A-Za-z]*Cell\b"#)

    static func isInternalIdentifier(_ label: String) -> Bool {
        if label.hasPrefix("_") || label.contains("[id=") || label.hasPrefix("<<") { return true }
        return label.contains("Cell") && internalCell?.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)) != nil
    }

    private static func windowList(_ windows: [[String: Any]], focus: Set<String>, limit: Int) -> String {
        let terms = focusTerms(focus)
        let ranked = windows.map { window in
            let score = terms.isEmpty ? 0 : terms.intersection(words("\(window["app_name"] ?? "") \(window["title"] ?? "")")).count
            return (row: window, onScreen: window["is_on_screen"] as? Bool == true, score: score, z: ActionJSON.integer(window["z_index"]) ?? -1)
        }.sorted { lhs, rhs in
            if lhs.onScreen != rhs.onScreen { return lhs.onScreen }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.z > rhs.z
        }.map(\.row)
        var lines = ["\(windows.count) windows (pid, window_id, app, title; on-screen first):"]
        var used = lines[0].count
        var shown = 0
        for window in ranked {
            let app = window["app_name"] as? String ?? "?"
            let title = (window["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var line = "pid \(ActionJSON.integer(window["pid"]) ?? 0) window \(ActionJSON.integer(window["window_id"]) ?? 0) \(app)"
            if !title.isEmpty, title != app { line += " “\(clip(title, labelLimit))”" }
            if window["is_on_screen"] as? Bool != true { line += " (off screen)" }
            guard used + line.count + 1 <= limit - 24 else { break }
            lines.append(line)
            used += line.count + 1
            shown += 1
        }
        if shown < windows.count { lines.append("… \(windows.count - shown) more windows not shown") }
        return lines.joined(separator: "\n")
    }

    private static func appList(_ apps: [[String: Any]], focus: Set<String>, limit: Int) -> String {
        let terms = focusTerms(focus)
        let ranked = apps.map { app in
            let name = "\(app["name"] ?? "")"
            return (row: app, name: name, score: terms.isEmpty ? 0 : terms.intersection(words(name)).count, running: app["running"] as? Bool == true)
        }.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.running != rhs.running { return lhs.running }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }.map(\.row)
        var lines = ["\(apps.count) apps (running first; use bundle_id with launch_app):"]
        var used = lines[0].count
        var shown = 0
        for app in ranked {
            var line = "\(app["name"] as? String ?? "?")"
            if let bundle = app["bundle_id"] as? String, !bundle.isEmpty { line += " \(bundle)" }
            if app["running"] as? Bool == true { line += " running pid \(ActionJSON.integer(app["pid"]) ?? 0)" }
            if app["active"] as? Bool == true { line += " (frontmost)" }
            guard used + line.count + 1 <= limit - 24 else { break }
            lines.append(line)
            used += line.count + 1
            shown += 1
        }
        if shown < apps.count { lines.append("… \(apps.count - shown) more apps not shown") }
        return lines.joined(separator: "\n")
    }

    static func focusTerms(_ focus: Set<String>) -> Set<String> {
        Set(focus.map { $0.lowercased() }).subtracting(stopwords).filter { $0.count >= 3 }
    }

    private static func words(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }
}
