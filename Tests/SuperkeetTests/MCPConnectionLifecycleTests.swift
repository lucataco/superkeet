import XCTest
import MCP
@testable import Superkeet

@MainActor
final class MCPConnectionLifecycleTests: XCTestCase {
    private func connection(_ server: MCPServerConfiguration) -> MCPClientManager.Connection {
        MCPClientManager.Connection(server: server, client: MCP.Client(name: "fixture", version: "1"), process: Process(),
                                    stdinPipe: Pipe(), stdoutPipe: Pipe(), stderrPipe: Pipe())
    }

    private func tool(_ name: String, server: MCPServerConfiguration) -> MCPToolDescriptor {
        MCPToolDescriptor(serverID: server.id, serverName: server.name, name: name, title: nil,
                          description: nil, risk: .readOnly, inputSchemaJSON: "{}")
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for connection fixture")
        throw ActionExecutionError.timedOut
    }

    func testWarmUpConnectsOnlyEnabledDisconnectedServersAndOnlyWhenActionsAreOn() async throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let store = MCPServerConfigStore(fileURL: fileURL, secrets: InMemoryMCPSecretStore())
        let enabled = MCPServerConfiguration(name: "enabled", command: "unused", enabled: true)
        let disabled = MCPServerConfiguration(name: "disabled", command: "unused", enabled: false)
        store.add(enabled)
        store.add(disabled)
        var connected: [String] = []
        let manager = MCPClientManager(configStore: store, connector: { server, _ in
            connected.append(server.name)
            return self.connection(server)
        }, toolLoader: { server, _, _ in [self.tool("t", server: server)] })

        let settings = AppSettings.shared
        let saved = settings.actionsEnabled
        defer { settings.actionsEnabled = saved }

        settings.actionsEnabled = false
        await manager.connectEnabledServersIfNeeded(settings: settings)
        XCTAssertTrue(connected.isEmpty, "Nothing is launched while Actions Mode is off.")

        settings.actionsEnabled = true
        await manager.connectEnabledServersIfNeeded(settings: settings)
        XCTAssertEqual(connected, ["enabled"])
        XCTAssertEqual(manager.state(for: enabled.id), .connected)
        XCTAssertEqual(manager.state(for: disabled.id), .disconnected)

