import SwiftUI

struct ShowMeView: View {
    @ObservedObject var guide: ShowMeController
    var reply: ((String, UUID) -> Void)?
    private enum Mode: String, CaseIterable {
        case locate = "Find", action = "Action", visual = "Visible text"

        var help: String {
            switch self {
            case .locate: return "Highlights a control without clicking it."
            case .action: return "Review the highlighted control before making a change."
            case .visual: return "Scans one image of this window on your Mac. Text matches are highlights only."
            }
        }

        var placeholder: String {
            switch self {
            case .locate: return "Show me where to export"
            case .action: return "Fill the Name field with Ada"
            case .visual: return "Text on the screen"
            }
        }
    }
    @State private var mode = Mode.locate
    @State private var followUp = ""
    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        switch guide.state {
        case .idle: EmptyView()
        case .capturing, .searching:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Looking for controls…")
            }
        case .entry:
            VStack(alignment: .leading, spacing: 8) {
                Picker("Window request", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { choice in
                        Text(choice.rawValue).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: mode) { _, _ in
                    text = ""
                    editing = true
                }
                HStack {
                    TextField(mode.placeholder, text: $text)
                        .textFieldStyle(.roundedBorder)
                        .focused($editing)
                        .onSubmit(submit)
                        .accessibilityLabel(mode.rawValue)
                    Button(mode == .visual ? "Scan window" : mode == .action ? "Review…" : "Find", action: submit)
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .buttonStyle(.borderedProminent)
                }
                Text(mode == .action ? guide.hint ?? mode.help : mode.help)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .task { editing = true }
        case .message(let message):
            Text(message).fixedSize(horizontal: false, vertical: true)
        case .showing(let controls):
            VStack(alignment: .leading, spacing: 8) {
                if controls.count == 1, let control = controls.first {
                    selected(control, generation: guide.generation)
                } else {
                    choices(controls, generation: guide.generation)
                }
                if let reply { replyField(generation: guide.generation, send: reply) }
                if let hint = guide.hint {
                    Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func submit() {
        switch mode {
        case .locate: guide.submit(text)
        case .action: guide.submitAction(text)
        case .visual: guide.submitVisual(text)
        }
    }

    private func selected(_ control: ShowMeControl, generation: UUID) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(control.title, systemImage: control.menu == nil ? "scope" : "menubar.arrow.up.rectangle")
                .font(.system(size: 14, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            if control.isVisualHint {
                Text("Visible text only. Use the app directly.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if guide.canSwitch {
                    Button {
                        guard guide.generation == generation else { return }
                        guide.selectMatch(number: nil, expectedPID: nil)
                    } label: {
                        Label("Other match", systemImage: "arrow.left.arrow.right")
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
                if control.canRequestPress, let reply {
                    Button {
                        reply("Click it", generation)
                    } label: {
                        Label("Review click…", systemImage: "cursorarrow.click")
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .foregroundStyle(.white)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Review the highlighted control before pressing it")
                }
            }
        }
    }

    @ViewBuilder
    private func replyField(generation: UUID, send: @escaping (String, UUID) -> Void) -> some View {
        if guide.typingFollowUp {
            HStack {
                TextField("The other one, click it, wait…", text: $followUp)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Show Me follow-up")
                    .focused($editing)
                    .onSubmit { send(followUp, generation) }
                Button("Send") { send(followUp, generation) }
                    .disabled(followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { guide.editFollowUp(false, generation: generation) }
            }
            .task { editing = true }
        } else {
            Button {
                followUp = ""
                guide.editFollowUp(true, generation: generation)
            } label: {
                Label("Type a follow-up…", systemImage: "keyboard")
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
        }
    }

    private func choices(_ controls: [ShowMeControl], generation: UUID) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(controls.enumerated()), id: \.element.id) { index, control in
                Button {
                    guide.choose(control.id, generation: generation)
                } label: {
                    HStack(spacing: 9) {
                        Text("\(index + 1)")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(control.enabled ? Color.blue : Color.orange, in: Circle())
                        Text(control.title).lineLimit(2).multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "scope").foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Highlight this match without clicking it")
            }
            Text("Say or choose a number to highlight one match.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
