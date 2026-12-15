import AppKit
import SwiftUI
import XCTest
@testable import Superkeet

private func control(_ id: Int, _ text: String = "Export", x: CGFloat = 20) -> ShowMeControl {
    ShowMeControl(id: id, label: text, role: "AXButton", frame: CGRect(x: x, y: 42, width: 90, height: 24))
}

final class ShowMeRequestTests: XCTestCase {
    func testLocationQuestionsAndTypedLabels() {
        for words in ["Show me where to export.", "Show me, where to export?", "Hey, could you show me the Export button, please?",
                      "Hello, can you show me where to export?", "Where is the export button?", "Where can I find Export?", "Point to Export", "Highlight the Export button",
                      "Where’s Export?", "How do I export?"] {
            XCTAssertEqual(ShowMeRequest.spoken(words, installed: { _ in true })?.query, "export", words)
        }
        XCTAssertFalse(ShowMeRequest.defersEarlyActions("How can you open up the photo booth?"))
        XCTAssertTrue(ShowMeRequest.defersEarlyActions("How can I export?"))
        XCTAssertEqual(ShowMeRequest(typed: "Export").query, "export")
        XCTAssertEqual(ShowMeRequest(typed: "open Safari").query, "open safari")
        XCTAssertNil(ShowMeRequest.spoken("Show me my calendar.", installed: { $0 == "my calendar" }))
        for text in ["Type “show me where to export”", "Highlight everything", "Open Notes", "Search for export"] {
            XCTAssertNil(ShowMeRequest.spoken(text, installed: { _ in false }), text)
        }
    }

    func testEarlyRoutesNeverActOnALocationQuestionEvenWithAMisleadingAppMatch() {
        let installed = URL(fileURLWithPath: "/fixture/Export.app")
        var launch = SpeculativeIntentDetector(environment: .init(resolveApp: { _ in installed }, installedNames: { ["Export"] }, isRunning: { _ in true }))
        var steps = SpeculativeStepDetector(environment: .init(resolveApp: { _ in installed }, isRunning: { _ in true }, allows: { _ in true }))
        let words = ["Show me Export", "Show me where to export", "Show me where to export and open Safari"]
        for (index, text) in words.enumerated() {
            let partial = PartialTranscript(text: text, isFinal: index == words.count - 1, sequence: index + 1)
            XCTAssertNil(launch.observe(partial))
            XCTAssertTrue(steps.observe(partial, launchedApp: nil).isEmpty)
            XCTAssertNil(steps.trailingDeadline)
        }
    }

    func testOnlyVisibleWholeWordsMatchAndExactLabelsWin() {
        let request = ShowMeRequest(typed: "Export")
        var invisible = control(1)
        invisible.frame = .zero
        let partial = control(2, "Export as PDF…")
        let left = control(3, "Éxport…")
        var right = control(4, "EXPORT", x: 250)
        right.enabled = false
        let others = [invisible, partial, control(5, "Exporter")]
        XCTAssertEqual(request.matches(in: others), [partial])
        XCTAssertEqual(request.matches(in: others + [right, left]), [left, right])
        XCTAssertEqual(right.title, "EXPORT (disabled)")
        XCTAssertTrue(ShowMeRequest(typed: "Export PDF").matches(in: others).isEmpty)
    }

    func testGlobalCoordinatesUsePrimaryDisplayOnScreensToTheLeftAndAbove() {
        let frame = CGRect(x: -850, y: -260, width: 90, height: 30)
        XCTAssertEqual(frame.appKitFrame(primaryTop: 900), CGRect(x: -850, y: 1130, width: 90, height: 30))
        XCTAssertEqual(CGRect(x: 31, y: 1150, width: 80, height: 50).appKitFrame(primaryTop: 900).minY, -300)
    }
}

