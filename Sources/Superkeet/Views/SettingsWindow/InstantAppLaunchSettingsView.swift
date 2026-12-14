import SwiftUI

struct InstantAppLaunchSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var coordinator = SpeculativeLaunchCoordinator.shared

    @State private var availability: PartialTranscriptAvailability?
    @State private var recognizerName: String?
    @State private var installing = false
    @State private var installError: String?

    var body: some View {
        Section {
            Toggle(isOn: $settings.instantAppLaunchEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Start actions while speaking")
                    Text("“Open Notes and…” opens Notes as soon as the name is heard, without waiting for you to finish or approving it first. Only installed apps can be opened or switched to.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!settings.actionsEnabled || settings.isActionSessionActive)

            if settings.instantAppLaunchEnabled {
                Toggle("Open websites and search while speaking", isOn: $settings.earlyNavigationEnabled)
                Toggle("Create documents and type while speaking", isOn: $settings.earlyEditsEnabled)
            }
            statusRow
        } header: {
            Text("Early actions")
        } footer: {
            Text("App launches use partial speech. Choose whether navigation and edits can start early too. These actions can take effect before you finish speaking. Stop All cannot undo them.")
        }
        .task(id: settings.actionsEnabled) { await refreshAvailability() }
        .task(id: ParakeetService.shared.daemonProtocolVersion) { await refreshAvailability() }
        .onChange(of: settings.instantAppLaunchEnabled) { _, enabled in
            if enabled { Task { await SpeculativeLaunchCoordinator.shared.prepare() } }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: statusSymbol)
                .foregroundStyle(statusColor)
            VStack(alignment: .leading, spacing: 4) {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if availability == .assetsNotInstalled {
                    Button(installing ? "Downloading…" : "Download Speech Model") {
                        installing = true
                        installError = nil
                        Task {
                            defer { installing = false }
                            do {
                                try await coordinator.installAssets()
                            } catch {
                                installError = error.localizedDescription
                            }
                            await refreshAvailability()
                        }
                    }
                    .controlSize(.small)
                    .disabled(installing || !settings.instantAppLaunchEnabled)
                }
                if let installError {
                    Text(installError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var statusText: String {
        guard settings.actionsEnabled else { return "Turn on Actions Mode to use instant launches." }
        guard settings.instantAppLaunchEnabled else { return "Off. Apps open only after the full command is transcribed and approved." }
        guard settings.actionApprovalPolicy != .alwaysAsk else {
            return "Paused while Ask Before Every Tool is on. Apps open after you approve them."
        }
        guard let availability else { return "Checking the speech recogniser…" }
        if let message = availability.userFacingMessage { return message }
        let via = recognizerName.map { " Interim text comes from \($0)." } ?? ""
        return "Ready. Apps open about a second after you say their name.\(via)"
    }

    private var isActive: Bool {
        settings.actionsEnabled && settings.instantAppLaunchEnabled && settings.actionApprovalPolicy != .alwaysAsk
    }

    private var statusSymbol: String {
        guard isActive, let availability else { return "info.circle" }
        return availability.isAvailable ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
    }

    private var statusColor: Color {
        guard isActive, let availability else { return .secondary }
        return availability.isAvailable ? .green : .orange
    }

    private func refreshAvailability() async {
        guard settings.actionsEnabled else { return }
        availability = await coordinator.availability()
        recognizerName = await coordinator.recognizerName()
    }
}
