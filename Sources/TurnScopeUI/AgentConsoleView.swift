import SwiftUI
import TurnScope

/// The demo console: a conversation with a Stop button, each tool's cancellation class and outcome,
/// the side effects that really happened, and the exact history the next request will carry.
public struct AgentConsoleView: View {
    public enum Pane: String, CaseIterable, Identifiable, Sendable {
        case conversation = "Conversation"
        case nextRequest = "Next request"
        public var id: String { rawValue }
    }

    @State private var model: AgentConsoleModel
    @State private var pane: Pane
    @State private var draft = DemoScenario.firstPrompt
    private let autoStart: Bool
    private static let bottomID = "bottom"

    /// - Parameter model: owned by the caller (typically the `App`), so re-creating this view never
    ///   creates a second session.
    public init(model: AgentConsoleModel, autoStart: Bool, pane: Pane) {
        _model = State(initialValue: model)
        _pane = State(initialValue: pane)
        self.autoStart = autoStart
    }

    /// Kept from v2.0 so existing callers still compile. It builds a new model (and session) each time the
    /// view is initialized; prefer `init(model:autoStart:pane:)` with a model the app owns.
    @available(*, deprecated, message: "Pass a model your App owns: init(model:autoStart:pane:)")
    public init(options: ConsoleOptions, autoStart: Bool, pane: Pane, configuration: AgentSession.Configuration) {
        self.init(model: AgentConsoleModel(options: options, configuration: configuration), autoStart: autoStart, pane: pane)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Pane", selection: $pane) {
                    ForEach(Pane.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                LedgerCard(model: model)
                    .padding(.horizontal)
                    .padding(.bottom, 4)

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            switch pane {
                            case .conversation: conversation
                            case .nextRequest: NextRequestPane(messages: model.nextRequest, violations: model.violations)
                            }
                            Color.clear.frame(height: 1).id(Self.bottomID)
                        }
                        .padding()
                    }
                    .onChange(of: model.turns) {
                        // Keep the newest output in view while a turn streams.
                        if pane == .conversation, model.focusTurn == nil {
                            withAnimation { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                        }
                    }
                    .onChange(of: model.focusTurn) {
                        // A scripted scenario finished: bring the stopped turn's header into view.
                        if pane == .conversation, let turn = model.focusTurn {
                            withAnimation { proxy.scrollTo(turn, anchor: .top) }
                        }
                    }
                }
                composer
            }
            .navigationTitle("TurnScope")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .task {
            // A tool reported as `.outcomeUnknown` may still finish later; keep the ledger honest.
            while !Task.isCancelled {
                model.refreshLedger()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .task {
            if autoStart {
                model.autoStartOnce()
                draft = ""
            }
        }
    }

    @ViewBuilder private var conversation: some View {
        if model.turns.isEmpty {
            Text("Send the prompt, then tap Stop at any moment. Each tool reacts according to its class.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        ForEach(model.turns) { turn in
            TurnCard(turn: turn, isRunning: model.runningTurn == turn.id)
                .id(turn.id)
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("Message", text: $draft)
                .textFieldStyle(.roundedBorder)
            if model.isRunning {
                Button(role: .destructive) { model.stop() } label: {
                    Label("Stop", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else {
                Button {
                    model.send(draft)
                    draft = ""
                } label: {
                    Label("Send", systemImage: "arrow.up.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.allSatisfy(\.isWhitespace))
            }
        }
        .padding()
        .background(.bar)
    }
}

private struct LedgerCard: View {
    let model: AgentConsoleModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 14) {
                Label("Invites actually sent: \(model.invitesSent)", systemImage: "envelope")
                Label("Tables held: \(model.tablesHeld)", systemImage: "fork.knife")
            }
            .font(.footnote.weight(.medium).monospacedDigit())
            Text("Session \(model.isRunning ? "running a turn" : "idle") · \(model.turns.count) turn(s) · \(model.completedAfterAStop) completed after a Stop")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}

private struct TurnCard: View {
    let turn: TurnViewState
    let isRunning: Bool

    private var stopReason: StopReason? {
        if case .stopped(let reason)? = turn.outcome { return reason }
        return turn.stopReason
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(turn.id.description).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                OutcomeBadge(outcome: turn.outcome, stopReason: turn.stopReason, isRunning: isRunning)
            }
            Text(turn.prompt)
                .font(.subheadline.weight(.medium))
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
            ForEach(turn.items) { item in
                switch item {
                case .text(_, let text): Text(text).font(.subheadline)
                case .tool(let tool): ToolRow(tool: tool, stopReason: stopReason)
                }
            }
            if turn.textCutOff {
                Label("Cut off by Stop. Saved to the transcript, marked as interrupted.", systemImage: "scissors")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct OutcomeBadge: View {
    let outcome: TurnOutcome?
    let stopReason: StopReason?
    let isRunning: Bool

    var body: some View {
        Text(label)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch outcome {
        case .completed: return "COMPLETED"
        case .stopped(.userStopped): return "STOPPED BY USER"
        case .stopped(.superseded): return "REPLACED BY NEW MESSAGE"
        case .stopped(.turnDeadline): return "STOPPED · TIME LIMIT"
        case .stopped(.sessionClosed): return "STOPPED · SESSION CLOSED"
        case .failed: return "FAILED"
        case nil: return stopReason == nil ? (isRunning ? "RUNNING" : "QUEUED") : "STOPPING…"
        }
    }

    private var color: Color {
        switch outcome {
        case .completed: return .green
        case .stopped: return .orange
        case .failed: return .red
        case nil: return .blue
        }
    }
}

private struct ToolRow: View {
    let tool: ToolRowState
    let stopReason: StopReason?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "wrench.and.screwdriver").foregroundStyle(.secondary)
                Text(tool.name).font(.footnote.monospaced().weight(.semibold))
                EffectChip(effect: tool.effect)
                if tool.committed {
                    Text("COMMITTED").font(.caption2.weight(.bold)).foregroundStyle(.purple)
                }
                if tool.outcome == .notStarted {
                    Text("NOT RUN").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                }
                Spacer()
                if tool.outcome == nil { ProgressView().controlSize(.small) }
            }
            if let outcome = tool.outcome {
                Text(outcome.toolResultContent(stoppedBy: stopReason))
                    .font(.caption)
                    .foregroundStyle(outcome.isError ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(6)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct EffectChip: View {
    let effect: ToolEffect?

    var body: some View {
        Text(label)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    private var label: String {
        switch effect {
        case .pure: return "PURE"
        case .idempotent: return "IDEMPOTENT"
        case .sideEffecting: return "SIDE-EFFECT"
        case nil: return "UNKNOWN TOOL"
        }
    }

    private var color: Color {
        switch effect {
        case .pure: return .teal
        case .idempotent: return .indigo
        case .sideEffecting: return .pink
        case nil: return .gray
        }
    }
}

private struct NextRequestPane: View {
    let messages: [WireMessage]
    let violations: [WireViolation]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if messages.isEmpty {
                Text("No turns yet. After a turn ends, this shows every message and block the next request carries.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Label(
                    violations.isEmpty
                        ? "Every tool_use has a tool_result in the next message"
                        : "\(violations.count) request-shape violation(s)",
                    systemImage: violations.isEmpty ? "checkmark.seal.fill" : "xmark.octagon.fill"
                )
                .font(.footnote.weight(.semibold))
                .foregroundStyle(violations.isEmpty ? Color.green : Color.red)
            }
            ForEach(Array(messages.enumerated()), id: \.offset) { index, message in
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(index) · \(message.role.rawValue)").font(.caption.monospaced().weight(.bold))
                    ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in
                        Text(Self.describe(block))
                            .font(.caption.monospaced())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    static func describe(_ block: WireBlock) -> String {
        switch block {
        case .text(let text): return "text: \(text)"
        case .toolUse(let id, let name, let input): return "tool_use \(id) \(name) \(input)"
        case .toolResult(let id, let content, let isError):
            return "tool_result \(id)\(isError ? " (is_error)" : ""): \(content)"
        }
    }
}