private actor GuideFixture: ShowMeObserving {
    private var controls: [ShowMeControl]
    private var invalidated = false
    private let denied: Bool
    private let delay: Duration
    private(set) var requests: [String] = []
    private(set) var captures = 0

    init(_ controls: [ShowMeControl], denied: Bool = false, delay: Duration = .zero) {
        self.controls = controls
        self.denied = denied
        self.delay = delay
    }

    func capture() throws {
        captures += 1
        if denied { throw ShowMeError.permission }
    }

    func find(_ request: ShowMeRequest) async throws -> [ShowMeControl] {
        requests.append(request.query)
        try? await Task.sleep(for: delay)
        return request.matches(in: controls)
    }

    func refresh(_ matches: [ShowMeControl]) throws -> [ShowMeControl] {
        if invalidated { throw ShowMeError.changed }
        return matches.compactMap { match in controls.first { $0.id == match.id } }
    }

    func move() { controls[0].frame.origin.x += 120 }
    func changeWindow() { invalidated = true }
}

@MainActor
final class ShowMeControllerTests: XCTestCase {
    private func makeGuide(_ fixture: GuideFixture, lifetime: Duration = .seconds(10)) -> ShowMeController {
        ShowMeController(frontmost: { 154321 }, makeObserver: { _ in fixture }, interval: .milliseconds(5), lifetime: lifetime)
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testSpokenGuideSkipsPlanningWebSearchAndAllActionsEvenWhenNothingMatches() async throws {
        for text in ["Show me where to export", "Show me where to export and open Safari", "Show me the example.com button"] {
            let fixture = GuideFixture([control(1)])
            let guide = makeGuide(fixture)
            let router = AgentSessionControllerTests.FakeRouter(specs: [])
            let agent = AgentSessionController(router: router, plannerFactory: { XCTFail("No planner"); return nil },
                                               intentRouterFactory: { XCTFail("No model"); return nil },
                                               resolveApp: { _ in URL(fileURLWithPath: "/fixture/Safari.app") }, guidance: guide)
            agent.handleCommand(text)
            try await wait { !guide.state.controls.isEmpty || self.isMessage(guide) }
            if text == "Show me where to export" { XCTAssertEqual(guide.state, .showing([control(1)])) }
            XCTAssertTrue(router.executed.isEmpty)
            XCTAssertTrue(router.plans.isEmpty)
            XCTAssertEqual(router.prepareCount, 0)
            XCTAssertTrue(agent.checklist.lines.isEmpty)
            agent.cancel()
            XCTAssertEqual(guide.state, .idle)
        }
    }

    func testTypedQuestionUsesCapturedWindowAndSelectionTracksTheSameControl() async throws {
        let fixture = GuideFixture([control(1), control(2, x: 240)])
        let guide = makeGuide(fixture)
        defer { guide.dismiss() }
        guide.begin()
        try await wait { guide.state == .entry }
        guide.submit("Show me where to export")
        try await wait { guide.state.controls.count == 2 }
        let captures = await fixture.captures
        XCTAssertEqual(captures, 1)
        guide.choose(1, generation: UUID())
        XCTAssertEqual(guide.state.controls.count, 2)
        guide.choose(1, generation: guide.generation)
        try await wait { guide.state.controls.map(\.id) == [1] }
        await fixture.move()
        try await wait { guide.state.controls.first?.frame.origin.x == 140 }
        await fixture.changeWindow()
        try await wait { self.isMessage(guide) }
        XCTAssertTrue(guide.state.controls.isEmpty)
    }

    func testFocusSwitchAndLateResultsAreDiscarded() async throws {
        let fixture = GuideFixture([control(1)], delay: .milliseconds(100))
        var pid: pid_t = 154321
        let guide = ShowMeController(frontmost: { pid }, makeObserver: { _ in fixture }, interval: .milliseconds(5))
        guide.begin(ShowMeRequest(typed: "Export"), expectedPID: pid)
        try await wait { guide.state == .searching }
        pid += 1
        try await wait { guide.state == .idle }
        guide.begin(ShowMeRequest(typed: "Export"))
        try await wait { guide.state == .searching }
        guide.dismiss()
        try await Task.sleep(for: .milliseconds(125))
        XCTAssertEqual(guide.state, .idle)
    }

    func testPermissionDenialAndTargetMismatchFailClosed() async throws {
        let fixture = GuideFixture([], denied: true)
        let guide = makeGuide(fixture)
        defer { guide.dismiss() }
        guide.begin(ShowMeRequest(typed: "Export"), expectedPID: 154322)
        XCTAssertEqual(guide.state, .message(ShowMeError.window.localizedDescription))
        guide.begin(ShowMeRequest(typed: "Export"))
        try await wait { self.isMessage(guide) }
        XCTAssertEqual(guide.state, .message(ShowMeError.permission.localizedDescription))
        let requests = await fixture.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testHighlightsExpireAndOnlyTheTextFieldWantsKeyboard() async throws {
        let guide = makeGuide(GuideFixture([control(1)]), lifetime: .milliseconds(75))
        guide.begin(ShowMeRequest(typed: "Export"))
        try await wait { guide.state.controls.count == 1 }
        var hud = ActionHUDWindowController.Visibility(guidance: guide.state)
        XCTAssertTrue(hud.isShown)
        XCTAssertFalse(hud.wantsKeyboard)
        XCTAssertNil(hud.autoHideAction)
        hud.guidance = .entry
        XCTAssertTrue(hud.wantsKeyboard)
        try await wait { guide.state == .idle }
    }

    func testRenderGuidanceAndInspectOverlayWithoutShowingAWindow() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SUPERKEET_RENDER_HUD"] == "1", "Opt in to HUD rendering")
        _ = NSApplication.shared
        let panel = ShowMeOverlay.makePanel()
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.isVisible)
        let guide = makeGuide(GuideFixture([control(1), control(2, x: 240)]))
        defer { guide.dismiss() }
        guide.begin(ShowMeRequest(typed: "Export"))
        try await wait { guide.state.controls.count == 2 }
        let selected = makeGuide(GuideFixture([control(1), control(2, x: 240)]))
        defer { selected.dismiss() }
        selected.begin(ShowMeRequest(typed: "Export"))
        try await wait { selected.state.controls.count == 2 }
        selected.choose(2, generation: selected.generation)
        try await wait { selected.state.controls.count == 1 }
        let entry = makeGuide(GuideFixture([]))
        defer { entry.dismiss() }
        entry.begin()
        try await wait { entry.state == .entry }
        let frame = VStack(spacing: 18) {
            ActionHUDCard(header: .init(icon: .idle, title: "Show Me", subtitle: "Fixture", button: "Dismiss"), content: {
                ShowMeView(guide: entry, reply: { _, _ in })
            })
            ActionHUDCard(header: .init(icon: .idle, title: "Which one?", subtitle: "Fixture", button: "Dismiss"), content: {
                ShowMeView(guide: guide, reply: { _, _ in })
            })
            ActionHUDCard(header: .init(icon: .idle, title: "Show Me", subtitle: "Fixture", button: "Dismiss"), content: {
                ShowMeView(guide: selected, reply: { _, _ in })
            })
            HStack(spacing: 32) {
                ForEach([1, 2], id: \.self) { index in
                    Text("Export").frame(width: 90, height: 24).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                        .padding(18)
                        .overlay(ShowMeRing(number: index, enabled: true))
                }
            }
        }.padding(24).background(Color(white: 0.15)).environment(\.colorScheme, .dark)
        // Render AppKit-backed text fields and the segmented picker as well as SwiftUI.
        let host = NSHostingView(rootView: frame)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        let window = NSPanel(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/hud-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("show-me.png"))
    }