        await manager.connectEnabledServersIfNeeded(settings: settings)
        XCTAssertEqual(connected, ["enabled"], "A healthy connection is left alone.")
        await manager.disconnectAll()
    }

    func testWarmupRunsInParallelAndCommandJoinsInsteadOfRestartingHandshake() async throws {
        let fixture = try ActionToolDiscoveryTests.Fixture()
        defer { fixture.cleanup() }
        fixture.store.setEnabled(true, for: fixture.disabled.id)
        let gate = ActionTestGate<[MCPToolDescriptor]>()
        var starts: [UUID] = []
        let manager = MCPClientManager(configStore: fixture.store, connector: { server, _ in
            starts.append(server.id)
            return self.connection(server)
        }, toolLoader: { server, _, _ in
            if server.id == fixture.enabled.id { return try await gate.wait() }
            return [self.tool("ready", server: server)]
        })
        let warmup = Task { await manager.connectEnabledServersIfNeeded() }
        defer { gate.resolve(.failure(CancellationError())) }
        try await waitFor { gate.entered && manager.state(for: fixture.disabled.id) == .connected }
        let router = ActionToolRouter(discoveryTimeout: 0.05, manager: manager, configStore: fixture.store)
        let partial = try await router.prepareTools()
        XCTAssertEqual(partial.map(\.toolName), ["ready"])
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(manager.state(for: fixture.enabled.id), .connecting)
        gate.resolve(.success([tool("late", server: fixture.enabled)]))
        await warmup.value
        let ready = try await router.prepareTools()
        XCTAssertEqual(Set(ready.map(\.toolName)), ["ready", "late"])
        XCTAssertEqual(starts.count, 2)
        await manager.disconnectAll()
    }

    func testFailedAutomaticDiscoveryBacksOffAndExplicitRetryStillWorks() async throws {
        let fixture = try ActionToolDiscoveryTests.Fixture()
        defer { fixture.cleanup() }
        var attempts = 0
        let manager = MCPClientManager(configStore: fixture.store, connector: { server, _ in
            attempts += 1
            if attempts == 1 { throw MCPConnectionError.timedOut }
            return self.connection(server)
        }, toolLoader: { server, _, _ in [self.tool("ready", server: server)] })
        await manager.connectIfNeeded(fixture.enabled)
        await manager.connectIfNeeded(fixture.enabled)
        XCTAssertEqual(attempts, 1)
        await manager.connect(fixture.enabled)
        XCTAssertTrue(manager.isConnected(to: fixture.enabled))
        XCTAssertEqual(attempts, 2)
        await manager.disconnectAll()
    }

    func testLateInventoryAndTerminationCannotOverwriteReplacement() async throws {
        for failOldLoad in [false, true] {
            let server = MCPServerConfiguration(name: "fixture", command: "unused")
            let gate = ActionTestGate<[MCPToolDescriptor]>()
            var generations: [UUID] = []
            let manager = MCPClientManager(connector: { server, generation in
                generations.append(generation)
                return self.connection(server)
            }, toolLoader: { server, _, generation in
                if generation == generations.first { return try await gate.wait() }
                return [self.tool("current", server: server)]
            })
            let old = Task { await manager.connect(server) }
            try await waitFor { gate.entered }
            await manager.connect(server)
            XCTAssertEqual(manager.state(for: server.id), .connected)
            gate.resolve(failOldLoad ? .failure(MCPConnectionError.timedOut) : .success([tool("stale", server: server)]))
            await old.value
            XCTAssertEqual(manager.tools(for: server.id).map(\.name), ["current"])
            XCTAssertEqual(manager.state(for: server.id), .connected)
            manager.handleTermination(serverID: server.id, generation: try XCTUnwrap(generations.first), status: 1)
            XCTAssertEqual(manager.state(for: server.id), .connected)
            XCTAssertEqual(manager.tools(for: server.id).map(\.name), ["current"])
            manager.handleTermination(serverID: server.id, generation: try XCTUnwrap(generations.last), status: 7)
            XCTAssertEqual(manager.state(for: server.id), .failed("The MCP server exited (code 7)."))
            XCTAssertTrue(manager.tools(for: server.id).isEmpty)
            await manager.disconnectAll()
        }
    }

    func testLateHandshakeAndCancelledOldAttemptCannotDisconnectNewConnection() async throws {
        let server = MCPServerConfiguration(name: "fixture", command: "unused")
        let gate = ActionTestGate<MCPClientManager.Connection>()
        var attempts = 0
        let manager = MCPClientManager(connector: { server, _ in
            attempts += 1
            if attempts == 1 { return try await gate.wait() }
            return self.connection(server)
        }, toolLoader: { server, _, _ in [self.tool("current", server: server)] })
        let old = Task { await manager.connect(server) }
        try await waitFor { gate.entered }
        await manager.connect(server)
        old.cancel()
        gate.resolve(.success(connection(server)))
        await old.value
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(manager.state(for: server.id), .connected)
        XCTAssertEqual(manager.tools(for: server.id).map(\.name), ["current"])
        await manager.disconnectAll()
    }

    func testDisconnectAllInvalidatesPendingHandshake() async throws {
        let server = MCPServerConfiguration(name: "fixture", command: "unused")
        let gate = ActionTestGate<MCPClientManager.Connection>()
        let manager = MCPClientManager(connector: { _, _ in try await gate.wait() }, toolLoader: { server, _, _ in
            XCTFail("Disconnected handshake must not load tools")
            return [self.tool("stale", server: server)]
        })
        let pending = Task { await manager.connect(server) }
        try await waitFor { gate.entered }
        await manager.disconnectAll()
        gate.resolve(.success(connection(server)))
        await pending.value
        XCTAssertEqual(manager.state(for: server.id), .disconnected)
        XCTAssertTrue(manager.allTools().isEmpty)
    }

    func testCancellationInterruptsRegisteredConnectionWhileToolListIsPending() async throws {
        let server = MCPServerConfiguration(name: "fixture", command: "unused")
        let gate = ActionTestGate<[MCPToolDescriptor]>()
        let manager = MCPClientManager(connector: { server, _ in self.connection(server) }, toolLoader: { _, _, _ in try await gate.wait() })
        let pending = Task { await manager.connect(server) }
        try await waitFor { gate.entered }
        pending.cancel()
        try await waitFor { manager.state(for: server.id) == .disconnected }
        gate.resolve(.success([tool("stale", server: server)]))
        await pending.value
        XCTAssertTrue(manager.allTools().isEmpty)
        XCTAssertEqual(manager.state(for: server.id), .disconnected)
    }

    func testWrappedConnectionCancellationDoesNotPublishFailure() async {
        let server = MCPServerConfiguration(name: "fixture", command: "unused")
        let manager = MCPClientManager(connector: { _, _ in
            throw NSError(domain: "fixture", code: 1, userInfo: [NSUnderlyingErrorKey: CancellationError()])
        })
        await manager.connect(server)
        XCTAssertEqual(manager.state(for: server.id), .disconnected)
        XCTAssertTrue(manager.allTools().isEmpty)
    }
}
