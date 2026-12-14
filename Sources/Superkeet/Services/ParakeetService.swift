import Foundation
import AppKit
import Combine
import Darwin
import os.log

private let parakeetLog = Logger(subsystem: "com.superkeet.app", category: "ParakeetService")

final class ParakeetService: ObservableObject, @unchecked Sendable {
    static let shared = ParakeetService()
    /// How long to wait before asking a starting engine again whether it is up. An engine that
    /// opens its socket before loading the model (parakeet-cli 0.1.14+) answers within tens of
    /// milliseconds, and a take is waiting on that answer, so the first second is polled closely.
    static func startupPollInterval(elapsed: Duration) -> Duration {
        elapsed < .seconds(1) ? .milliseconds(20) : .milliseconds(100)
    }
    private static let startupTimeoutNanoseconds: UInt64 = 20_000_000_000

    @Published var daemonState: DaemonState = .stopped {
        didSet { applyPendingEngineRestartIfIdle() }
    }
    /// Set when a setting that the engine reads at launch (e.g. the input device) changed while a
    /// take was in progress. Applied on the next transition to idle. Main-thread only.
    private var pendingEngineRestart = false
    /// The microphone the running engine was started with; empty means the default input.
    private(set) var engineInputDevice = ""
    var hasPendingEngineRestart: Bool { pendingEngineRestart }
    @Published var lastTranscription: String = ""
    @Published var lastRawTranscription: String = ""
    @Published var sessionStatus: String = "Ready"
    @Published var canUndoTextChanges = false
    @Published var lastUserFacingError: String?
    @Published var lastDiagnosticsSummary: String?
    @Published var startupStatusDetail: String?
    @Published private(set) var daemonProtocolVersion: Int?
    /// Whether the running engine takes a vocabulary with `start` (parakeet-cli 0.1.14+).
    @Published private(set) var engineFavoursVocabulary = false
    @Published private(set) var lastOutcome: TranscriptOutcomeEvent?
    /// The one recording in progress, if any. Main-thread only.
    @Published private(set) var take: Take?
    let ticks = PassthroughSubject<EngineTick, Never>()

    static let supportedProtocolVersions: Set<Int> = [1, 2]
    static let interimTextProtocolVersion = 2

    var daemonStreamsInterimText: Bool { daemonProtocolVersion == Self.interimTextProtocolVersion }

    enum DaemonState: String {
        case stopped
        case starting
        case idle
        case recording
        case transcribing
        case stopping
    }

    private var daemonProcess: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private let settings = AppSettings.shared
    private var outputStream = TranscriptEventStream()
    private var outputGeneration = UUID()
    private var stderrBuffer: String = ""
    private var recordingStartTime: Date?
    private var activeAppAtRecordingStart: (name: String, bundleId: String, processIdentifier: pid_t?)?
    private var recordingDuration: TimeInterval = 0
    /// When the current take was asked for, for measuring how long the microphone took to open.
    private var takeRequestedAt: ContinuousClock.Instant?
    /// When the user ended the current take, for measuring how long its transcript took.
    private var stopRequestedAt: ContinuousClock.Instant?
    /// The last automatic paste, which the next dictation may continue. Main-thread only.
    private var continuation = DictationContinuation()
    private var completionTimeout: DispatchWorkItem?
    static let maxRecordingDuration: TimeInterval = 15 * 60
    private var maxDurationStop: DispatchWorkItem?
    private var idleShutdownTask: DispatchWorkItem?
    private let lifecycleLock = NSLock()
    private var startTask: Task<Void, Error>?
    private var stopTask: Task<Void, Never>?
    /// Set once the app begins quitting; guarded by `lifecycleLock`. Prevents a hotkey press or
    /// auto-restart during shutdown from launching an engine the exiting app would orphan.
    private var isShuttingDown = false
    private var autoRestartTask: Task<Void, Never>?
    private var autoRestartPolicy = AutoRestartPolicy()
    @MainActor var speculativeLaunchingOverride: (any SpeculativeLaunching)?
    @MainActor private var interimContinuations: [String: AsyncStream<PartialTranscript>.Continuation] = [:]

    private init() {}

    @MainActor
    private var speculation: any SpeculativeLaunching {
        speculativeLaunchingOverride ?? SpeculativeLaunchCoordinator.shared
    }

    @MainActor
    private func endSpeculation() {
        guard let sessionID = liveSessionID else { return }
        speculation.end(sessionID: sessionID)
    }

    /// The engine session whose output is still wanted.
    @MainActor
    private var liveSessionID: String? { take?.liveSessionID }

    /// The engine is gone or going; a take it was still working on ends with it.
    @MainActor
    private func endTakeWithEngine() {
        if liveSessionID != nil {
            failSession("Dictation stopped before the transcript was ready. Try again.")
        } else if take?.phase == .cancelling {
            take = nil
        }
    }

    @MainActor
    func interimTranscripts(sessionID: String) -> AsyncStream<PartialTranscript> {
        dispatchPrecondition(condition: .onQueue(.main))
        let (stream, continuation) = AsyncStream.makeStream(of: PartialTranscript.self)
        interimContinuations[sessionID]?.finish()
        interimContinuations[sessionID] = continuation
        return stream
    }

    @MainActor
    func endInterimTranscripts(sessionID: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        interimContinuations.removeValue(forKey: sessionID)?.finish()
    }

    @MainActor
    private func deliverInterim(_ event: TranscriptEvent) {
        guard daemonState == .recording, let interim = event.interimTranscript else { return }
        interimContinuations[event.sessionID]?.yield(interim)
    }

    @MainActor
    private func deliverTick(_ event: TranscriptEvent) {
        guard daemonState == .recording, let tick = event.tick else { return }
        ticks.send(tick)
    }

    func startDaemon() async throws {
        let (pendingStop, shuttingDown) = lifecycleLock.withLock { (stopTask, isShuttingDown) }
        if shuttingDown { throw CancellationError() }
        if let pendingStop {
            await pendingStop.value
        }

        let (task, createdTask) = try lifecycleLock.withLock { () throws -> (Task<Void, Error>?, Bool) in
            if isShuttingDown { throw CancellationError() }
            if let startTask {
                return (startTask, false)
            }

            if daemonProcess != nil {
                return (nil, false)
            }

            let task = Task { try await self.performStartDaemon() }
            startTask = task
            return (task, true)
        }

        guard let task else {
            return
        }

        defer {
            if createdTask {
                lifecycleLock.withLock {
                    startTask = nil
                }
            }
        }

        try await task.value
    }