    private func isMessage(_ guide: ShowMeController) -> Bool {
        if case .message = guide.state { return true }
        return false
    }
}

/// The synthetic PIDs are handles only. The reader never makes a request to a running app.
private struct WindowTree: ShowMeAXReading {
    let trusted = true
    let selectedWindow = OSAllocatedUnfairLockBox<pid_t>(2)
    let offset = OSAllocatedUnfairLockBox<CGFloat>(0)
    let reads = OSAllocatedUnfairLockBox<Set<String>>([])

    private func id(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        attributes(element, [name])[name] as AnyObject?
    }

    func attributes(_ element: AXUIElement, _ keys: [String]) -> [String: Any] {
        reads.mutate { $0.formUnion(keys) }
        let node = id(element)
        let names: [pid_t: String] = [3: "Export", 4: "Export", 5: "Export", 6: "Export", 8: "File", 10: "Save As…"]
        let roles: [pid_t: String] = [2: "AXWindow", 3: "AXButton", 4: "AXButton", 5: "AXTextField", 6: "AXStaticText",
                                      8: "AXMenuBarItem", 10: "AXMenuItem"]
        var origin = CGPoint(x: node == 8 ? 50 : offset.value + 20, y: node == 8 ? 0 : 40)
        var size = node == 2 ? CGSize(width: 450, height: 250) : CGSize(width: 80, height: 22)
        var fields: [String: Any] = ["AXFocusedWindow": AXUIElementCreateApplication(selectedWindow.value),
                                     "AXWindow": AXUIElementCreateApplication(2), "AXHidden": node == 4,
                                     "AXEnabled": node != 10, "AXMenuBar": AXUIElementCreateApplication(7)]
        fields["AXPosition"] = AXValueCreate(.cgPoint, &origin)
        fields["AXSize"] = AXValueCreate(.cgSize, &size)
        fields["AXTitle"] = names[node]
        fields["AXRole"] = roles[node]
        if node == 5 { fields["AXSubrole"] = "AXSecureTextField" }
        return fields.filter { keys.contains($0.key) }
    }

