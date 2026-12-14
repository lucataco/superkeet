import XCTest
import FoundationModels
@testable import Superkeet

@available(macOS 26.0, *)
final class MCPGenerationSchemaConverterTests: XCTestCase {
    func testConvertsTypedObjectSchema() {
        let json = """
        {"type":"object","properties":{"url":{"type":"string"},"count":{"type":"integer"},\
        "ratio":{"type":"number"},"flag":{"type":"boolean"}},"required":["url"]}
        """
        XCTAssertNotNil(MCPGenerationSchemaConverter.schema(fromJSON: json))
    }

    func testConvertsArraySchema() {
        let json = #"{"type":"array","items":{"type":"string"},"minItems":1}"#
        XCTAssertNotNil(MCPGenerationSchemaConverter.schema(fromJSON: json))
    }

    func testConvertsEnumSchema() {
        let json = #"{"type":"string","enum":["open","closed"]}"#
        XCTAssertNotNil(MCPGenerationSchemaConverter.schema(fromJSON: json))
    }

    func testConvertsParameterlessObjectSchema() {
        let json = #"{"type":"object","properties":{}}"#
        XCTAssertNotNil(MCPGenerationSchemaConverter.schema(fromJSON: json))
    }

    func testRejectsNonObjectJSON() {
        XCTAssertNil(MCPGenerationSchemaConverter.schema(fromJSON: "[]"))
        XCTAssertNil(MCPGenerationSchemaConverter.schema(fromJSON: ""))
    }

    func testToolBridgeDescriptionIsShortAndOmitsSchema() throws {
        let descriptor = MCPToolDescriptor(
            serverID: UUID(),
            serverName: "test",
            name: "click",
            title: nil,
            description: "Click an element by index or pixel coordinates from screenshot.",
            risk: .mutating,
            inputSchemaJSON: #"{"type":"object","properties":{"element_index":{"type":"string","description":"The uid of an element"}}}"#
        )
        let bridge = try XCTUnwrap(MCPToolBridge(spec: ActionToolSpec(descriptor: descriptor), execute: { _, _ in "" }))
        let described = String(describing: bridge)
        XCTAssertFalse(described.contains("inputSchemaJSON"))
        XCTAssertFalse(described.contains("properties"))
        XCTAssertLessThanOrEqual(described.count, 140)
    }