    private func performStartDaemon() async throws {
        await MainActor.run {
            self.lastUserFacingError = nil
            self.lastDiagnosticsSummary = nil
            self.startupStatusDetail = "Starting"
            self.outputStream = TranscriptEventStream()
            self.autoRestartTask?.cancel()
            self.autoRestartTask = nil
            self.settings.runtimeIssue = nil
        }

        await killStaleProcesses()
        try Task.checkCancellation()

        try ensureRuntimeDirectory()
        try Task.checkCancellation()

        if settings.canBootstrapDevelopmentParakeet {
            await MainActor.run { self.startupStatusDetail = "Preparing development speech engine" }
            do {
                _ = try await DevelopmentParakeetBootstrap.ensureAvailable(settings: settings)
            } catch {
                let readiness = AppReadiness.current(settings: settings)
                let detail = error.localizedDescription
                await publishStartupFailure(detail, diagnostics: diagnosticSummary(readiness: readiness))
                throw error
            }
        }

        let readiness = AppReadiness.current(settings: settings)
        if readiness.hasDaemonBlockingIssue {
            let detail = readiness.issues.contains(.engine)
                ? settings.missingParakeetBinaryMessage
                : "Superkeet could not prepare its runtime directory at \(readiness.diagnostics.runtimeDirectory.path)."
            await publishStartupFailure(detail, diagnostics: diagnosticSummary(readiness: readiness))
            throw NSError(domain: "ParakeetService", code: 3, userInfo: [
                NSLocalizedDescriptionKey: detail
            ])
        }

        let binaryPath = settings.parakeetBinaryPath
        if !FileManager.default.isExecutableFile(atPath: binaryPath) {
            let message = settings.missingParakeetBinaryMessage
            await publishStartupFailure(message, diagnostics: diagnosticSummary(readiness: readiness))
            throw NSError(domain: "ParakeetService", code: 1, userInfo: [
                NSLocalizedDescriptionKey: message
            ])
        }

        if !ModelProvisioning.shared.isModelInstalled() {
            await MainActor.run { self.startupStatusDetail = "Downloading speech model" }
            do {
                try await ModelProvisioning.shared.ensureModelAvailable()
            } catch {
                let detail = "Superkeet could not download the on-device speech model. \(error.localizedDescription)"
                await publishStartupFailure(detail, diagnostics: diagnosticSummary(readiness: readiness))
                throw error
            }
        }
        try Task.checkCancellation()

        await MainActor.run { daemonState = .starting }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binaryPath)
        // parakeet-cli 0.1.10+ exits when this process dies (crash, force quit), releasing the
        // model and the microphone. Older engines ignore the variable.
        var environment = ProcessInfo.processInfo.environment
        environment["PARAKEET_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        process.environment = environment

        var args = [
            "serve",
            "--socket", settings.socketPath,
            "--pid-file", settings.pidFilePath,
        ]

        let inputDevice = AudioInputDeviceResolver.preferredDeviceName(selected: settings.audioInputDevice)
        if !inputDevice.isEmpty {
            args.append(contentsOf: ["--device", inputDevice])
        }
        await MainActor.run { engineInputDevice = inputDevice }

        args.append(contentsOf: ["--model-dir", settings.effectiveModelDirectory])

        process.arguments = args

        let stdout = Pipe()
        let stderr = Pipe()
        let generation = UUID()
        process.standardOutput = stdout
        process.standardError = stderr
        await MainActor.run {
            self.stdoutPipe = stdout
            self.stderrPipe = stderr
            self.stderrBuffer = ""
            self.outputGeneration = generation
        }

        let deliverOutput: @MainActor @Sendable (Data) -> Void = { [weak self] data in
            guard let self, self.outputGeneration == generation else { return }
            self.handleDaemonOutput(data)
        }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async {
                deliverOutput(data)
            }
        }

        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            // Engine diagnostics can quote paths or text, so they stay private in the unified log.
            let text = String(bytes: data, encoding: .utf8) ?? "[\(data.count) bytes of non-UTF-8 engine output]"
            Task { @MainActor [weak self] in
                self?.appendStderr(text)
            }
            parakeetLog.debug("parakeet stderr: \(text, privacy: .private)")
        }

        process.terminationHandler = { [weak self] proc in
            Task { @MainActor [weak self] in
                guard let self = self, self.outputGeneration == generation else { return }
                let previousState = self.daemonState

                if previousState == .starting {
                    parakeetLog.error("Engine exited during startup with code \(proc.terminationStatus, privacy: .public)")
                    let detail = "Dictation couldn't start. Try again."
                    let diagnostics = self.recentStderrExcerpt()
                    self.lastUserFacingError = diagnostics.map { "\(detail)\n\n\($0)" } ?? detail
                    self.lastDiagnosticsSummary = diagnostics
                    self.startupStatusDetail = "Startup failed"
                    self.settings.runtimeIssue = self.lastUserFacingError
                } else if previousState == .idle || previousState == .recording || previousState == .transcribing {
                    parakeetLog.warning("Speech engine exited unexpectedly (code \(proc.terminationStatus, privacy: .public)). Restarting...")
                    self.settings.runtimeIssue = "Dictation stopped unexpectedly. Restarting…"
                }

                self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
                self.stderrPipe?.fileHandleForReading.readabilityHandler = nil
                self.stdoutPipe = nil
                self.stderrPipe = nil

                self.daemonState = .stopped
                self.lifecycleLock.withLock {
                    self.daemonProcess = nil
                }
                self.settings.isDaemonRunning = false
                self.settings.isRecording = false
                self.endTakeWithEngine()

                if previousState == .idle || previousState == .recording || previousState == .transcribing {
                    self.scheduleAutoRestart(afterUnexpectedExitOf: proc)
                }
            }
        }

        try Task.checkCancellation()
        do {
            try process.run()
        } catch {
            parakeetLog.error("Could not launch engine at \(binaryPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            let detail = "A required part of Superkeet couldn't open. Reinstall Superkeet."
            await publishStartupFailure(detail, diagnostics: diagnosticSummary(readiness: readiness))
            throw error
        }
        lifecycleLock.withLock {
            self.daemonProcess = process
        }

        do {
            try await waitForDaemonReadiness(process: process)

            guard FileManager.default.fileExists(atPath: settings.socketPath) else {
                parakeetLog.error("Engine socket missing after launch at \(self.settings.socketPath, privacy: .public)")
                let message = "Dictation didn't finish starting. Try again."
                let diagnostics = await MainActor.run { self.recentStderrExcerpt() }
                await publishStartupFailure(message, diagnostics: diagnostics)
                throw NSError(domain: "ParakeetService", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: message
                ])
            }
        } catch {
            await cleanupFailedStartup(process)
            throw error
        }

        let finalReadiness = readiness.needsModelDownload
            ? AppReadiness.current(settings: settings)
            : readiness

        await MainActor.run {
            self.daemonState = .idle
            self.settings.isDaemonRunning = true
            self.startupStatusDetail = "Ready"
            self.settings.runtimeIssue = nil
            self.settings.hasVerifiedSetup = finalReadiness.passesSetupSmokeTest(
                daemonStarted: true,
                autoPasteEnabled: self.settings.autoPasteEnabled
            )
            self.autoRestartPolicy.recordReady()
            self.resetIdleTimer()
        }
    }

    func stopDaemon() {
        Task {
            await stopDaemonAndWait()
        }
    }

    func stopDaemonAndWait() async {
        let pendingStart = lifecycleLock.withLock { startTask }
        if let pendingStart {
            pendingStart.cancel()
            ModelProvisioning.shared.cancelInFlightDownload()
            _ = try? await pendingStart.value
        }

        if let pendingStop = lifecycleLock.withLock({ stopTask }) {
            await pendingStop.value
            return
        }

        let task = Task { await self.performStopDaemon() }
        lifecycleLock.withLock {
            stopTask = task
        }

        defer {
            lifecycleLock.withLock {
                stopTask = nil
            }
        }

        await task.value
    }

    private func performStopDaemon() async {
        await MainActor.run {
            self.idleShutdownTask?.cancel()
            self.idleShutdownTask = nil
            self.autoRestartTask?.cancel()
            self.autoRestartTask = nil
            self.endTakeWithEngine()
            self.daemonState = .stopping
            self.outputStream = TranscriptEventStream()
            self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
            self.stderrPipe?.fileHandleForReading.readabilityHandler = nil
            self.stdoutPipe = nil
            self.stderrPipe = nil
        }

        let process = lifecycleLock.withLock { daemonProcess }
        if let process, process.isRunning {
            sendSocketCommand("shutdown")
            if !(await waitForProcessToExit(process, timeoutNanoseconds: 1_000_000_000)) {
                await terminateRunningProcess(process)
            }
        }

        lifecycleLock.withLock {
            daemonProcess = nil
        }
        await MainActor.run {
            self.daemonState = .stopped
            self.settings.isDaemonRunning = false
            self.settings.isRecording = false
            self.startupStatusDetail = "Stopped"
        }
    }

    private func cleanupFailedStartup(_ process: Process) async {
        // The pipes are owned by the main thread (the termination handler and stop path touch
        // them there too), so tear them down there rather than from this background task.
        await MainActor.run {
            self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
            self.stderrPipe?.fileHandleForReading.readabilityHandler = nil
            self.stdoutPipe = nil
            self.stderrPipe = nil
            self.outputStream = TranscriptEventStream()
            self.daemonState = .stopped
            self.settings.isDaemonRunning = false
            self.settings.isRecording = false
        }

        await terminateRunningProcess(process)

        lifecycleLock.withLock {
            if daemonProcess === process {
                daemonProcess = nil
            }
        }
    }

    enum EngineRestartRequest: Equatable {
        case notNeeded
        case restarting
        case deferredUntilIdle
    }

    @MainActor
    @discardableResult
    func requestEngineRestartForSettingsChange() -> EngineRestartRequest {
        dispatchPrecondition(condition: .onQueue(.main))
        guard settings.isDaemonRunning else {
            pendingEngineRestart = false
            return .notNeeded
        }
        guard daemonState == .idle else {
            pendingEngineRestart = true
            return .deferredUntilIdle
        }
        pendingEngineRestart = false
        performSettingsRestart()
        return .restarting
    }

    /// The Mac's audio devices changed (headphones connected, default input switched). Restarts
    /// the engine if it should now record from a different microphone.
    @MainActor
    func inputDevicesChanged() {
        dispatchPrecondition(condition: .onQueue(.main))
        let preferred = AudioInputDeviceResolver.preferredDeviceName(selected: settings.audioInputDevice)
        guard settings.isDaemonRunning, preferred != engineInputDevice else { return }
        parakeetLog.info("Input devices changed; engine will switch microphone")
        requestEngineRestartForSettingsChange()
    }

    private func applyPendingEngineRestartIfIdle() {
        guard pendingEngineRestart else { return }
        switch daemonState {
        case .stopped:
            pendingEngineRestart = false
        case .idle:
            pendingEngineRestart = false
            // Defer out of the property observer so the state change finishes publishing first.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.daemonState == .idle else {
                    self?.pendingEngineRestart = true
                    return
                }
                parakeetLog.info("Applying deferred engine restart for a settings change")
                self.performSettingsRestart()
            }
        default:
            break
        }
    }

    private func performSettingsRestart() {
        Task {
            do {
                try await self.restartDaemon()
            } catch is CancellationError {
                return
            } catch {
                parakeetLog.error("Engine restart after settings change failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    self.settings.runtimeIssue = "Couldn't apply the new settings: \(error.localizedDescription)"
                }
            }
        }
    }

    func restartDaemon() async throws {
        await stopDaemonAndWait()
        try await startDaemon()
    }

    private func killStaleProcesses() async {
        let pidPath = settings.pidFilePath
        let socketPath = settings.socketPath

        var killedStaleProcess = false
        if let pidString = try? String(contentsOfFile: pidPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidString), pid > 0 {
            if isExpectedParakeetProcess(pid: pid) {
                parakeetLog.info("Found stale validated PID file (pid: \(pid)), killing...")
                await terminateProcess(pid: pid)
                killedStaleProcess = true
            }
        }

        try? FileManager.default.removeItem(atPath: socketPath)
        try? FileManager.default.removeItem(atPath: pidPath)

        if killedStaleProcess {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Opens a take if none is in progress. Its kind and trigger never change afterwards.
    @MainActor
    func requestTake(kind: Take.Kind, trigger: Take.Trigger) -> Take? {
        dispatchPrecondition(condition: .onQueue(.main))
        guard take == nil else { return nil }
        let requested = Take(kind: kind, trigger: trigger)
        take = requested
        takeRequestedAt = .now
        return requested
    }

    /// Requests a take and starts it at once, for callers with nothing to prepare in between.
    @MainActor
    func startRecording(kind: Take.Kind, trigger: Take.Trigger = .toggle) async -> Bool {
        guard let requested = requestTake(kind: kind, trigger: trigger) else { return false }
        let result = await startRecording(requested.id)
        if result == .failed { cancelRecording() }
        return result == .started
    }

    @MainActor
    func startRecording(_ id: UUID) async -> TakeStartResult {
        guard let requested = take, requested.id == id, requested.phase == .requested else { return .superseded }
        guard daemonState == .idle else { return .failed }
        take?.advance(to: .starting)
        let sessionID = requested.sessionID
        let isCommand = requested.kind == .command
        idleShutdownTask?.cancel()
        idleShutdownTask = nil

        if let frontApp = NSWorkspace.shared.frontmostApplication {
            activeAppAtRecordingStart = (
                name: frontApp.localizedName ?? "Unknown",
                bundleId: frontApp.bundleIdentifier ?? "",
                processIdentifier: frontApp.processIdentifier
            )
        }
        recordingStartTime = Date()
        recordingDuration = 0
        stopRequestedAt = nil
        sessionStatus = "Starting recording…"

        let wantsInterim = isCommand && daemonStreamsInterimText && speculation.wantsInterimTranscripts()
        // An older engine refuses a command longer than 4 KB, so it is never sent the list.
        let vocabulary = engineFavoursVocabulary ? VocabularyCorrector.engineTerms(from: VocabularyStore.shared.entries) : []
        let response = await sendSocketCommandAsync(
            "start", sessionID: sessionID, partials: wantsInterim, vocabulary: vocabulary
        )
        guard take?.id == id, take?.phase == .starting else { return .superseded }
        let reply = EngineReply(decoding: response)
        guard let reply, reply.isOK, reply.state == "recording", reply.sessionID == sessionID else {
            parakeetLog.error("start command failed: \(response ?? "nil", privacy: .public)")
            if let reason = reply?.rejection {
                failSession("Couldn't start recording: \(reason)")
                return .failed
            }
            failSession("Couldn't start recording. Try again.")
            stopUnresponsiveEngine()
            return .failed
        }

        take?.advance(to: .recording)
        if let takeRequestedAt {
            // What is said in this gap is not recorded, so it is worth being able to see.
            let gap = Int((ContinuousClock.now - takeRequestedAt) / .milliseconds(1))
            parakeetLog.info("Recording started \(gap, privacy: .public) ms after it was asked for")
        }
        daemonState = .recording
        sessionStatus = "Recording…"
        settings.isRecording = true
        lastUserFacingError = nil
        settings.runtimeIssue = nil
        if isCommand { speculation.begin(sessionID: sessionID) }
        armMaxDurationStop(sessionID: sessionID)
        return .started
    }

    @MainActor
    private func armMaxDurationStop(sessionID: String) {
        maxDurationStop?.cancel()
        let limit = Self.maxRecordingDuration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.daemonState == .recording, self.liveSessionID == sessionID else { return }
            let minutes = Int(limit / 60)
            parakeetLog.warning("Recording reached the \(minutes)-minute limit; stopping automatically")
            self.stopRecording()
            CaptureSoundPlayer.play(.stop)
            self.lastUserFacingError = "Recording stopped automatically after \(minutes) minutes. The audio so far is being transcribed."
        }
        maxDurationStop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: work)
    }

    @MainActor
    func stopRecording(keepMicWarm: Bool = false) {
        maxDurationStop?.cancel()
        maxDurationStop = nil
        guard daemonState == .recording, let sessionID = liveSessionID else { return }
        take?.advance(to: .transcribing)
        recordingDuration = recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
        stopRequestedAt = .now
        daemonState = .transcribing
        sessionStatus = "Transcribing…"
        settings.isRecording = false
        armCompletionTimeout(sessionID: sessionID)
        sendSocketCommand("stop", sessionID: sessionID, keepWarm: keepMicWarm) { [weak self] response in
            DispatchQueue.main.async {
                guard let self, self.liveSessionID == sessionID else { return }
                let reply = EngineReply(decoding: response)
                if let reply, reply.isOK, reply.sessionID == sessionID { return }
                if let reason = reply?.rejection {
                    parakeetLog.warning("stop was refused (\(reason, privacy: .public)); waiting for the session to complete")
                    return
                }
                parakeetLog.error("stop command failed: \(response, privacy: .public)")
                self.failSession("Couldn't stop the recording cleanly. Try again.")
                self.stopUnresponsiveEngine()
            }
        }
    }

    @MainActor
    func cancelRecording() {
        maxDurationStop?.cancel()
        maxDurationStop = nil
        guard let cancelled = take, cancelled.phase != .cancelling else { return }
        guard let sessionID = cancelled.liveSessionID else {
            // Nothing reached the engine yet, so there is nothing to tell it.
            take = nil
            return
        }
        speculation.end(sessionID: sessionID)
        endInterimTranscripts(sessionID: sessionID)
        take?.advance(to: .cancelling)
        completionTimeout?.cancel()
        recordingStartTime = nil
        activeAppAtRecordingStart = nil
        sessionStatus = "Recording cancelled"
        daemonState = .transcribing
        settings.isRecording = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cancelResponse = await self.sendSocketCommandAsync("cancel", sessionID: sessionID)
            guard let cancelReply = EngineReply(decoding: cancelResponse) else {
                parakeetLog.error("cancel command failed: \(cancelResponse ?? "nil", privacy: .public)")
                self.stopUnresponsiveEngine()
                return
            }
            if let reason = cancelReply.rejection {
                parakeetLog.info("cancel was refused (\(reason, privacy: .public)); checking engine status")
            }

            var engineState = cancelReply.isOK ? cancelReply.state : nil
            var polls = 0
            while case .poll(let delay) = EngineCancelPolicy.nextStep(engineState: engineState, polls: polls) {
                if let delay { try? await Task.sleep(for: delay) }
                guard self.isCancelling(cancelled) else { return }
                let statusResponse = await self.sendSocketCommandAsync("status")
                engineState = EngineReply(decoding: statusResponse)?.state
                polls += 1
            }
            guard self.isCancelling(cancelled) else { return }
            if engineState == "idle" {
                self.take = nil
                self.daemonState = .idle
                self.resetIdleTimer()
            } else {
                parakeetLog.warning("Engine state after cancel was \(engineState ?? "unknown", privacy: .public) after \(polls) status probes; restarting")
                do {
                    try await self.restartDaemon()
                } catch is CancellationError {
                    return
                } catch {
                    parakeetLog.error("Engine restart after a stuck cancel failed: \(error.localizedDescription, privacy: .public)")
                    self.settings.runtimeIssue = "Dictation got stuck and couldn't restart: \(error.localizedDescription)"
                }
            }
        }
    }

    @MainActor
    private func isCancelling(_ cancelled: Take) -> Bool {
        take?.id == cancelled.id && take?.phase == .cancelling
    }

    @MainActor
    func refreshDiagnostics() {
        let readiness = AppReadiness.current(settings: settings)
        lastDiagnosticsSummary = diagnosticSummary(readiness: readiness)
    }

    @MainActor
    private func resetIdleTimer() {
        idleShutdownTask?.cancel()
        idleShutdownTask = nil

        let timeoutMinutes = settings.idleTimeoutMinutes
        guard timeoutMinutes > 0 else { return }

        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.daemonState == .idle else { return }
            parakeetLog.info("Idle timeout reached (\(timeoutMinutes) min), stopping daemon to reclaim resources")
            self.stopDaemon()
        }
        idleShutdownTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeoutMinutes * 60), execute: task)
    }

    private struct SocketCommand: Encodable {
        let command: String
        var session_id: String?
        var partials: Bool?
        /// parakeet-cli 0.1.10+: keep the microphone open after `stop` and give what is heard
        /// until the next `start` to that session. Older engines ignore it.
        var keep_warm: Bool?
        /// parakeet-cli 0.1.14+: words for `start` to favour while decoding this session.
        var vocabulary: [String]?
    }

    private struct SocketCommandResult: Sendable {
        let response: String?
        let runtimeIssue: String?
    }

    private func sendSocketCommand(
        _ command: String, sessionID: String? = nil, keepWarm: Bool = false, completion: (@Sendable (String) -> Void)? = nil
    ) {
        Task { [weak self] in
            let response = await self?.sendSocketCommandAsync(command, sessionID: sessionID, keepWarm: keepWarm)
            completion?(response ?? "")
        }
    }

    private func sendSocketCommandAsync(
        _ command: String, sessionID: String? = nil, partials: Bool = false, keepWarm: Bool = false,
        vocabulary: [String] = []
    ) async -> String? {
        let socketPath = settings.socketPath
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let timeout = timeval(tv_sec: 5, tv_usec: 0)
                let result = Self.sendSocketCommandSynchronously(
                    command,
                    socketPath: socketPath,
                    timeout: timeout,
                    sessionID: sessionID,
                    partials: partials,
                    keepWarm: keepWarm,
                    vocabulary: vocabulary
                )
                continuation.resume(returning: result)
            }
        }
        if let issue = result.runtimeIssue {
            publishRuntimeIssue(issue)
        }
        return result.response
    }

    private static func sendSocketCommandSynchronously(
        _ command: String,
        socketPath: String,
        timeout requestedTimeout: timeval,
        sessionID: String? = nil,
        partials: Bool = false,
        keepWarm: Bool = false,
        vocabulary: [String] = []
    ) -> SocketCommandResult {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            parakeetLog.error("Failed to create socket")
            return SocketCommandResult(response: nil, runtimeIssue: nil)
        }
        defer { close(fd) }

        #if os(macOS)
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        #endif

        var timeout = requestedTimeout
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        guard let addr = unixSocketAddress(for: socketPath) else {
            let message = "Superkeet's runtime socket path is too long for macOS Unix sockets. Move the app/runtime directory to a shorter path."
            parakeetLog.error("\(message, privacy: .public) Path: \(socketPath, privacy: .public)")
            return SocketCommandResult(response: nil, runtimeIssue: "Couldn't start dictation because your home folder's path is too long.")
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        var mutableAddr = addr
        let connectResult = withUnsafePointer(to: &mutableAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, addrLen)
            }
        }

        guard connectResult == 0 else {
            parakeetLog.error("Failed to connect to socket at \(socketPath, privacy: .public): \(errno)")
            return SocketCommandResult(response: nil, runtimeIssue: "Dictation isn't responding. Quit and reopen Superkeet.")
        }

        let request = SocketCommand(
            command: command, session_id: sessionID, partials: partials ? true : nil, keep_warm: keepWarm ? true : nil,
            vocabulary: vocabulary.isEmpty ? nil : vocabulary
        )
        guard let jsonData = try? JSONEncoder().encode(request),
              var json = String(data: jsonData, encoding: .utf8) else {
            parakeetLog.error("Failed to encode socket command")
            return SocketCommandResult(response: nil, runtimeIssue: nil)
        }
        json.append("\n")

        // A start command with a vocabulary can exceed the socket's send buffer, so one `send`
        // may take only part of it.
        let sentAllBytes = json.withCString { cstr in
            let byteCount = strlen(cstr)
            var sent = 0
            while sent < byteCount {
                let count = send(fd, cstr + sent, byteCount - sent, 0)
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }

        guard sentAllBytes else {
            parakeetLog.error("Failed to send socket command '\(command, privacy: .public)' to daemon")
            return SocketCommandResult(response: nil, runtimeIssue: nil)
        }

        var buffer = [UInt8](repeating: 0, count: 4096)
        var responseData = Data()
        while responseData.count < 65_536 {
            let bytesRead = recv(fd, &buffer, buffer.count, 0)
            if bytesRead == 0 { break }
            guard bytesRead > 0 else { return SocketCommandResult(response: nil, runtimeIssue: nil) }
            responseData.append(contentsOf: buffer.prefix(bytesRead))
            if responseData.contains(0x0A) { break }
        }
        return SocketCommandResult(response: String(data: responseData, encoding: .utf8), runtimeIssue: nil)
    }

    private static func unixSocketAddress(for socketPath: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let pathBytes = socketPath.utf8CString
        let maxSocketPathBytes = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxSocketPathBytes else { return nil }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: Int8.self, capacity: maxSocketPathBytes) { dst in
                pathBytes.withUnsafeBufferPointer { src in
                    for i in 0..<src.count {
                        dst[i] = src[i]
                    }
                }
            }
        }

        return addr
    }

    private func publishRuntimeIssue(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.lastUserFacingError = message
            self?.settings.runtimeIssue = message
        }
    }

    @MainActor
    private func handleDaemonOutput(_ data: Data) {
        dispatchPrecondition(condition: .onQueue(.main))
        if data.isEmpty { return engineOutputEnded() }
        do {
            for event in try outputStream.append(data) where take?.accepts(event) == true {
                switch event.kind {
                case .sessionStarted: break
                case .transcribing:
                    if daemonState == .recording {
                        recordingDuration = recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
                        armCompletionTimeout(sessionID: event.sessionID)
                    }
                    take?.advance(to: .transcribing)
                    daemonState = .transcribing
                    settings.isRecording = false
                    sessionStatus = "Transcribing…"
                case .partial:
                    deliverInterim(event)
                case .tick:
                    deliverTick(event)
                case .complete:
                    guard ["ok", "partial", "empty", "error"].contains(event.status ?? ""), event.text != nil else {
                        throw TranscriptProtocolError.invalidMessage
                    }
                    completeSession(event)
                case .unrecognized(let type):
                    parakeetLog.info("Ignoring unrecognized transcript event type \(type, privacy: .public)")
                }
            }
        } catch {
            failSession(error.localizedDescription)
            stopDaemon()
        }
    }

    @MainActor
    private func engineOutputEnded() {
        do {
            try outputStream.finish()
        } catch {
            parakeetLog.error("Speech engine output ended mid-message: \(error.localizedDescription, privacy: .public)")
        }
        if liveSessionID != nil { failSession("Dictation stopped before the transcript was ready. Try again.") }
        stopUnresponsiveEngine()
    }

    /// A crashed engine closes its output and socket a moment before its exit is reported, and
    /// stopping it in that moment cancels the restart the termination handler schedules. So this
    /// waits, then stops the engine only if that same process is still running.
    @MainActor
    private func stopUnresponsiveEngine() {
        guard let process = lifecycleLock.withLock({ daemonProcess }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.unresponsiveEngineGrace) { [weak self] in
            guard let self, self.lifecycleLock.withLock({ self.daemonProcess }) === process, process.isRunning else { return }
            parakeetLog.warning("Speech engine stopped answering but is still running; stopping it")
            self.stopDaemon()
        }
    }

    static let unresponsiveEngineGrace: TimeInterval = 2

    @MainActor
    private func completeSession(_ event: TranscriptEvent) {
        dispatchPrecondition(condition: .onQueue(.main))
        let raw = event.text ?? ""
        let delivery = CommandTranscriptDelivery.decide(
            event: event, commandMode: take?.kind == .command,
            replacements: PhraseReplacementStore.shared.rules, bundleID: activeAppAtRecordingStart?.bundleId ?? "",
            vocabulary: VocabularyStore.shared.entries
        )
        switch delivery {
        case .command(let corrected):
            guard AppSettings.shared.actionsEnabled, take?.phase != .cancelling else {
                speculation.end(sessionID: event.sessionID)
                return finishSession()
            }
            lastRawTranscription = raw
            lastTranscription = corrected
            canUndoTextChanges = false
            // A command may type or move focus without the user touching a key.
            continuation.clear()
            let handoff = speculation.takeHandoff(sessionID: event.sessionID)
            AgentSessionController.shared.handleCommand(corrected, handoff: handoff, recordingPID: activeAppAtRecordingStart?.processIdentifier)
            sessionStatus = "Working on it…"
            publishOutcome(.command)
            return finishSession()
        case .failure(let message):
            lastRawTranscription = raw
            lastTranscription = raw
            canUndoTextChanges = false
            return failSession(message)
        case .empty:
            sessionStatus = "No speech detected"
            publishOutcome(.noSpeech)
            return finishSession()
        case .ignored:
            lastRawTranscription = raw
            lastTranscription = raw
            canUndoTextChanges = false
            sessionStatus = "Nothing to do"
            publishOutcome(.ignored)
            return finishSession()
        case .dictation: break
        }
        let partial = event.isPartial && !raw.isEmpty
        let microphoneLost = event.captureLost == true
        let transcriptionMilliseconds = stopRequestedAt.map { Int((ContinuousClock.now - $0) / .milliseconds(1)) }
        if let transcriptionMilliseconds {
            parakeetLog.info("Take transcribed: \(self.recordingDuration, format: .fixed(precision: 1), privacy: .public) s of audio, \(transcriptionMilliseconds, privacy: .public) ms from stop to text")
        }
        let processedText = raw.isEmpty
            ? ""
            : processTranscription(
                raw, isPartial: partial, microphoneLost: microphoneLost, transcriptionMilliseconds: transcriptionMilliseconds
            )
        if partial {
            parakeetLog.warning("Partial transcript: \(event.failedSegments ?? 0, privacy: .public) failed segments, \(event.droppedSamples ?? 0, privacy: .public) dropped samples, engine message: \(event.message ?? "none", privacy: .private)")
        } else if event.status == "error" || (event.isPartial && raw.isEmpty) {
            return failSession(
                microphoneLost ? TakeCompletionNotice.microphoneLostWithNothingHeard : event.message ?? "Transcription failed."
            )
        } else if raw.isEmpty {
            publishOutcome(.noSpeech)
        }
        let notice = TakeCompletionNotice.resolve(
            isPartial: partial, processedText: processedText, microphoneLost: microphoneLost
        )
        sessionStatus = notice.statusText
        if let detail = notice.settingsDetail { lastUserFacingError = detail }
        finishSession()
    }

    @MainActor
    private func publishOutcome(_ outcome: TranscriptOutcome) {
        lastOutcome = TranscriptOutcomeEvent(outcome)
    }

    @MainActor
    private func processTranscription(
        _ text: String, isPartial: Bool, microphoneLost: Bool, transcriptionMilliseconds: Int?
    ) -> String {
        let appInfo = activeAppAtRecordingStart ?? (name: "Unknown", bundleId: "", processIdentifier: nil)
        let processedText = TranscriptTextProcessor.process(
            text, removeFillers: settings.fillerWordRemovalEnabled,
            replacements: PhraseReplacementStore.shared.rules, bundleID: appInfo.bundleId,
            spokenCommands: settings.spokenCorrectionsEnabled,
            spokenFormatting: settings.spokenFormattingEnabled,
            vocabulary: VocabularyStore.shared.entries
        )
        lastRawTranscription = text
        lastTranscription = processedText
        canUndoTextChanges = text != processedText

        let duration = recordingDuration

        let record = TranscriptionRecord(
            text: processedText,
            durationSeconds: duration,
            activeAppName: appInfo.name,
            activeAppBundleId: appInfo.bundleId,
            rawText: text,
            isPartial: isPartial,
            transcriptionMilliseconds: transcriptionMilliseconds
        )

        UsageStatsStore.shared.record(
            wordCount: record.wordCount, durationSeconds: duration, transcriptionMilliseconds: transcriptionMilliseconds
        )

        let outputDecision = OutputRouting.decision(
            keepOnClipboardAfterPaste: settings.clipboardCopyEnabled,
            autoPasteEnabled: settings.autoPasteEnabled,
            saveHistoryEnabled: settings.saveHistoryEnabled
        )

        if outputDecision.shouldSaveHistory {
            HistoryStore.shared.addRecord(record)
        }

        if outputDecision.shouldCopyToClipboard && !processedText.isEmpty {
            let target = appInfo.processIdentifier
            let pasteText = outputDecision.shouldAutoPaste && settings.continueDictationEnabled
                ? continuation.joined(processedText, processIdentifier: target, inputRevision: UserInputActivity.shared.revision)
                : processedText
            PasteService.shared.deliverText(
                processedText,
                pasteText: pasteText,
                decision: outputDecision,
                targetProcessIdentifier: target,
                onDelivered: { [weak self] delivery in
                    // Read before hopping, so a key pressed in between still counts as later input.
                    let inputRevision = UserInputActivity.shared.revision
                    Task { @MainActor [weak self] in
                        self?.noteInsertion(delivery, text: pasteText, processIdentifier: target, inputRevision: inputRevision)
                        self?.publishOutcome(
                            .forDictation(delivery: delivery, isPartial: isPartial, microphoneLost: microphoneLost)
                        )
                    }
                }
            )
        } else if processedText.isEmpty {
            publishOutcome(.noSpeech)
        } else {
            publishOutcome(microphoneLost ? .microphoneLost : isPartial ? .partial : .done)
        }
        return processedText
    }

    /// Remembers a paste that landed so the next dictation can continue it; anything else ends
    /// the run, because the text did not go where the last one did.
    @MainActor
    private func noteInsertion(_ delivery: PasteDelivery, text: String, processIdentifier: pid_t?, inputRevision: UInt64) {
        guard delivery == .pasted, let processIdentifier else {
            continuation.clear()
            return
        }
        continuation.record(text: text, processIdentifier: processIdentifier, inputRevision: inputRevision)
    }

    /// Pastes the most recent transcript into `processIdentifier` again and puts the clipboard
    /// back as it was.
    @MainActor
    func pasteLastTranscription(into processIdentifier: pid_t) {
        let text = lastTranscription
        guard !text.isEmpty else { return }
        PasteService.shared.deliverText(
            text,
            decision: OutputRouting.pasteLast,
            targetProcessIdentifier: processIdentifier,
            onDelivered: { [weak self] delivery in
                let inputRevision = UserInputActivity.shared.revision
                Task { @MainActor [weak self] in
                    self?.noteInsertion(delivery, text: text, processIdentifier: processIdentifier, inputRevision: inputRevision)
                    self?.sessionStatus = delivery == .pasted ? "Pasted last transcript" : "Last transcript copied"
                }
            }
        )
    }

    @MainActor
    private func finishSession() {
        completionTimeout?.cancel()
        completionTimeout = nil
        stopRequestedAt = nil
        endSpeculation()
        if let sessionID = liveSessionID {
            endInterimTranscripts(sessionID: sessionID)
            take = nil
        }
        recordingStartTime = nil
        activeAppAtRecordingStart = nil
        settings.isRecording = false
        if daemonState == .recording || daemonState == .transcribing { daemonState = .idle }
        resetIdleTimer()
    }

    @MainActor
    private func failSession(_ message: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        sessionStatus = "Transcription failed"
        lastUserFacingError = message
        if liveSessionID != nil { publishOutcome(.failed) }
        finishSession()
    }

    static func completionTimeout(forRecordingDuration duration: TimeInterval) -> TimeInterval {
        min(max(20, duration * 2), 300)
    }

    @MainActor
    private func armCompletionTimeout(sessionID: String) {
        completionTimeout?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.liveSessionID == sessionID else { return }
            self.failSession("Transcription took too long. Try again.")
            self.stopDaemon()
        }
        completionTimeout = task
        let deadline = Self.completionTimeout(forRecordingDuration: recordingDuration)
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline, execute: task)
    }

    func undoLastTextChanges() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard canUndoTextChanges else { return }
        lastTranscription = lastRawTranscription
        canUndoTextChanges = false
        PasteService.shared.copyToClipboard(lastTranscription)
        sessionStatus = "Original transcript restored and copied"
    }

    /// Blocks any further engine starts for the rest of the process lifetime. Call as the first
    /// step of app shutdown.
    func beginShutdown() {
        lifecycleLock.withLock { isShuttingDown = true }
    }

    func cleanupAndWait() async {
        beginShutdown()
        await stopDaemonAndWait()
        try? FileManager.default.removeItem(atPath: settings.socketPath)
        try? FileManager.default.removeItem(atPath: settings.pidFilePath)
    }

    func forceKillDaemonForExit() {
        beginShutdown()
        guard let process = lifecycleLock.withLock({ daemonProcess }), process.isRunning else { return }
        let pid = process.processIdentifier
        parakeetLog.error("Shutdown deadline exceeded; force-killing speech engine pid \(pid)")
        kill(pid, SIGKILL)
    }

    private func ensureRuntimeDirectory() throws {
        let directory = AppReadiness.runtimeFilesDirectory()
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let probeURL = directory.appendingPathComponent(".runtime-probe")
            try Data("ok".utf8).write(to: probeURL)
            try? fileManager.removeItem(at: probeURL)
        } catch {
            let detail = "Superkeet could not prepare its runtime directory at \(directory.path). \(error.localizedDescription)"
            Task { @MainActor in
                await self.publishStartupFailure(detail, diagnostics: nil)
            }
            throw NSError(domain: "ParakeetService", code: 4, userInfo: [
                NSLocalizedDescriptionKey: detail
            ])
        }
    }

    private func waitForDaemonReadiness(process: Process) async throws {
        let launched = ContinuousClock.now
        let deadline = launched + .nanoseconds(Int64(Self.startupTimeoutNanoseconds))

        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: settings.socketPath) {
                if try await probeSocketReadiness() {
                    return
                }
            }

            if !process.isRunning {
                parakeetLog.error("Engine exited during startup with code \(process.terminationStatus, privacy: .public)")
                let detail = "Dictation couldn't start. Try again."
                let diagnostics = await MainActor.run { self.recentStderrExcerpt() }
                await publishStartupFailure(detail, diagnostics: diagnostics)
                throw NSError(domain: "ParakeetService", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: detail
                ])
            }

            await MainActor.run {
                self.startupStatusDetail = self.derivedStartupStatus()
            }

            try await Task.sleep(for: Self.startupPollInterval(elapsed: ContinuousClock.now - launched))
        }

        let detail = "Dictation took more than \(Self.startupTimeoutNanoseconds / 1_000_000_000) seconds to start."
        let diagnostics = await MainActor.run { self.recentStderrExcerpt() }
        await publishStartupFailure(detail, diagnostics: diagnostics)
        throw NSError(domain: "ParakeetService", code: 6, userInfo: [
            NSLocalizedDescriptionKey: detail
        ])
    }

    private func probeSocketReadiness() async throws -> Bool {
        let timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        let response = Self.sendSocketCommandSynchronously(
            "status",
            socketPath: settings.socketPath,
            timeout: timeout
        ).response
        guard let reply = EngineReply(decoding: response), reply.isOK else { return false }
        guard let version = reply.protocolVersion, Self.supportedProtocolVersions.contains(version) else {
            parakeetLog.error("Engine protocol \(reply.protocolVersion ?? -1, privacy: .public) is not supported")
            throw TranscriptProtocolError.unsupportedEngine
        }
        await MainActor.run {
            self.daemonProtocolVersion = version
            self.engineFavoursVocabulary = reply.favoursVocabulary
        }
        parakeetLog.info("Speech engine ready with protocol \(version)")
        return true
    }

    @MainActor
    private func publishStartupFailure(_ detail: String, diagnostics: String?) async {
        let message = diagnostics.map { "\(detail)\n\n\($0)" } ?? detail
        lastUserFacingError = message
        lastDiagnosticsSummary = diagnostics
        startupStatusDetail = "Startup failed"
        settings.runtimeIssue = message
    }

    @MainActor
    private func appendStderr(_ text: String) {
        stderrBuffer += text
        let lines = stderrBuffer.components(separatedBy: .newlines)
        if lines.count > 25 {
            stderrBuffer = lines.suffix(25).joined(separator: "\n")
        }
        startupStatusDetail = derivedStartupStatus()
    }

    @MainActor
    private func recentStderrExcerpt() -> String? {
        let trimmed = stderrBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return "Parakeet stderr:\n\(trimmed)"
    }

    @MainActor
    private func derivedStartupStatus() -> String {
        let stderr = stderrBuffer.lowercased()
        if stderr.contains("ready. waiting for commands") {
            return "Ready"
        }
        if stderr.contains("listening on socket") {
            return "Almost ready"
        }
        if stderr.contains("loading parakeet model") {
            return "Loading model"
        }
        if stderr.contains("silero") {
            return "Loading VAD"
        }
        return "Starting"
    }

    private func terminateProcess(pid: pid_t) async {
        guard kill(pid, 0) == 0 else { return }
        kill(pid, SIGTERM)
        try? await Task.sleep(for: .milliseconds(500))
        if kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func terminateRunningProcess(_ process: Process) async {
        guard process.isRunning else { return }

        process.terminate()
        if await waitForProcessToExit(process, timeoutNanoseconds: 2_000_000_000) {
            return
        }

        let pid = process.processIdentifier
        if kill(pid, 0) == 0 {
            kill(pid, SIGKILL)
            _ = await waitForProcessToExit(process, timeoutNanoseconds: 1_000_000_000)
        }
    }

    private func waitForProcessToExit(_ process: Process, timeoutNanoseconds: UInt64) async -> Bool {
        let deadline = ContinuousClock.now + .nanoseconds(Int64(timeoutNanoseconds))

        while process.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }

        return !process.isRunning
    }

    @MainActor
    private func scheduleAutoRestart(afterUnexpectedExitOf process: Process) {
        guard let delay = autoRestartPolicy.nextDelay() else {
            settings.runtimeIssue = "Dictation keeps stopping. Open Settings > Advanced > Troubleshooting for details."
            startupStatusDetail = "Restart paused"
            return
        }

        parakeetLog.info("Speech engine exited unexpectedly (code \(process.terminationStatus, privacy: .public)). Restarting in \(Int(delay), privacy: .public)s...")
        settings.runtimeIssue = "Dictation stopped unexpectedly. Restarting in \(Int(delay))s…"

        autoRestartTask?.cancel()
        autoRestartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            do {
                try await self?.startDaemon()
                await MainActor.run {
                    self?.settings.runtimeIssue = nil
                }
            } catch {
                await MainActor.run {
                    self?.settings.runtimeIssue = "Couldn't restart dictation: \(error.localizedDescription)"
                }
            }
        }
    }

    private func isExpectedParakeetProcess(pid: pid_t) -> Bool {
        guard let executablePath = processExecutablePath(pid: pid) else { return false }
        return StaleEngineMatcher.isOurEngine(
            executablePath: executablePath,
            arguments: ProcessArguments.arguments(of: pid) ?? [],
            expectedBinary: settings.parakeetBinaryPath,
            socketPath: settings.socketPath
        )
    }

    private func processExecutablePath(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard result > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }

    private func diagnosticSummary(readiness: AppReadinessReport) -> String {
        let diagnostics = readiness.diagnostics
        let microphoneStatus: String
        switch diagnostics.microphoneStatus {
        case .authorized: microphoneStatus = "authorized"
        case .denied: microphoneStatus = "denied"
        case .restricted: microphoneStatus = "restricted"
        case .notDetermined: microphoneStatus = "not determined"
        @unknown default: microphoneStatus = "unknown"
        }

        let deviceSummary = diagnostics.availableInputDeviceNames.isEmpty
            ? "none"
            : diagnostics.availableInputDeviceNames.joined(separator: ", ")

        return """
        Diagnostics:
        - Microphone: \(microphoneStatus)
        - Engine binary: \(diagnostics.engineBinaryExists ? "found" : "missing")
        - Speech model: \(diagnostics.modelInstalled ? "installed" : "not downloaded") at \(settings.effectiveModelDirectory)
        - Runtime directory: \(diagnostics.runtimeDirectoryWritable ? "writable" : "not writable") at \(diagnostics.runtimeDirectory.path)
        - Available input devices: \(deviceSummary)
        """
    }
}

private extension NSLock {
    func withLock<T>(_ work: () -> T) -> T {
        lock()
        defer { unlock() }
        return work()
    }
}