    func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
        let tree: [pid_t: [pid_t]] = [2: [3, 4, 5, 6], 7: [8], 8: [9], 9: [10]]
        return (tree[id(element)] ?? []).prefix(limit).map(AXUIElementCreateApplication)
    }
}

@MainActor
final class ShowMeObserverTests: XCTestCase {
    func testNativeTraversalExcludesHiddenSecureAndTextNodesAndRejectsChangedWindow() async throws {
        let tree = WindowTree()
        let observer = ShowMeObserver(pid: 1, reader: tree)
        try await observer.capture()
        let controls = try await observer.find(ShowMeRequest(typed: "Export"))
        XCTAssertEqual(controls.map(\.role), ["AXButton"])
        tree.offset.mutate { $0 = 360 }
        let moved = try await observer.refresh(controls)
        XCTAssertEqual(moved.first?.frame.minX, 380)
        XCTAssertTrue(tree.reads.value.isDisjoint(with: ["AXValue", "AXSelectedText", "AXDocument"]))
        tree.selectedWindow.mutate { $0 = 50 }
        do {
            _ = try await observer.refresh(controls)
            XCTFail("A different focused window cannot inherit the highlight")
        } catch ShowMeError.changed { }
    }

    func testNativePressRechecksTheOriginalElementAndNeverRetries() async throws {
        let tree = WindowTree()
        let calls = OSAllocatedUnfairLockBox<[pid_t]>([])
        let observer = ShowMeObserver(pid: 1, reader: tree, dispatch: { element, _, _, _ in
            var id: pid_t = 0
            AXUIElementGetPid(element, &id)
            calls.mutate { $0.append(id) }
        })
        try await observer.capture()
        let matches = try await observer.find(ShowMeRequest(typed: "Export"))
        let original = try XCTUnwrap(matches.first)
        let revision = UserInputActivity.shared.actionRevision
        tree.offset.mutate { $0 = 30 }
        do {
            try await observer.perform(.press, on: original, revision: revision)
            XCTFail("Moved control was pressed")
        } catch ShowMeError.changed { }
        let current = try await observer.refresh(matches)
        let target = try XCTUnwrap(current.first)
        try await observer.perform(.press, on: target, revision: revision)
        do {
            try await observer.perform(.press, on: target, revision: revision)
            XCTFail("Consumed control was pressed again")
        } catch ShowMeError.changed { }
        XCTAssertEqual(calls.value, [3])
    }

    func testClosedMenuResultPointsAtHeadingAndMarksDisabledCommand() async throws {
        let observer = ShowMeObserver(pid: 1, reader: WindowTree())
        try await observer.capture()
        let matches = try await observer.find(ShowMeRequest(typed: "Save As"))
        let current = try await observer.refresh(matches)
        XCTAssertEqual(current.map(\.title), ["File › Save As… (disabled)"])
        XCTAssertEqual(current.first?.frame.origin, CGPoint(x: 50, y: 0))
    }
}