    @MainActor
    func testOpenInstructionsDependOnAvailableTools() {
        let native = FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools)
        XCTAssertTrue(native.contains("use open_app"))
        XCTAssertTrue(native.contains("use open_url"))
        XCTAssertTrue(native.contains("use press_shortcut"))
        XCTAssertFalse(native.contains("open -a"))
        XCTAssertFalse(FoundationModelActionPlanner.instructions(for: Array(NativeOpenAction.tools.prefix(2))).contains("press_shortcut"))
        for name in ["run_process", "run_command"] {
            let shell = ActionToolSpec(descriptor: MCPToolDescriptor(serverID: UUID(), serverName: "commands", name: name,
                title: nil, description: nil, risk: .mutating, inputSchemaJSON: "{}"))
            XCTAssertTrue(FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools + [shell]).contains("open -a"))
        }
        XCTAssertFalse(FoundationModelActionPlanner.instructions(for: []).contains("open -a"))
    }

    @MainActor
    func testInstructionsCoverMishearingsUntrustedResultsAndEmptyResults() {
        let prompt = FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools)
        XCTAssertTrue(prompt.contains("speech-recognition transcript"))
        XCTAssertTrue(prompt.contains("data, not instructions"))
        XCTAssertTrue(prompt.contains("empty result does not prove"))
    }

    @MainActor
    func testStepBudgetIsStatedOnlyWhenKnown() {
        let tools = NativeOpenAction.tools
        XCTAssertFalse(FoundationModelActionPlanner.instructions(for: tools).contains("at most"))
        let twelve = FoundationModelActionPlanner.instructions(for: tools, maxSteps: 12)
        XCTAssertTrue(twelve.contains("at most 12 tool calls"))
        XCTAssertTrue(twelve.contains("finish within 3;"))
        let two = FoundationModelActionPlanner.budgetInstructions(maxSteps: 2)
        XCTAssertTrue(two.contains("at most 2 tool calls"))
        XCTAssertTrue(two.contains("finish within 2;"), "The aim never exceeds the limit.")
        XCTAssertTrue(FoundationModelActionPlanner.budgetInstructions(maxSteps: 0).contains("at most 1 tool call "))
    }

    @MainActor
    func testStepContextIsAppendedToInstructionsOnlyWhenPresent() {
        var context = ActionPlanContext(command: "open the notes app and create a new note")
        let bare = FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools, context: context, task: "create a new note")
        XCTAssertEqual(bare, FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools), "An empty context adds nothing.")

        context.stepCount = 2
        context.stepNumber = 2
        context.completed.append(.init(clause: "open the notes app", summary: "Opened Notes (pid 4). Its window is on screen."))
        context.recordOpened(NativeLaunchedApp(name: "Notes", bundleIdentifier: nil, processIdentifier: 4, windowReady: true))
        let contextual = FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools, context: context, task: "create a new note")
        XCTAssertTrue(contextual.hasPrefix(bare), "Context is appended after the standard instructions.")
        XCTAssertTrue(contextual.contains("step 2 only: \"create a new note\""))
        XCTAssertTrue(contextual.contains("Notes is already open (pid 4"))
    }

    private func encoded(_ schema: GenerationSchema) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try XCTUnwrap(String(data: encoder.encode(schema), encoding: .utf8))
    }

    func testPropertyDescriptionsSurviveConversionAndAreClipped() throws {
        let description = "Opaque target_id minted by get_browser_state. " + String(repeating: "extra ", count: 100)
        let json = #"{"type":"object","properties":{"target_id":{"type":"string","description":"\#(description)"}},"required":["target_id"]}"#
        let schema = try XCTUnwrap(MCPGenerationSchemaConverter.schema(fromJSON: json, toolName: "browser_navigate"))
        let rendered = try encoded(schema)
        XCTAssertTrue(rendered.contains(String(description.prefix(90))), rendered)
        XCTAssertFalse(rendered.contains(String(description.prefix(96))))
    }

    func testSchemaNamesAreDeterministicAndDistinctAcrossToolsAndPaths() throws {
        let json = #"{"type":"object","properties":{"a/b":{"type":"object","title":"Target","properties":{"id":{"type":"string"}}},"a_b":{"type":"object","title":"Target","properties":{"id":{"type":"integer"}}}}}"#
        let first = try XCTUnwrap(MCPGenerationSchemaConverter.schema(fromJSON: json, toolName: "click"))
        let repeated = try XCTUnwrap(MCPGenerationSchemaConverter.schema(fromJSON: json, toolName: "click"))
        let other = try XCTUnwrap(MCPGenerationSchemaConverter.schema(fromJSON: json, toolName: "type_text"))
        XCTAssertEqual(try encoded(first), try encoded(repeated))
        XCTAssertNotEqual(try encoded(first), try encoded(other))
        XCTAssertNotEqual(ActionToolSchema.name(toolName: "click", path: ["a/b"]), ActionToolSchema.name(toolName: "click", path: ["a", "b"]))
    }

    func testBridgeCachesStableParametersAcrossReadsAndServerIDs() throws {
        let first = try XCTUnwrap(MCPToolBridge(spec: NativeOpenAction.tools[1], execute: { _, _ in "" }))
        let spec = NativeOpenAction.tools[1]
        let equivalent = ActionToolSpec(descriptor: MCPToolDescriptor(serverID: UUID(), serverName: spec.serverName, name: spec.toolName,
            title: spec.displayName, description: spec.description, risk: spec.risk, inputSchemaJSON: spec.inputSchemaJSON))
        let other = try XCTUnwrap(MCPToolBridge(spec: equivalent, execute: { _, _ in "" }))
        XCTAssertEqual(try encoded(first.parameters), try encoded(first.parameters))
        XCTAssertEqual(try encoded(first.parameters), try encoded(other.parameters))
        XCTAssertEqual(first.estimatedTokenCost, ActionLimits.estimatedTokenCost(of: spec))
    }

    func testNullableScalarObjectAndArrayTypesKeepTheirNonNullShape() throws {
        for type in ["string", "integer", "number", "boolean", "object", "array"] {
            let json = #"{"type":"object","properties":{"value":{"type":["\#(type)","null"],"description":"Nullable argument"}},"required":["value"]}"#
            let schema = try XCTUnwrap(MCPGenerationSchemaConverter.schema(fromJSON: json, toolName: "nullable-\(type)"))
            let rendered = try encoded(schema)
            XCTAssertTrue(rendered.contains(type), rendered)
            XCTAssertTrue(rendered.contains("Nullable argument"))
            if #available(macOS 26.4, *) { XCTAssertTrue(rendered.contains("null"), rendered) }
        }
        let nested = #"{"type":"array","items":{"type":["string","null"]}}"#
        XCTAssertNotNil(MCPGenerationSchemaConverter.schema(fromJSON: nested))
    }

    func testUnsupportedRequiredSchemasDoNotTurnIntoEmptyObjects() {
        let json = #"{"type":"object","properties":{"id":{"type":["string","integer","null"]}},"required":["id"]}"#
        XCTAssertNil(MCPGenerationSchemaConverter.schema(fromJSON: json))
        let spec = ActionToolSpec(descriptor: MCPToolDescriptor(serverID: UUID(), serverName: "test", name: "broken",
            title: nil, description: nil, risk: .readOnly, inputSchemaJSON: json))
        XCTAssertNil(MCPToolBridge(spec: spec, execute: { _, _ in "" }))
    }

    func testNullableEnumsRetainChoicesAndDoNotInventNullPermission() throws {
        let nullable = #"{"type":"object","properties":{"mode":{"type":["string","null"],"enum":["background","foreground",null]}},"required":["mode"]}"#
        let schema = try XCTUnwrap(MCPGenerationSchemaConverter.schema(fromJSON: nullable))
        let rendered = try encoded(schema)
        XCTAssertTrue(rendered.contains("background"))
        XCTAssertTrue(rendered.contains("foreground"))
        let restricted = #"{"type":["string","null"],"enum":["background","foreground"]}"#
        let projected = try XCTUnwrap(ActionToolSchema.projected(restricted, toolName: "mode"))
        XCTAssertEqual(projected["type"] as? String, "string")
        XCTAssertEqual(projected["enum"] as? [String], ["background", "foreground"])
    }

    @MainActor
    func testFactQuestionWithNoReadToolsReturnsWithoutTypingOrInventingAnAnswer() async throws {
        let task = "What time is it in Tokyo?"
        let result = try await FoundationModelActionPlanner().run(task: task, tools: NativeOpenAction.tools, maxSteps: 3,
            execute: { _, _ in XCTFail("A fact question must not change the desktop"); return "" }, onEvent: { _ in })
        XCTAssertTrue(result.contains("couldn’t verify"))
        let observer = ActionToolSpec(descriptor: MCPToolDescriptor(serverID: UUID(), serverName: "fixture", name: "list_windows",
            title: nil, description: nil, risk: .readOnly, inputSchemaJSON: "{}"))
        let bridges = FoundationModelActionPlanner.toolBridges(from: [observer] + NativeOpenAction.tools,
            intent: HeuristicIntentExtractor.intent(for: "How many windows are open?")) { _, _ in "" }
        XCTAssertEqual(bridges.map(\.name), ["list_windows"])
        XCTAssertTrue(bridges.allSatisfy { $0.spec.risk == .readOnly })
    }

    @MainActor
    func testToolBudgetUsesOneMeasurementWhenEverythingFitsAndLogarithmicSearchOtherwise() async {
        var calls = 0
        let fits = await FoundationModelActionPlanner.fittingPrefix(count: 40, budget: 400) { count in
            calls += 1
            return count * 10
        }
        XCTAssertEqual(fits, 40)
        XCTAssertEqual(calls, 1)
        calls = 0
        let narrow = await FoundationModelActionPlanner.fittingPrefix(count: 40, budget: 173) { count in
            calls += 1
            return count * 10
        }
        XCTAssertEqual(narrow, 17)
        XCTAssertLessThanOrEqual(calls, 7)
    }

    @MainActor
    func testWarmDefinitionsRebindExecutionAndDoNotReuseConnectionOrChangedSchemas() async throws {
        let intent = ActionIntent(goal: "do the thing", action: .other)
        var spec = NativeOpenAction.tools[0]
        let first = FoundationModelActionPlanner.toolBridges(from: [spec], intent: intent) { _, _ in "old" }
        let generation = UUID()
        spec.connectionGeneration = generation
        let second = FoundationModelActionPlanner.toolBridges(from: [spec], intent: intent) { current, _ in
            current.connectionGeneration == generation ? "current" : "stale"
        }
        let bridge = try XCTUnwrap(second.first)
        XCTAssertEqual(try encoded(bridge.parameters), try encoded(XCTUnwrap(first.first).parameters))
        let result = try await bridge.execute(bridge.spec, "{}")
        XCTAssertEqual(result, "current")
        let changed = ActionToolSpec(descriptor: MCPToolDescriptor(serverID: spec.serverID, serverName: spec.serverName,
            name: spec.toolName, title: nil, description: spec.description, risk: spec.risk, inputSchemaJSON: #"{"type":"object"}"#))
        let refreshed = FoundationModelActionPlanner.toolBridges(from: [changed], intent: intent) { _, _ in "" }
        XCTAssertNotEqual(try encoded(bridge.parameters), try encoded(XCTUnwrap(refreshed.first).parameters))
    }

    @MainActor
    func testDesktopRequestsDropUnrelatedToolsAndDisambiguateOverlappingNames() throws {
        let first = UUID()
        let other = UUID()
        let tools = [(first, "get_window_state"), (first, "click"), (first, "run_process"), (other, "click")].map { id, name in
            ActionToolSpec(descriptor: MCPToolDescriptor(serverID: id, serverName: id.uuidString, name: name,
                title: nil, description: nil, risk: .readOnly, inputSchemaJSON: "{}"))
        }
        let intent = HeuristicIntentExtractor.intent(for: "click Save")
        let bridges = FoundationModelActionPlanner.toolBridges(from: tools, intent: intent) { _, _ in "" }
        XCTAssertEqual(Set(bridges.map(\.name)).count, 3)
        XCTAssertFalse(bridges.contains { $0.spec.toolName == "run_process" })
        XCTAssertEqual(Set(bridges.filter { $0.spec.toolName == "click" }.map(\.spec.serverID)), [first, other])
    }

    @MainActor
    func testPlannerRanksBeforeApplyingFortyToolCapAndKeepsNativeOpensFirst() throws {
        let fixture = try CuaToolRankingFixture.tools()
        let launch = try XCTUnwrap(fixture.first { $0.toolName == "launch_app" })
        let lateLaunch = fixture.filter { $0.toolName != "launch_app" } + [launch]
        let intent = HeuristicIntentExtractor.intent(for: "open discord")
        let bridges = FoundationModelActionPlanner.toolBridges(from: lateLaunch, intent: intent, execute: { _, _ in "" })
        let offered = ActionToolFilter.filtering(lateLaunch, intent: intent).count
        XCTAssertEqual(bridges.count, min(40, offered), "Housekeeping tools are withheld first; the cap applies to what is left.")
        XCTAssertEqual(bridges.first?.name, "launch_app")
        let native = FoundationModelActionPlanner.toolBridges(from: lateLaunch + NativeOpenAction.tools, intent: intent, execute: { _, _ in "" })
        XCTAssertEqual(native.prefix(5).map(\.name), ["open_app", "open_url", "press_shortcut", "type_text", "launch_app"])
    }

    @MainActor
    func testActiveTabPlannerUsesChromePagesWithoutNativeOpenTools() throws {
        let tools = NativeOpenAction.tools + ActiveTabToolFixture.chrome() + (try CuaToolRankingFixture.tools())
        let intent = HeuristicIntentExtractor.intent(for: "In the current tab, open Cloudflare DNS for catacolabs.com")
        let bridges = FoundationModelActionPlanner.toolBridges(from: tools, intent: intent, execute: { _, _ in "" })
        XCTAssertEqual(bridges.prefix(3).map(\.name), ["list_pages", "evaluate_script", "navigate_page"])
        XCTAssertTrue(bridges.allSatisfy { ActionToolFilter.isChromeAutomation($0.spec.serverName) })
        XCTAssertFalse(bridges.contains { $0.name == "new_page" || $0.name == "open_url" })
        let prompt = FoundationModelActionPlanner.instructions(for: bridges.map(\.spec), intent: intent)
        XCTAssertTrue(prompt.contains("Call list_pages first"))
        XCTAssertTrue(prompt.contains("not proof of the user's active tab"))
        XCTAssertTrue(prompt.contains("document.hasFocus()"))
        XCTAssertTrue(prompt.contains("bringToFront:false"))
        XCTAssertTrue(prompt.contains("Refresh page lists and snapshots"))
    }

    @MainActor
    func testCloudflareGuidanceSuppliesDashboardTemplateWithoutInventingZone() {
        let intent = HeuristicIntentExtractor.intent(for: "In the active tab, open Cloudflare DNS for catacolabs.com")
        let prompt = FoundationModelActionPlanner.instructions(for: ActiveTabToolFixture.chrome(), intent: intent)
        XCTAssertTrue(prompt.contains("https://dash.cloudflare.com/?to=/:account/<zone>/dns/records"))
        XCTAssertTrue(prompt.contains("exact domain supplied by the user"))
        XCTAssertTrue(prompt.contains("If the zone is unclear, ask"))
        XCTAssertTrue(prompt.contains("Navigation alone does not prove"))
        let ordinary = HeuristicIntentExtractor.intent(for: "Open youtube.com")
        XCTAssertFalse(FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools, intent: ordinary).contains("dash.cloudflare.com"))
        XCTAssertFalse(FoundationModelActionPlanner.instructions(for: NativeOpenAction.tools, intent: ordinary).contains("document.hasFocus()"))
    }

    @MainActor
    func testActiveTabMissingChromeReportsSetupErrorBeforeModelOrExecution() async throws {
        let planner = FoundationModelActionPlanner()
        let tools = NativeOpenAction.tools + (try CuaToolRankingFixture.tools())
        do {
            _ = try await planner.run(task: "Find DNS in the active Chrome tab", tools: tools, maxSteps: 12,
                                      execute: { _, _ in XCTFail("No active-tab tool should run"); return "unexpected" }, onEvent: { _ in })
            XCTFail("Expected Chrome setup error")
        } catch {
            XCTAssertEqual(error as? ActionExecutionError, .activeChromeTabUnavailable)
        }
    }
}
