import SwiftUI

struct ConversationView: View {
    @EnvironmentObject private var store: AppStore
    let initialSession: AgentSession
    var skipInitialFetch: Bool = false

    @State private var draft: String = ""
    @FocusState private var composerFocused: Bool

    private var session: AgentSession {
        store.activeSession ?? initialSession
    }

    private let quickPrompts = [
        "Continue",
        "Summarize current progress",
        "Run tests and verify",
        "Stop and explain next steps",
    ]

    var body: some View {
        VStack(spacing: 0) {
            if let hint = session.controlHint, !session.controllable {
                HStack(spacing: 8) {
                    Image(systemName: "eye.fill")
                        .foregroundStyle(.blue)
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.blue.opacity(0.08))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if store.isLoadingConversation && store.entries.isEmpty {
                            HStack {
                                Spacer()
                                ProgressView("Loading transcript…")
                                    .padding(.top, 40)
                                Spacer()
                            }
                        } else if store.entries.isEmpty {
                            Text("No messages yet. Send a prompt below to control \(session.agent.displayName).")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 40)
                        } else {
                            ForEach(store.entries) { entry in
                                EntryBubbleView(entry: entry, agentTint: session.agent.tint)
                                    .id(entry.id)
                            }
                        }

                        if !store.streamingBuffer.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    ProgressView().scaleEffect(0.7)
                                    Text("Streaming…")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                Text(store.streamingBuffer)
                                    .font(.callout)
                                    .textSelection(.enabled)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                            .id("streaming-tail")
                        }

                        if let err = store.conversationError {
                            Label(err, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                                .id("error-tail")
                        }

                        Color.clear.frame(height: 8).id("bottom-anchor")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .onChange(of: store.entries.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
                .onChange(of: store.streamingBuffer) { _, _ in
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
            }

            Divider()
            composerBar
        }
        .navigationTitle(session.title.isEmpty ? session.agent.displayName : session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 8) {
                    if session.status == .running {
                        Button(role: .destructive) {
                            Task { await store.cancelActiveRun() }
                        } label: {
                            Label("Stop", systemImage: "stop.circle.fill")
                                .foregroundStyle(.red)
                        }
                    } else {
                        Button {
                            Task { await store.openSession(session) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
        }
        .task {
            if !skipInitialFetch {
                await store.openSession(initialSession)
            }
        }
        .onDisappear {
            Task { await store.closeActiveSession() }
        }
    }

    private var composerBar: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickPrompts, id: \.self) { chip in
                        Button(chip) {
                            draft = chip
                        }
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message \(session.agent.displayName)…", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                    .focused($composerFocused)

                if session.status == .running {
                    Button {
                        Task { await store.cancelActiveRun() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.red, in: Circle())
                    }
                } else {
                    Button {
                        let text = draft
                        draft = ""
                        composerFocused = false
                        Task { await store.sendPrompt(text) }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(
                                draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? Color.gray.opacity(0.4)
                                    : session.agent.tint,
                                in: Circle()
                            )
                    }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .background(.bar)
    }
}

private struct EntryBubbleView: View {
    let entry: TranscriptEntry
    let agentTint: Color

    @State private var expanded = false

    var body: some View {
        switch entry.kind {
        case .user:
            HStack {
                Spacer(minLength: 44)
                Text(entry.text)
                    .font(.callout)
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(agentTint, in: RoundedRectangle(cornerRadius: 16))
            }

        case .assistant:
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    if let model = entry.model, !model.isEmpty {
                        Text(model)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Text(LocalizedStringKey(entry.text))
                        .font(.callout)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                .contextMenu {
                    Button {
                        UIPasteboard.general.string = entry.text
                    } label: {
                        Label("Copy Response", systemImage: "doc.on.doc")
                    }
                }
                Spacer(minLength: 24)
            }

        case .thinking:
            DisclosureGroup(isExpanded: $expanded) {
                Text(entry.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.top, 4)
            } label: {
                Label("Reasoning", systemImage: "brain.head.profile")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemFill).opacity(0.6), in: RoundedRectangle(cornerRadius: 12))

        case .toolCall, .toolResult, .fileChange:
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 6) {
                    if let args = entry.toolArgs, !args.isEmpty {
                        Text(args)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
                    }
                    if let output = entry.toolOutput, !output.isEmpty {
                        Text(output)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(.top, 6)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: toolIcon)
                        .font(.caption)
                        .foregroundStyle(toolColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.toolName ?? "Tool")
                            .font(.caption.weight(.semibold))
                        Text(entry.text)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if let status = entry.status {
                        Text(status)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(toolColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

        case .system, .error:
            HStack {
                Spacer()
                Text(entry.text)
                    .font(.caption)
                    .foregroundStyle(entry.kind == .error ? .red : .secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        (entry.kind == .error ? Color.red : Color.secondary).opacity(0.12),
                        in: Capsule()
                    )
                Spacer()
            }
        }
    }

    private var toolIcon: String {
        switch entry.kind {
        case .fileChange: return "doc.badge.gearshape"
        case .toolResult: return "checkmark.rectangle"
        default: return "wrench.and.screwdriver.fill"
        }
    }

    private var toolColor: Color {
        switch entry.kind {
        case .fileChange: return .purple
        case .toolResult: return .teal
        default: return .indigo
        }
    }
}
