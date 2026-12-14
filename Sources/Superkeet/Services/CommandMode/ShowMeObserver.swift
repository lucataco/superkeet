import AppKit

/// AX references stay on this actor. Only the matched labels and geometry reach the HUD.
actor ShowMeObserver: ShowMeObserving, ShowMePressing {
    private struct Reference {
        let element: AXUIElement
        let menuBarItem: AXUIElement?
        let role: String
    }

    private let pid: pid_t
    private let performPress: @Sendable (AXUIElement, pid_t, UInt64) throws -> Void
    private let reader: any ShowMeAXReading
    private let app: AXUIElement
    private var window: AXUIElement?
    private var references: [Int: Reference] = [:]
    private static let limit = 700
    private static let roles: Set<String> = [
        "AXButton", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXLink",
        "AXTextField", "AXTextArea", "AXComboBox", "AXSlider", "AXDisclosureTriangle", "AXSwitch",
        "AXTab", "AXIncrementor", "AXColorWell", "AXMenuItem", "AXMenuBarItem", "AXSearchField"
    ]
    private static let labels = ["AXTitle", "AXDescription", "AXHelp", "AXPlaceholderValue"]

    init(pid: pid_t, reader: any ShowMeAXReading = SystemShowMeAXReader(),
         performPress: @escaping @Sendable (AXUIElement, pid_t, UInt64) throws -> Void = ShowMeObserver.systemPress) {
        self.pid = pid
        self.performPress = performPress
        self.reader = reader
        app = AXUIElementCreateApplication(pid)
    }

    func capture() throws {
        try Task.checkCancellation()
        guard reader.trusted else { throw ShowMeError.permission }
        guard let focused = focusedWindow(), frame(focused) != nil else { throw ShowMeError.window }
        window = focused
    }

    func find(_ request: ShowMeRequest) throws -> [ShowMeControl] {
        let bounds = try currentBounds()
        guard let window else { throw ShowMeError.window }
        references.removeAll()
        var queue = [window]
        var index = 0
        var controls: [ShowMeControl] = []
        let deadline = ContinuousClock.now + .seconds(1.5)
        var truncated = false
        while index < queue.count {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ShowMeError.limit }
            let element = queue[index]
            index += 1
            let fields = reader.attributes(element, ["AXRole", "AXHidden", "AXSubrole"])
            guard let role = fields["AXRole"] as? String, fields["AXHidden"] as? Bool != true,
                  fields["AXSubrole"] as? String != "AXSecureTextField" else { continue }
            if Self.roles.contains(role), let rect = frame(element), rect.intersects(bounds),
               let title = label(element) {
                controls.append(ShowMeControl(id: index, label: title, role: role, frame: rect.intersection(bounds)))
                references[index] = Reference(element: element, menuBarItem: nil, role: role)
            }
            // Skip document text and never request AXValue, selected text or screenshots.
            if ["AXStaticText", "AXTextArea", "AXTextField", "AXImage"].contains(role) { continue }
            let capacity = Self.limit - queue.count
            let next = reader.children(element, limit: capacity + 1)
            if next.count > capacity { truncated = true }
            queue.append(contentsOf: next.prefix(capacity))
        }
        guard !truncated else { throw ShowMeError.limit }
        var matches = request.matches(in: controls)
        if matches.isEmpty {
            matches = try menuMatches(request, deadline: deadline)
        }
        let kept = Set(matches.map(\.id))
        references = references.filter { kept.contains($0.key) }
        return matches
    }

    /// An app can expose its closed File menu through AX. Point at the menu heading and
    /// show the path in the card without opening the menu or pressing the command.
    private func menuMatches(_ request: ShowMeRequest, deadline: ContinuousClock.Instant) throws -> [ShowMeControl] {
        guard let menuBar = elementAttribute(app, "AXMenuBar") else { return [] }
        var candidates: [ShowMeControl] = []
        var index = Self.limit + 1
        for heading in reader.children(menuBar, limit: 24) {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw ShowMeError.limit }
            guard let name = label(heading), let rect = frame(heading) else { continue }
            candidates.append(ShowMeControl(id: index, label: name, role: "AXMenuBarItem", frame: rect))
            references[index] = Reference(element: heading, menuBarItem: heading, role: "AXMenuBarItem")
            index += 1
            guard let menu = reader.children(heading, limit: 1).first else { continue }
            for item in reader.children(menu, limit: 100) {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw ShowMeError.limit }
                guard let title = reader.attribute(item, "AXTitle") as? String, !title.isEmpty else { continue }
                candidates.append(ShowMeControl(id: index, label: title, role: "AXMenuItem", frame: rect, menu: name))
                references[index] = Reference(element: item, menuBarItem: heading, role: "AXMenuItem")
                index += 1
            }
        }
        return request.matches(in: candidates)
    }

    func refresh(_ controls: [ShowMeControl]) throws -> [ShowMeControl] {
        let bounds = try currentBounds()
        return try controls.map { control in
            try Task.checkCancellation()
            guard let ref = references[control.id] else { throw ShowMeError.changed }
            let values = reader.attributes(ref.element, ["AXRole", "AXEnabled", "AXHidden", "AXWindow"] + Self.labels)
            guard values["AXRole"] as? String == ref.role, values["AXHidden"] as? Bool != true,
                  label(values) == control.label, let rect = frame(ref.menuBarItem ?? ref.element) else { throw ShowMeError.changed }
            var current = control
            if ref.menuBarItem == nil {
                guard let window, let owner = values["AXWindow"], CFEqual(owner as CFTypeRef, window),
                      rect.intersects(bounds) else { throw ShowMeError.changed }
                current.frame = rect.intersection(bounds)
            } else {
                current.frame = rect
            }
            current.enabled = values["AXEnabled"] as? Bool ?? true
            return current
        }
    }

    /// Keep the original AX reference through approval. Never click coordinates, a
    /// substitute result or a closed menu command represented by its heading.
    func press(_ control: ShowMeControl, revision: UInt64) throws {
        try Task.checkCancellation()
        guard reader.trusted else { throw ShowMeError.permission }
        guard control.canRequestPress, let ref = references[control.id], ref.role == control.role,
              ref.menuBarItem == nil, try refresh([control]) == [control],
              reader.attribute(ref.element, "AXEnabled") as? Bool == true,
              reader.attribute(ref.element, "AXSubrole") as? String != "AXSecureTextField" else { throw ShowMeError.changed }
        _ = try currentBounds()
        try Task.checkCancellation()
        guard revision == UserInputActivity.shared.actionRevision else { throw ShowMeError.changed }
        references.removeAll()
        try performPress(ref.element, pid, revision)
    }

    private static func systemPress(_ element: AXUIElement, pid: pid_t, revision: UInt64) throws {
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              UserInputActivity.shared.actionRevision == revision else { throw ShowMeError.changed }
        try Task.checkCancellation()
        switch AXUIElementPerformAction(element, kAXPressAction as CFString) {
        case .success: return
        case .actionUnsupported: throw ShowMeError.unsupported
        default: throw ShowMeError.unconfirmed
        }
    }

    private func currentBounds() throws -> CGRect {
        try Task.checkCancellation()
        guard let window, let focused = focusedWindow(), CFEqual(window, focused),
              reader.attribute(window, "AXMinimized") as? Bool != true, let bounds = frame(window) else { throw ShowMeError.changed }
        return bounds
    }

    private func focusedWindow() -> AXUIElement? { elementAttribute(app, "AXFocusedWindow") }

    private func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = reader.attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func label(_ element: AXUIElement) -> String? { label(reader.attributes(element, Self.labels)) }

    private func label(_ fields: [String: Any]) -> String? {
        for key in Self.labels {
            if let text = fields[key] as? String, !text.isEmpty, text.count <= 180 { return text }
        }
        return nil
    }

    private func frame(_ element: AXUIElement) -> CGRect? {
        let values = reader.attributes(element, ["AXPosition", "AXSize"])
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = values["AXPosition"] as AnyObject?, let dimensions = values["AXSize"] as AnyObject?,
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(position, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(dimensions, to: AXValue.self), .cgSize, &size) else { return nil }
        let rect = CGRect(origin: origin, size: size)
        return rect.isUsableControlFrame ? rect : nil
    }
}

/// Synchronous reads are confined to the observer actor, including all AX references.
protocol ShowMeAXReading: Sendable {
    var trusted: Bool { get }
    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef?
    func attributes(_ element: AXUIElement, _ keys: [String]) -> [String: Any]
    func children(_ element: AXUIElement, limit: Int) -> [AXUIElement]
}

private struct SystemShowMeAXReader: ShowMeAXReading {
    var trusted: Bool { AXIsProcessTrusted() }

    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.08)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    func attributes(_ element: AXUIElement, _ keys: [String]) -> [String: Any] {
        var values: CFArray?
        AXUIElementSetMessagingTimeout(element, 0.08)
        guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &values) == .success,
              let array = values as? [Any], array.count == keys.count else { return [:] }
        return Dictionary(uniqueKeysWithValues: zip(keys, array))
    }

    func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        AXUIElementSetMessagingTimeout(element, 0.08)
        var result: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit, &result) == .success,
              let children = result as? [AXUIElement] else { return [] }
        return children
    }
}
