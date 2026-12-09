import SwiftUI

struct ConversationView: View {
    @EnvironmentObject private var store: AppStore
    let initialSession: AgentSession
    var skipInitialFetch: Bool = false

    @State private var draft: String = ""
    @State private var showJumpToBottom = false
    @FocusState private var composerFocused: Bool

    private var session: AgentSession {
        store.activeSession ?? initialSession
    }

    private struct QuickChip: Identifiable {
        let id = UUID()
        let title: String
        let icon: String
        let prompt: String
    }

    private let quickChips: [QuickChip] = [
        QuickChip(title: "Continue", icon: "play.fill", prompt: "Continue"),
        QuickChip(title: "Summarize", icon: "text.justify.left", prompt: "Summarize current progress"),
        QuickChip(title: "Run Tests", icon: "checkmark.seal.fill", prompt: "Run tests and verify"),
        QuickChip(title: "Next Steps", icon: "list.bullet.clipboard", prompt: "Stop and explain next steps"),
    ]

    var body: some View {
        VStack(spacing: 0) {
            agentHeaderStrip

            if !store.connectionState.isConnected {
                HStack(spacing: 8) {
                    if case .connecting = store.connectionState {
                        ProgressView().scaleEffect(0.75)
                        Text("Reconnecting E2E tunnel…")
                            .font(.caption.weight(.medium))
                    } else {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text("Connection dropped")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Button("Reconnect") {
                            Haptics.impact(.medium)
                            Task { await store.reconnectIfNeeded() }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12))
            }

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

            ZStack(alignment: .bottomTrailing) {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if store.isLoadingConversation && store.entries.isEmpty {
                                VStack(spacing: 12) {
                                    ProgressView()
                                    Text("Decrypting & loading transcript…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.top, 56)
                            } else if store.entries.isEmpty {
                                emptyTranscriptView
                            } else {
                                ForEach(store.entries) { entry in
                                    EntryBubbleView(entry: entry, agent: session.agent)
                                        .id(entry.id)
                                }
                            }

                            if !store.streamingBuffer.isEmpty {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 6) {
                                        Image(systemName: session.agent.iconName)
                                            .font(.caption2)
                                            .foregroundStyle(session.agent.tint)
                                        Text("\(session.agent.displayName) · Streaming")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    RichMessageView(text: store.streamingBuffer)
                                }
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                                .id("streaming-tail")
                            } else if session.status == .running {
                                TypingIndicatorView(
                                    tint: session.agent.tint,
                                    label: "\(session.agent.displayName) is working…"
                                )
                                .id("typing-tail")
                            }

                            if let err = store.conversationError {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.red)
                                    Text(err)
                                        .font(.caption)
                                        .foregroundStyle(.red)
                                        .textSelection(.enabled)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.red.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                                .id("error-tail")
                            }

                            Color.clear
                                .frame(height: 10)
                                .id("bottom-anchor")
                                .onAppear { showJumpToBottom = false }
                                .onDisappear { showJumpToBottom = true }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: store.entries.count) { _, _ in
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("bottom-anchor", anchor: .bottom)
                        }
                    }
                    .onChange(of: store.streamingBuffer) { _, _ in
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if showJumpToBottom && !store.entries.isEmpty {
                            Button {
                                Haptics.impact(.light)
                                withAnimation(.spring(duration: 0.25)) {
                                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                                }
                            } label: {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title2)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, session.agent.tint)
                                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                            }
                            .padding(.trailing, 14)
                            .padding(.bottom, 12)
                            .transition(.scale.combined(with: .opacity))
                        }
                    }
                }
            }

            Divider()
            composerBar
        }
        .navigationTitle(session.title.isEmpty ? session.agent.displayName : session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 10) {
                    if session.status == .running {
                        Button(role: .destructive) {
                            Haptics.notify(.warning)
                            Task { await store.cancelActiveRun() }
                        } label: {
                            Label("Stop", systemImage: "stop.circle.fill")
                                .foregroundStyle(.red)
                        }
                    } else {
                        Button {
                            Haptics.impact(.light)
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

    private var agentHeaderStrip: some View {
        HStack(spacing: 8) {
            Label(session.agent.displayName, systemImage: session.agent.iconName)
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(session.agent.tint.opacity(0.15), in: Capsule())
                .foregroundStyle(session.agent.tint)

            Label(session.shortCwd, systemImage: "folder.fill")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            HStack(spacing: 4) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(session.status.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var statusColor: Color {
        switch session.status {
        case .running: return .orange
        case .idle: return .green
        case .waitingInput: return .blue
        case .error: return .red
        }
    }

    private var emptyTranscriptView: some View {
        VStack(spacing: 12) {
            Image(systemName: session.agent.iconName)
                .font(.system(size: 38))
                .foregroundStyle(session.agent.tint)
                .padding(14)
                .background(session.agent.tint.opacity(0.12), in: Circle())
            Text("Ready to control \(session.agent.displayName)")
                .font(.subheadline.weight(.semibold))
            Text("Send a prompt below or tap a quick action chip to continue this session.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
    }

    private var composerBar: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickChips) { chip in
                        Button {
                            Haptics.selection()
                            draft = chip.prompt
                        } label: {
                            Label(chip.title, systemImage: chip.icon)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message \(session.agent.displayName)…", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .focused($composerFocused)

                if session.status == .running {
                    Button {
                        Haptics.notify(.warning)
                        Task { await store.cancelActiveRun() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.red, in: Circle())
                    }
                } else {
                    let isEmpty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Button {
                        Haptics.impact(.medium)
                        let text = draft
                        draft = ""
                        composerFocused = false
                        Task { await store.sendPrompt(text) }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(
                                isEmpty ? Color.gray.opacity(0.35) : session.agent.tint,
                                in: Circle()
                            )
                    }
                    .disabled(isEmpty)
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
    let agent: AgentKind

    @State private var expanded = false
    @State private var copied = false

    private var formattedTime: String? {
        guard let ms = entry.timestampMs, ms > 0 else { return nil }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        return date.formatted(date: .omitted, time: .shortened)
    }

    var body: some View {
        switch entry.kind {
        case .user:
            HStack {
                Spacer(minLength: 42)
                VStack(alignment: .trailing, spacing: 4) {
                    RichMessageView(text: entry.text, isUserBubble: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(agent.tint.gradient, in: RoundedRectangle(cornerRadius: 18))

                    if let formattedTime {
                        Text(formattedTime)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.trailing, 4)
                    }
                }
            }

        case .assistant:
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: agent.iconName)
                    .font(.caption)
                    .foregroundStyle(agent.tint)
                    .frame(width: 24, height: 24)
                    .background(agent.tint.opacity(0.14), in: Circle())
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    RichMessageView(text: entry.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color.primary.opacity(0.05), lineWidth: 1)
                        )
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = entry.text
                                Haptics.notify(.success)
                            } label: {
                                Label("Copy Response", systemImage: "doc.on.doc")
                            }
                        }

                    HStack(spacing: 8) {
                        if let model = entry.model, !model.isEmpty {
                            Text(model)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        if let formattedTime {
                            Text(formattedTime)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Button {
                            UIPasteboard.general.string = entry.text
                            Haptics.notify(.success)
                            withAnimation { copied = true }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                withAnimation { copied = false }
                            }
                        } label: {
                            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(copied ? .green : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 4)
                }
                Spacer(minLength: 16)
            }

        case .thinking:
            DisclosureGroup(isExpanded: $expanded) {
                Text(entry.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.top, 6)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain.head.profile")
                        .font(.caption)
                        .foregroundStyle(.purple)
                    Text("Reasoning")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !expanded {
                        Text(entry.text)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.purple.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.purple.opacity(0.14), lineWidth: 1)
            )

        case .toolCall, .toolResult, .fileChange:
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 8) {
                    if let args = entry.toolArgs, !args.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("INPUT")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                            Text(args)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    if let output = entry.toolOutput, !output.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.kind == .fileChange ? "DIFF" : "OUTPUT")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                            if entry.kind == .fileChange {
                                DiffHighlightView(diff: output)
                            } else {
                                Text(output)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: toolIcon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(toolColor)
                        .frame(width: 24, height: 24)
                        .background(toolColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.toolName ?? "Tool")
                            .font(.caption.weight(.semibold))
                        Text(entry.text)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if let status = entry.status, !status.isEmpty {
                        Text(status)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(toolColor.opacity(0.12), in: Capsule())
                            .foregroundStyle(toolColor)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(toolColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(toolColor.opacity(0.14), lineWidth: 1)
            )

        case .system, .error:
            HStack {
                Spacer()
                Label(entry.text, systemImage: entry.kind == .error ? "exclamationmark.octagon.fill" : "info.circle.fill")
                    .font(.caption)
                    .foregroundStyle(entry.kind == .error ? .red : .secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        (entry.kind == .error ? Color.red : Color.secondary).opacity(0.10),
                        in: Capsule()
                    )
                Spacer()
            }
        }
    }

    private var toolIcon: String {
        if entry.kind == .fileChange { return "doc.badge.gearshape.fill" }
        let name = (entry.toolName ?? "").lowercased()
        if name.contains("shell") || name.contains("command") || name.contains("bash") {
            return "terminal.fill"
        }
        if name.contains("read") || name.contains("view") || name.contains("grep") || name.contains("find") {
            return "doc.text.magnifyingglass"
        }
        if name.contains("edit") || name.contains("write") {
            return "pencil.and.outline"
        }
        if name.contains("web") || name.contains("search") {
            return "globe"
        }
        if entry.kind == .toolResult {
            return "checkmark.rectangle.fill"
        }
        return "wrench.and.screwdriver.fill"
    }

    private var toolColor: Color {
        switch entry.kind {
        case .fileChange: return .purple
        case .toolResult: return .teal
        default: return .indigo
        }
    }
}
