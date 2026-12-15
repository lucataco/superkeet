import AppKit
import CryptoKit

/// AX references stay on this actor. Only the matched labels and geometry reach the HUD.
actor ShowMeObserver: ShowMeObserving, WindowActing, WindowTextFinding {
    private struct Reference {
        let element: AXUIElement
        let menuBarItem: AXUIElement?
        let role: String
    }

    enum Mutation: Equatable, Sendable {
        case press, focus
        case replace(String)
        case scroll(Double)
    }

    typealias Dispatch = @Sendable (AXUIElement, Mutation, pid_t, UInt64) throws -> Void
    private let pid: pid_t
    private let dispatch: Dispatch
    private var baselineID: Int?
    private var operation: WindowAction?
    private var fieldFingerprint: SHA256.Digest?
    private var scrollbar: (element: AXUIElement, position: Double)?
    private var visualSnapshot: (bounds: CGRect, revision: UInt64)?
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
         dispatch: @escaping Dispatch = ShowMeObserver.systemDispatch) {
        self.pid = pid
        self.dispatch = dispatch
        self.reader = reader
        app = AXUIElementCreateApplication(pid)
    }

    func capture() throws {
        try Task.checkCancellation()
        guard reader.trusted else { throw ShowMeError.permission }
        guard let focused = focusedWindow(), frame(focused) != nil else { throw ShowMeError.window }
        window = focused
    }

    func findText(_ request: ShowMeRequest) async throws -> [ShowMeControl] {
        let bounds = try currentBounds()
        let revision = UserInputActivity.shared.actionRevision
        let matches = try await WindowTextFinder.find(request, pid: pid, bounds: bounds)
        guard try currentBounds() == bounds, revision == UserInputActivity.shared.actionRevision else { throw ShowMeError.changed }
        visualSnapshot = (bounds, revision)
        references.removeAll()
        return matches
    }

    func find(_ request: ShowMeRequest) throws -> [ShowMeControl] {
        let bounds = try currentBounds()
        guard let window else { throw ShowMeError.window }
        references.removeAll()
        baselineID = nil
        operation = request.action
        fieldFingerprint = nil
        scrollbar = nil
        visualSnapshot = nil
        if operation?.isMenu == true { return try menuMatches(request, deadline: .now + .seconds(1.5)) }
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
            if eligible(role), let rect = frame(element), rect.intersects(bounds),
               let title = controlLabel(role, fields: reader.attributes(element, Self.labels)),
               role != "AXScrollArea" || elementAttribute(element, "AXVerticalScrollBar") != nil {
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
        if matches.isEmpty, operation == nil {
            matches = try menuMatches(request, deadline: deadline)
        }
        let kept = Set(matches.map(\.id))
        references = references.filter { kept.contains($0.key) }
        return matches
    }

    private func eligible(_ role: String) -> Bool {
        switch operation {
        case .scroll: return role == "AXScrollArea"
        case .focus, .fill: return ["AXTextField", "AXSearchField", "AXTextArea"].contains(role)
        case .press: return ["AXButton", "AXPopUpButton", "AXMenuButton"].contains(role)
        default: return Self.roles.contains(role)
        }
    }

    private func controlLabel(_ role: String, fields: [String: Any]) -> String? {
        if let title = label(fields) { return title }
        if role == "AXScrollArea" { return "Scroll area" }
        if role == "AXTextArea", operation != nil { return "Document" }
        return nil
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
            if case .choose(let menu) = operation, name.localizedCaseInsensitiveCompare(menu) != .orderedSame { continue }
            candidates.append(ShowMeControl(id: index, label: name, role: "AXMenuBarItem", frame: rect))
            references[index] = Reference(element: heading, menuBarItem: heading, role: "AXMenuBarItem")
            index += 1
            if operation == .openMenu { continue }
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
        guard reader.trusted else { throw ShowMeError.permission }
        let bounds = try currentBounds()
        if let visualSnapshot {
            guard visualSnapshot.bounds == bounds, visualSnapshot.revision == UserInputActivity.shared.actionRevision,
                  controls.allSatisfy(\.isVisualHint) else { throw ShowMeError.changed }
            return controls
        }
        return try controls.map { control in
            try Task.checkCancellation()
            guard let ref = references[control.id] else { throw ShowMeError.changed }
            let values = reader.attributes(ref.element, ["AXRole", "AXEnabled", "AXHidden", "AXWindow", "AXSubrole"] + Self.labels)
            guard values["AXRole"] as? String == ref.role, values["AXHidden"] as? Bool != true,
                  values["AXSubrole"] as? String != "AXSecureTextField",
                  controlLabel(ref.role, fields: values) == control.label,
                  let rect = frame(ref.menuBarItem ?? ref.element) else { throw ShowMeError.changed }
            var current = control
            if ref.menuBarItem == nil {
                guard let window, let owner = values["AXWindow"], CFEqual(owner as CFTypeRef, window),
                      rect.intersects(bounds) else { throw ShowMeError.changed }
                current.frame = rect.intersection(bounds)
            } else {
                current.frame = rect
            }
            current.enabled = values["AXEnabled"] as? Bool ?? true
            if controls.count == 1, current.enabled {
                if baselineID != control.id {
                    fieldFingerprint = nil
                    scrollbar = nil
                    baselineID = control.id
                }
                // Fingerprint a selected field once. Read it again only at dispatch.
                if fieldFingerprint == nil { try checkBaseline(ref) }
            }
            return current
        }
    }

    private func checkBaseline(_ ref: Reference) throws {
        switch operation {
        case .fill:
            guard let current = reader.attribute(ref.element, "AXValue") as? String else { throw ShowMeError.unsupported }
            let digest = SHA256.hash(data: Data(current.utf8))
            if let fieldFingerprint, fieldFingerprint != digest { throw ShowMeError.changed }
            fieldFingerprint = digest
        case .scroll:
            guard let bar = elementAttribute(ref.element, "AXVerticalScrollBar"),
                  reader.attribute(bar, "AXRole") as? String == "AXScrollBar",
                  let position = reader.attribute(bar, "AXValue") as? Double, (0...1).contains(position) else {
                throw ShowMeError.unsupported
            }
            if let scrollbar, !CFEqual(bar, scrollbar.element) || scrollbar.position != position { throw ShowMeError.changed }
            scrollbar = (bar, position)
        default: break
        }
    }

    private func validateMenu(_ control: ShowMeControl, _ ref: Reference) throws {
        guard let heading = ref.menuBarItem, let bar = elementAttribute(app, "AXMenuBar"),
              reader.children(bar, limit: 24).contains(where: { CFEqual($0, heading) }),
              label(heading) == (control.menu ?? control.label),
              reader.attribute(heading, "AXEnabled") as? Bool == true else { throw ShowMeError.changed }
        if control.menu != nil {
            guard let menu = reader.children(heading, limit: 1).first,
                  reader.children(menu, limit: 100).contains(where: { CFEqual($0, ref.element) }) else { throw ShowMeError.changed }
        }
    }

    /// Revalidate the exact AX reference and its prior state, then consume it before dispatch.
    func perform(_ action: WindowAction, on control: ShowMeControl, revision: UInt64) async throws {
        try Task.checkCancellation()
        guard reader.trusted else { throw ShowMeError.permission }
        guard !control.isVisualHint, control.enabled, action.accepts(control),
              (operation ?? .press) == action, let ref = references[control.id], ref.role == control.role,
              try refresh([control]) == [control] else { throw ShowMeError.changed }
        // Scroll areas are containers. The writable target is their vertical bar.
        if ref.role != "AXScrollArea", reader.attribute(ref.element, "AXEnabled") as? Bool != true {
            throw ShowMeError.changed
        }
        let mutation: Mutation
        var target = ref.element
        switch action {
        case .choose, .openMenu:
            try validateMenu(control, ref)
            mutation = .press
        case .press:
            guard ref.menuBarItem == nil else { throw ShowMeError.changed }
            mutation = .press
        case .focus: mutation = .focus
        case .fill(let value):
            guard WindowAction.validValue(value) else { throw ShowMeError.invalidValue }
            try checkBaseline(ref)
            mutation = .replace(value)
        case .scroll(let direction):
            guard let scrollbar, reader.attribute(scrollbar.element, "AXEnabled") as? Bool != false else {
                throw ShowMeError.changed
            }
            let next = direction.destination(from: scrollbar.position)
            guard next != scrollbar.position else { throw ShowMeError.boundary }
            mutation = .scroll(next)
            target = scrollbar.element
        }
        _ = try currentBounds()
        try Task.checkCancellation()
        guard revision == UserInputActivity.shared.actionRevision else { throw ShowMeError.changed }
        references.removeAll()
        try dispatch(target, mutation, pid, revision)
        guard mutation != .press else { return }
        let deadline = ContinuousClock.now + .milliseconds(500)
        repeat {
            try Task.checkCancellation()
            guard revision == UserInputActivity.shared.actionRevision, reader.trusted,
                  (try? currentBounds()) != nil, let window, let owner = elementAttribute(ref.element, "AXWindow"),
                  CFEqual(window, owner), reader.attribute(ref.element, "AXRole") as? String == ref.role,
                  reader.attribute(ref.element, "AXSubrole") as? String != "AXSecureTextField" else {
                throw ShowMeError.unconfirmed
            }
            if case .scroll = mutation {
                guard let current = elementAttribute(ref.element, "AXVerticalScrollBar"), CFEqual(current, target) else {
                    throw ShowMeError.unconfirmed
                }
            }
            if verified(mutation, target: target) { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw ShowMeError.unconfirmed
    }

    private func verified(_ mutation: Mutation, target: AXUIElement) -> Bool {
        switch mutation {
        case .focus: return reader.attribute(target, "AXFocused") as? Bool == true
        case .replace(let value): return reader.attribute(target, "AXValue") as? String == value
        case .scroll(let next):
            guard let current = reader.attribute(target, "AXValue") as? Double, let scrollbar else { return false }
            return current != scrollbar.position && abs(current - next) < 0.01
        case .press: return false
        }
    }

    private static func systemDispatch(_ element: AXUIElement, _ mutation: Mutation, pid: pid_t, revision: UInt64) throws {
        let change: (String, CFTypeRef)?
        switch mutation {
        case .press: change = nil
        case .focus: change = ("AXFocused", kCFBooleanTrue)
        case .replace(let value): change = ("AXValue", value as CFString)
        case .scroll(let value): change = ("AXValue", NSNumber(value: value))
        }
        if let change {
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, change.0 as CFString, &writable) == .success, writable.boolValue else {
                throw ShowMeError.unsupported
            }
        }
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              UserInputActivity.shared.actionRevision == revision else { throw ShowMeError.changed }
        try Task.checkCancellation()
        let result: AXError
        if let change {
            result = AXUIElementSetAttributeValue(element, change.0 as CFString, change.1)
        } else {
            result = AXUIElementPerformAction(element, kAXPressAction as CFString)
        }
        switch result {
        case .success: return
        case .actionUnsupported, .attributeUnsupported: throw ShowMeError.unsupported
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
