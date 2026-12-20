import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ConversationView: View {
    @EnvironmentObject private var store: AppStore
    let initialSession: AgentSession
    var skipInitialFetch: Bool = false

    @State private var draft: String = ""
    @State private var pendingAttachments: [PendingAttachment] = []
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var attachmentError: String? = nil
    @State private var showJumpToBottom = false
    @State private var showAllToolDetails = false
    @State private var didInitialScroll = false
    @State private var showInspectorSheet = false
    @State private var showWorkspaceExplorer = false
    @State private var workspaceInitialTab: WorkspaceExplorerSheet.ExplorerTab = .git
    @State private var liveGitStatus: GitStatusResult? = nil
    @State private var showNewSessionSheet = false
    @State private var newSessionAgent: AgentKind? = nil
    @State private var newSessionCwd: String? = nil
    @State private var pushedNewSession: AgentSession? = nil
    @State private var openedWebLink: WebLinkTarget? = nil
    @State private var openedWebMedia: InlineMediaRef? = nil
    @State private var openedFileLink: RemoteFileTarget? = nil
    @State private var selectableText: String? = nil
    @State private var scrollToBottomTrigger: Int = 0
    @FocusState private var composerFocused: Bool

    private var session: AgentSession {
        store.activeSession ?? initialSession
    }

    private var activeModel: String? {
        store.effectiveModel(for: session)
    }

    private var activeEffort: String? {
        store.effectiveEffort(for: session)
    }

    private var activePermissionMode: String? {
        store.effectivePermissionMode(for: session)
    }

    private var switchableSessions: [AgentSession] {
        store.sessions
            .filter { !($0.id == session.id && $0.agent == session.agent) }
            .sorted { lhs, rhs in
                let lp = lhs.status == .waitingInput ? 0 : (lhs.status == .running ? 1 : 2)
                let rp = rhs.status == .waitingInput ? 0 : (rhs.status == .running ? 1 : 2)
                if lp != rp { return lp < rp }
                return lhs.updatedAtMs > rhs.updatedAtMs
            }
            .prefix(10)
            .map { $0 }
    }

    private var sessionArtifactCount: Int {
        var count = 0
        for e in store.entries {
            if e.kind == .fileChange { count += 1 }
            else if e.toolName == "ImageGen" || e.toolName == "ImageView" || e.interaction?.artifactPath != nil { count += 1 }
        }
        return count
    }

    private var availableModels: [AgentModelOption] {
        store.availableModels(for: session.agent)
    }

    private var runtimeQuota: AgentQuotaInfo? {
        store.runtimeInfo(for: session.agent)?.quota
    }

    private enum DisplayItem: Identifiable {
        case single(TranscriptEntry)
        case toolGroup(id: String, items: [TranscriptEntry])

        var id: String {
            switch self {
            case let .single(e): return e.id
            case let .toolGroup(id, _): return id
            }
        }
    }

    /// Groups consecutive thinking/tool steps into a sleek collapsible pill when in Clean Mode.
    private var displayItems: [DisplayItem] {
        if showAllToolDetails {
            return store.entries.map { .single($0) }
        }
        var out: [DisplayItem] = []
        var bucket: [TranscriptEntry] = []

        func flushBucket() {
            guard !bucket.isEmpty else { return }
            let groupId = "group-\(bucket.first!.id)"
            out.append(.toolGroup(id: groupId, items: bucket))
            bucket.removeAll()
        }

        for entry in store.entries {
            switch entry.kind {
            case .thinking, .toolCall, .toolResult, .fileChange:
                bucket.append(entry)
            case .user, .assistant, .system, .error:
                flushBucket()
                out.append(.single(entry))
            }
        }
        flushBucket()
        return out
    }

    var body: some View {
        VStack(spacing: 0) {
            agentTelemetryHeader

            if !store.taskSteps.isEmpty || (session.status == .running && !(store.liveFocus ?? "").isEmpty) {
                TaskChecklistBanner(
                    steps: store.taskSteps,
                    liveFocus: store.liveFocus,
                    isRunning: session.status == .running,
                    tint: session.agent.tint
                )
            }

            if !store.connectionState.isConnected {
                reconnectBanner
            }

            if session.archived {
                archivedSessionBanner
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

            transcriptScrollArea
                .environment(\.openURL, OpenURLAction { url in
                    handleOpenURL(url)
                })

            if let pending = store.pendingInteraction {
                AgentInteractionCardView(
                    interaction: pending,
                    tint: session.agent.tint,
                    isDocked: true,
                    canCancelRun: session.agent != .agv,
                    onSubmitReply: { reply in
                        scrollToBottomTrigger += 1
                        Task {
                            await store.sendPrompt(
                                reply,
                                model: activeModel,
                                queueIfBusy: false
                            )
                        }
                    },
                    onOpenArtifact: { path in
                        openedFileLink = RemoteFileTarget(path: path, startLine: nil, endLine: nil)
                    },
                    onFocusComposer: {
                        composerFocused = true
                    },
                    onCancelRun: {
                        Task { await store.cancelActiveRun() }
                    },
                    onRefresh: {
                        Task { await store.refreshActiveSession() }
                    }
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.systemBackground))
                .overlay(alignment: .top) { Divider() }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            Divider()
            agentComposerDock
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $pushedNewSession) { created in
            ConversationView(initialSession: created, skipInitialFetch: false)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Menu {
                    if !switchableSessions.isEmpty {
                        Section("Switch Active / Recent Session") {
                            ForEach(switchableSessions) { target in
                                Button {
                                    Haptics.selection()
                                    didInitialScroll = false
                                    liveGitStatus = nil
                                    Task {
                                        await store.openSession(target)
                                        await refreshGitBadge(cwd: target.cwd)
                                    }
                                } label: {
                                    let statusIcon = target.status == .waitingInput
                                        ? "hand.raised.fill"
                                        : (target.status == .running ? "bolt.fill" : target.agent.iconName)
                                    Label(
                                        "[\(target.agent.shortBadge)] \(target.title)",
                                        systemImage: statusIcon
                                    )
                                }
                            }
                        }
                    }
                    Section {
                        Button {
                            Haptics.impact(.light)
                            newSessionAgent = session.agent
                            newSessionCwd = session.cwd
                            showNewSessionSheet = true
                        } label: {
                            Label("New Session in Workspace", systemImage: "plus.bubble")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(session.title.isEmpty ? session.agent.displayName : session.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: 210)
                }
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Haptics.impact(.light)
                    workspaceInitialTab = session.cwd.isEmpty ? .session : (liveGitStatus?.isRepo == true && !(liveGitStatus?.files.isEmpty ?? true) ? .git : .session)
                    showWorkspaceExplorer = true
                } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                }
                .accessibilityLabel("Review Diffs, Artifacts & Files")

                Menu {
                    Button {
                        Haptics.selection()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showAllToolDetails.toggle()
                        }
                    } label: {
                        Label(
                            showAllToolDetails ? "Compact Tool Steps" : "Expand All Tool Steps",
                            systemImage: showAllToolDetails ? "rectangle.compress.vertical" : "rectangle.expand.vertical"
                        )
                    }
                    Button {
                        Haptics.impact(.light)
                        showInspectorSheet = true
                    } label: {
                        Label("Models, Context & Quota", systemImage: "slider.horizontal.3")
                    }
                    Button {
                        Haptics.impact(.light)
                        Task {
                            await store.openSession(session)
                            await refreshGitBadge(cwd: session.cwd)
                        }
                    } label: {
                        Label("Refresh Transcript", systemImage: "arrow.clockwise")
                    }
                    if !session.cwd.isEmpty {
                        Button {
                            UIPasteboard.general.string = session.cwd
                            Haptics.notify(.success)
                        } label: {
                            Label("Copy Workspace Path", systemImage: "folder")
                        }
                    }
                    Button {
                        UIPasteboard.general.string = session.id
                        Haptics.notify(.success)
                    } label: {
                        Label("Copy Session ID", systemImage: "number")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Session Options")
            }
        }
        .sheet(isPresented: $showInspectorSheet) {
            AgentInspectorSheet(
                agent: session.agent,
                session: session,
                onCompactContext: {
                    Task { await store.sendPrompt("/compact") }
                },
                onStartNewSession: { agent, cwd in
                    newSessionAgent = agent
                    newSessionCwd = cwd
                    showNewSessionSheet = true
                }
            )
        }
        .sheet(isPresented: $showWorkspaceExplorer) {
            WorkspaceExplorerSheet(
                initialCwd: session.cwd,
                sessionEntries: store.entries,
                initialTab: workspaceInitialTab
            )
        }
        .sheet(isPresented: $showNewSessionSheet) {
            NewSessionSheet(
                initialAgent: newSessionAgent ?? session.agent,
                initialCwd: newSessionCwd ?? session.cwd
            ) { created in
                pushedNewSession = created
            }
        }
        .sheet(item: $openedWebLink) { target in
            InAppSafariView(url: target.url)
                .ignoresSafeArea()
        }
        .sheet(item: $openedWebMedia) { media in
            WebMediaViewerSheet(media: media)
        }
        .sheet(item: $openedFileLink) { target in
            RemoteFileViewerSheet(initialTarget: target)
                .environment(\.openURL, OpenURLAction { url in
                    handleOpenURL(url)
                })
        }
        .sheet(isPresented: Binding(
            get: { selectableText != nil },
            set: { if !$0 { selectableText = nil } }
        )) {
            if let text = selectableText {
                SelectableTextSheet(text: text)
            }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 5,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                for (idx, item) in items.enumerated() {
                    do {
                        if let att = try await AttachmentLoader.fromPhotosItem(item, index: idx) {
                            pendingAttachments.append(att)
                        }
                    } catch {
                        attachmentError = error.localizedDescription
                    }
                }
                selectedPhotoItems = []
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                for url in urls.prefix(5) {
                    do {
                        let att = try AttachmentLoader.fromFileURL(url)
                        pendingAttachments.append(att)
                    } catch {
                        attachmentError = error.localizedDescription
                    }
                }
            case let .failure(err):
                attachmentError = err.localizedDescription
            }
        }
        .alert("Attachment Error", isPresented: Binding(
            get: { attachmentError != nil },
            set: { if !$0 { attachmentError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(attachmentError ?? "")
        }
        .task {
            didInitialScroll = false
            if !skipInitialFetch {
                await store.openSession(initialSession)
            }
            await refreshGitBadge(cwd: session.cwd)
        }
        .onChange(of: session.status) { oldStatus, newStatus in
            if oldStatus == .running && newStatus == .idle {
                Task { await refreshGitBadge(cwd: session.cwd) }
            }
        }
        .onDisappear {
            Task { await store.closeActiveSession() }
        }
    }

    private func refreshGitBadge(cwd: String) async {
        guard !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              store.connectionState.isConnected
        else { return }
        if let st = try? await store.fetchGitStatus(cwd: cwd) {
            liveGitStatus = st
        }
    }

    // MARK: - Top Telemetry Strip (Agent + Live Git + Artifacts + Context Gauge + Route)

    private var agentTelemetryHeader: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                Label(session.agent.shortBadge, systemImage: session.agent.iconName)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(session.agent.tint.opacity(0.15), in: Capsule())
                    .foregroundStyle(session.agent.tint)

                if let git = liveGitStatus, git.isRepo {
                    Button {
                        Haptics.impact(.light)
                        workspaceInitialTab = .git
                        showWorkspaceExplorer = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(git.files.isEmpty ? Color.secondary : Color.purple)
                            Text(git.branch.isEmpty ? "git" : git.branch)
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !git.files.isEmpty {
                                Text("\(git.files.count)")
                                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.purple, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            (git.files.isEmpty ? Color(.tertiarySystemFill) : Color.purple.opacity(0.12)),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                } else if !session.cwd.isEmpty {
                    Button {
                        Haptics.impact(.light)
                        workspaceInitialTab = .files
                        showWorkspaceExplorer = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder.fill")
                                .font(.caption2)
                                .foregroundStyle(.blue)
                            Text(session.shortCwd)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Color(.tertiarySystemFill).opacity(0.8), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if sessionArtifactCount > 0 {
                    Button {
                        Haptics.impact(.light)
                        workspaceInitialTab = .session
                        showWorkspaceExplorer = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "photo.stack.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.teal)
                            Text("\(sessionArtifactCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.teal)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(Color.teal.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                // Interactive Context Length Pill
                if let ctx = session.contextUsage, ctx.usedTokens > 0 {
                    Button {
                        Haptics.impact(.light)
                        showInspectorSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            ContextRingIcon(fraction: ctx.usageFraction ?? 0.1, color: ctx.meterColor)
                            Text(ctx.percentInt.map { "\(TokenFormatter.compact(ctx.usedTokens)) · \($0)%" } ?? TokenFormatter.compact(ctx.usedTokens))
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(ctx.meterColor)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(ctx.meterColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if case let .connected(ms, route) = store.connectionState {
                    HStack(spacing: 3) {
                        Image(systemName: route.isLAN ? "bolt.fill" : "cloud.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(route.isLAN ? .green : .blue)
                        Text("\(ms)ms")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Divider()
        }
    }

    private var archivedSessionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "archivebox.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Archived Session")
                    .font(.caption.weight(.bold))
                Text("Restore to bring it back to your active list.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Haptics.impact(.medium)
                Task { _ = await store.setSessionArchived(session, archived: false) }
            } label: {
                Label("Restore", systemImage: "arrow.uturn.backward")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12))
    }

    private func handleOpenURL(_ url: URL) -> OpenURLAction.Result {
        Haptics.selection()
        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "http", "https":
            if let media = InlineMediaRef.from(rawTarget: url.absoluteString) {
                openedWebMedia = media
            } else {
                openedWebLink = WebLinkTarget(url: url)
            }
            return .handled
        case "file":
            openedFileLink = RemoteFileTarget.parse(fileURL: url)
            return .handled
        case "":
            let rawPath = url.path
            let chars = Array(rawPath)
            let isWin = chars.count >= 3 && chars[0].isLetter && chars[1] == ":" && (chars[2] == "/" || chars[2] == "\\")
            if rawPath.hasPrefix("/") || isWin {
                openedFileLink = RemoteFileTarget(path: rawPath, startLine: nil, endLine: nil)
                return .handled
            }
            return .discarded
        case "conversation":
            let rawId = (url.host ?? "").isEmpty
                ? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                : (url.host ?? "")
            if !rawId.isEmpty {
                let target = store.resolveSession(conversationId: rawId)
                pushedNewSession = target
                return .handled
            }
            return .discarded
        default:
            return .systemAction
        }
    }

    private var reconnectBanner: some View {
        HStack(spacing: 8) {
            if case .connecting = store.connectionState {
                ProgressView().scaleEffect(0.75)
                Text(store.connectionStatusDetail ?? "Reconnecting E2E tunnel…")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
                if let host = store.activeHost, case .center = host.mode {
                    Button("Center") {
                        Haptics.impact(.medium)
                        Task { await store.connect(to: host, preferLAN: false, preserveSessionState: true, force: true) }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            } else {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connection dropped")
                        .font(.caption.weight(.semibold))
                    if case let .failed(reason) = store.connectionState, !reason.isEmpty {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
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

    // MARK: - Transcript Scroll Area

    private var liveWorkingLabel: String {
        if let focus = store.liveFocus, !focus.isEmpty {
            return focus
        }
        if let last = store.entries.last,
           last.kind == .toolCall || last.kind == .toolResult || last.kind == .fileChange || last.kind == .thinking
        {
            let tool = last.toolName ?? (last.kind == .thinking ? "Thinking" : "Working")
            let detail = last.text
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty || detail.hasPrefix("![") {
                return "\(session.agent.displayName) · \(tool)…"
            }
            let short = detail.count > 44 ? String(detail.prefix(44)) + "…" : detail
            return "\(tool): \(short)"
        }
        return "\(session.agent.displayName) is thinking…"
    }

    private var transcriptScrollArea: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if store.isLoadingConversation && store.entries.isEmpty {
                            VStack(spacing: 12) {
                                ProgressView()
                                Text("Loading transcript…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 56)
                        } else if store.entries.isEmpty {
                            emptyTranscriptView
                        } else {
                            if store.canLoadEarlierEntries || store.isLoadingEarlierEntries {
                                HStack {
                                    Spacer()
                                    Button {
                                        let anchorId = displayItems.first?.id
                                        Haptics.impact(.light)
                                        Task {
                                            await store.loadEarlierEntries()
                                            if let anchorId {
                                                proxy.scrollTo(anchorId, anchor: .top)
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 6) {
                                            if store.isLoadingEarlierEntries {
                                                ProgressView()
                                                    .scaleEffect(0.75)
                                                Text("Loading earlier messages…")
                                            } else {
                                                Image(systemName: "clock.arrow.circlepath")
                                                Text("Load Earlier Messages")
                                            }
                                        }
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 7)
                                        .background(Color(.secondarySystemBackground), in: Capsule())
                                        .overlay(
                                            Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 1)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(store.isLoadingEarlierEntries)
                                    Spacer()
                                }
                                .padding(.bottom, 4)
                            }

                            let lastGroupId = (session.status == .running && !showAllToolDetails) ? displayItems.last?.id : nil
                            ForEach(displayItems) { item in
                                switch item {
                                case let .single(entry):
                                    EntryBubbleView(
                                        entry: entry,
                                        agent: session.agent,
                                        onSelectText: { text in selectableText = text },
                                        onSubmitInteraction: { reply in
                                            scrollToBottomTrigger += 1
                                            Task {
                                                await store.sendPrompt(
                                                    reply,
                                                    model: activeModel,
                                                    queueIfBusy: false
                                                )
                                            }
                                        },
                                        onOpenArtifact: { path in
                                            openedFileLink = RemoteFileTarget(path: path, startLine: nil, endLine: nil)
                                        },
                                        onFocusComposer: {
                                            composerFocused = true
                                        },
                                        onCancelRun: {
                                            Task { await store.cancelActiveRun() }
                                        },
                                        onOpenSubagent: { childId, title in
                                            Haptics.impact(.light)
                                            pushedNewSession = store.resolveSubagentSession(
                                                agent: session.agent,
                                                threadId: childId,
                                                title: title,
                                                cwd: session.cwd
                                            )
                                        }
                                    )
                                        .id(entry.id)
                                case let .toolGroup(gid, items):
                                    ToolStepGroupView(
                                        entries: items,
                                        agent: session.agent,
                                        isActiveTail: gid == lastGroupId,
                                        onSelectText: { text in selectableText = text },
                                        onOpenFile: { path in
                                            openedFileLink = RemoteFileTarget(path: path, startLine: nil, endLine: nil)
                                        },
                                        onOpenSubagent: { childId, title in
                                            Haptics.impact(.light)
                                            pushedNewSession = store.resolveSubagentSession(
                                                agent: session.agent,
                                                threadId: childId,
                                                title: title,
                                                cwd: session.cwd
                                            )
                                        }
                                    )
                                        .id(gid)
                                }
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
                                label: liveWorkingLabel
                            )
                            .id("typing-tail")
                        }

                        if !store.queuedPrompts.isEmpty {
                            let waitingDesktop = session.status == .waitingInput
                                && store.pendingInteraction?.requiresDesktop == true
                            ForEach(Array(store.queuedPrompts.enumerated()), id: \.element.id) { idx, item in
                                InlineQueuedBubbleView(
                                    item: item,
                                    position: idx + 1,
                                    totalCount: store.queuedPrompts.count,
                                    agent: session.agent,
                                    isAgentRunning: session.status == .running,
                                    isWaitingApproval: waitingDesktop,
                                    onSendNow: {
                                        scrollToBottomTrigger += 1
                                        Task { await store.sendQueuedPromptNow(item) }
                                    },
                                    onRemove: {
                                        Haptics.impact(.light)
                                        Task { await store.removeQueuedPrompt(item) }
                                    },
                                    onSelectText: { text in
                                        selectableText = text
                                    }
                                )
                                .id("queued-\(item.id)")
                                .transition(.asymmetric(
                                    insertion: .move(edge: .bottom).combined(with: .opacity),
                                    removal: .opacity
                                ))
                            }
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
                .refreshable {
                    Haptics.impact(.light)
                    await store.openSession(session)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: store.entries.count) { _, newCount in
                    guard newCount > 0 else { return }
                    if !didInitialScroll {
                        didInitialScroll = true
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
                .onChange(of: store.entries.last?.id) { oldLast, newLast in
                    guard didInitialScroll, newLast != nil, newLast != oldLast, !store.isLoadingEarlierEntries, !showJumpToBottom else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
                .onChange(of: store.entries.last?.text) { _, _ in
                    guard didInitialScroll, session.status == .running, !showJumpToBottom else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
                .onChange(of: store.streamingBuffer) { _, _ in
                    proxy.scrollTo("bottom-anchor", anchor: .bottom)
                }
                .onChange(of: scrollToBottomTrigger) { _, _ in
                    didInitialScroll = true
                    DispatchQueue.main.async {
                        withAnimation(.easeOut(duration: 0.22)) {
                            proxy.scrollTo("bottom-anchor", anchor: .bottom)
                        }
                    }
                }
                .onChange(of: store.queuedPrompts.count) { oldCount, newCount in
                    guard didInitialScroll, newCount > oldCount, !showJumpToBottom else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if showJumpToBottom && (!store.entries.isEmpty || !store.queuedPrompts.isEmpty) {
                        Button {
                            Haptics.impact(.light)
                            withAnimation(.spring(duration: 0.25)) {
                                proxy.scrollTo("bottom-anchor", anchor: .bottom)
                            }
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title2)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, session.agent.tint)
                                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                                if !store.queuedPrompts.isEmpty {
                                    Text("\(store.queuedPrompts.count)")
                                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 4)
                                        .frame(minWidth: 16, minHeight: 16)
                                        .background(Color.orange, in: Capsule())
                                        .offset(x: 4, y: -4)
                                }
                            }
                        }
                        .padding(.trailing, 14)
                        .padding(.bottom, 12)
                        .transition(.scale.combined(with: .opacity))
                    }
                }
            }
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
            Text("Switch models, inspect context & quota, or send a prompt from the Agent Control Dock below.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
    }

    // MARK: - Refactored Agent Composer Dock (Model Switcher + Quota + Actions + Queueable Input)

    private var agentComposerDock: some View {
        let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPayload = !trimmedDraft.isEmpty || !pendingAttachments.isEmpty
        let isRunning = session.status == .running
        let isWaitingDesktop = session.status == .waitingInput
            && store.pendingInteraction?.requiresDesktop == true
        let canStopRun = isRunning && session.agent != .agv

        return VStack(spacing: 8) {
            // Pending file/image attachment strip
            if !pendingAttachments.isEmpty {
                AttachmentPreviewStrip(attachments: pendingAttachments) { target in
                    pendingAttachments.removeAll { $0.id == target.id }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Agent Control HUD Bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    // 1. Live Model Switcher Menu
                    Menu {
                        if availableModels.isEmpty {
                            Text("Default model active")
                        } else {
                            ForEach(availableModels) { m in
                                Button {
                                    Haptics.selection()
                                    store.setModelOverride(m.id, for: session)
                                } label: {
                                    let ctxLabel = m.shortContextBadge.map { " (\($0))" } ?? ""
                                    if activeModel == m.id {
                                        Label("\(m.displayName)\(ctxLabel)", systemImage: "checkmark")
                                    } else {
                                        Text("\(m.displayName)\(ctxLabel)")
                                    }
                                }
                            }
                        }
                        Divider()
                        Button {
                            showInspectorSheet = true
                        } label: {
                            Label("Models & Quota Details…", systemImage: "slider.horizontal.3")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "cpu")
                                .font(.caption2)
                            Text(activeModel ?? "Default")
                                .font(.caption.weight(.semibold).monospaced())
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(session.agent.tint.opacity(0.13), in: Capsule())
                        .foregroundStyle(session.agent.tint)
                    }

                    // 2. Reasoning Effort Picker (Codex & CodeBuddy)
                    if session.agent == .codex || session.agent == .codebuddy {
                        Menu {
                            Button {
                                Haptics.selection()
                                store.setEffortOverride(nil, for: session)
                            } label: {
                                if activeEffort == nil {
                                    Label("Default Effort", systemImage: "checkmark")
                                } else {
                                    Text("Default Effort")
                                }
                            }
                            ForEach(["low", "medium", "high", "xhigh"], id: \.self) { level in
                                Button {
                                    Haptics.selection()
                                    store.setEffortOverride(level, for: session)
                                } label: {
                                    let label = level == "xhigh" ? "Extra High" : level.capitalized
                                    if activeEffort == level {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "brain")
                                    .font(.caption2)
                                Text(activeEffort?.uppercased() ?? "Effort")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5.5)
                            .background(
                                activeEffort != nil ? Color.purple.opacity(0.14) : Color(.tertiarySystemFill),
                                in: Capsule()
                            )
                            .foregroundStyle(activeEffort != nil ? .purple : .primary)
                        }
                    }

                    // 2b. Mode Picker (CodeBuddy Auto / Plan)
                    if session.agent == .codebuddy {
                        Menu {
                            ForEach([("auto", "Auto"), ("plan", "Plan Mode"), ("default", "Default")], id: \.0) { val, title in
                                Button {
                                    Haptics.selection()
                                    store.setPermissionModeOverride(val == "default" ? nil : val, for: session)
                                } label: {
                                    let selected = (val == "default" && activePermissionMode == nil) || activePermissionMode == val
                                    if selected {
                                        Label(title, systemImage: "checkmark")
                                    } else {
                                        Text(title)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: activePermissionMode == "plan" ? "list.bullet.clipboard" : "bolt.shield")
                                    .font(.caption2)
                                Text(activePermissionMode == "plan" ? "Plan" : "Auto")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5.5)
                            .background(
                                activePermissionMode == "plan" ? Color.orange.opacity(0.15) : Color(.tertiarySystemFill),
                                in: Capsule()
                            )
                            .foregroundStyle(activePermissionMode == "plan" ? .orange : .primary)
                        }
                    }

                    // 3. Credits / Quota Pill
                    if let quota = runtimeQuota, let badge = quota.compactBadgeText {
                        Button {
                            Haptics.impact(.light)
                            showInspectorSheet = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: quota.creditsRemaining != nil ? "creditcard.fill" : "gauge.medium")
                                    .font(.caption2)
                                Text(badge)
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5.5)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                    }

                    // 3. Quick Agent Commands Menu
                    Menu {
                        Button {
                            Haptics.selection()
                            draft = "Continue"
                        } label: {
                            Label("Continue", systemImage: "play.fill")
                        }
                        Button {
                            Haptics.selection()
                            draft = "/compact"
                        } label: {
                            Label("Compact Context (/compact)", systemImage: "arrow.down.right.and.arrow.up.left")
                        }
                        Button {
                            Haptics.selection()
                            draft = "Summarize current progress and next steps"
                        } label: {
                            Label("Summarize Progress", systemImage: "text.justify.left")
                        }
                        Button {
                            Haptics.selection()
                            draft = "Run tests and verify all checks pass"
                        } label: {
                            Label("Run Tests & Verify", systemImage: "checkmark.seal.fill")
                        }
                        Divider()
                        Button {
                            Haptics.impact(.light)
                            newSessionAgent = session.agent
                            newSessionCwd = session.cwd
                            showNewSessionSheet = true
                        } label: {
                            Label("New Session in Workspace", systemImage: "plus.bubble.fill")
                        }
                    } label: {
                        Label("Actions", systemImage: "bolt.circle.fill")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5.5)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.primary)
                    }

                    // 4. Quick New Session Button
                    Button {
                        Haptics.impact(.light)
                        newSessionAgent = session.agent
                        newSessionCwd = session.cwd
                        showNewSessionSheet = true
                    } label: {
                        Label("New", systemImage: "plus.bubble")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5.5)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
            }

            // Input Field + Attachment Picker + Send / Queue / Stop Controls
            HStack(alignment: .bottom, spacing: 8) {
                // Attach photo / file / clipboard image
                Menu {
                    Button {
                        Haptics.selection()
                        showPhotoPicker = true
                    } label: {
                        Label("Photos & Videos", systemImage: "photo.on.rectangle.angled")
                    }
                    Button {
                        Haptics.selection()
                        showFileImporter = true
                    } label: {
                        Label("Choose Files…", systemImage: "doc.badge.plus")
                    }
                    if UIPasteboard.general.hasImages {
                        Button {
                            if let img = UIPasteboard.general.image {
                                let ts = Int(Date().timeIntervalSince1970)
                                if let att = AttachmentLoader.fromUIImage(img, filename: "clipboard-\(ts).jpg") {
                                    pendingAttachments.append(att)
                                    Haptics.notify(.success)
                                }
                            }
                        } label: {
                            Label("Paste Clipboard Image", systemImage: "doc.on.clipboard")
                        }
                    }
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "paperclip")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(pendingAttachments.isEmpty ? Color.secondary : session.agent.tint)
                            .frame(width: 36, height: 36)
                            .background(Color(.secondarySystemBackground), in: Circle())
                            .overlay(
                                Circle()
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                        if !pendingAttachments.isEmpty {
                            Text("\(pendingAttachments.count)")
                                .font(.system(size: 10, weight: .bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .frame(minWidth: 16, minHeight: 16)
                                .background(session.agent.tint, in: Capsule())
                                .offset(x: 4, y: -4)
                        }
                    }
                }
                .accessibilityLabel("Attach Files or Photos")

                TextField(
                    isWaitingDesktop
                        ? "Queue message (waiting desktop approval)…"
                        : (isRunning ? "Send follow-up to \(session.agent.shortBadge)…" : "Message \(session.agent.displayName)…"),
                    text: $draft,
                    axis: .vertical
                )
                .lineLimit(1...6)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(
                            hasPayload
                                ? session.agent.tint.opacity(0.45)
                                : Color.primary.opacity(0.08),
                            lineWidth: 1
                        )
                )
                .focused($composerFocused)

                if canStopRun {
                    // Compact stop control alongside the live chat Send button
                    Button {
                        Haptics.notify(.warning)
                        Task { await store.cancelActiveRun() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: hasPayload ? 32 : 36, height: hasPayload ? 32 : 36)
                            .background(.red, in: Circle())
                    }
                    .accessibilityLabel("Stop Run")

                    if hasPayload {
                        Button {
                            Haptics.impact(.medium)
                            let text = draft
                            let files = pendingAttachments
                            draft = ""
                            pendingAttachments = []
                            composerFocused = false
                            scrollToBottomTrigger += 1
                            Task { await store.sendPrompt(text, queueIfBusy: true, attachments: files) }
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.body.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(session.agent.tint.gradient, in: Circle())
                        }
                        .accessibilityLabel("Send Follow-up")
                        .transition(.scale.combined(with: .opacity))
                    }
                } else {
                    Button {
                        Haptics.impact(.medium)
                        let text = draft
                        let files = pendingAttachments
                        draft = ""
                        pendingAttachments = []
                        composerFocused = false
                        scrollToBottomTrigger += 1
                        Task { await store.sendPrompt(text, queueIfBusy: true, attachments: files) }
                    } label: {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(
                                hasPayload ? AnyShapeStyle(session.agent.tint.gradient) : AnyShapeStyle(Color.gray.opacity(0.35)),
                                in: Circle()
                            )
                    }
                    .disabled(!hasPayload)
                }
            }
            .animation(.spring(duration: 0.2), value: hasPayload)
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - Context Ring Micro-Indicator

private struct ContextRingIcon: View {
    let fraction: Double
    let color: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.25), lineWidth: 2)
            Circle()
                .trim(from: 0, to: min(1.0, max(0.05, fraction)))
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 11, height: 11)
    }
}

// MARK: - Inline Queued Chat Bubble (Native Chatbox Feel)

private struct InlineQueuedBubbleView: View {
    let item: QueuedPrompt
    let position: Int
    let totalCount: Int
    let agent: AgentKind
    let isAgentRunning: Bool
    var isWaitingApproval: Bool = false
    let onSendNow: () -> Void
    let onRemove: () -> Void
    let onSelectText: (String) -> Void

    private var queueStatusLabel: String {
        if isWaitingApproval {
            return totalCount > 1
                ? "Queued #\(position) · waiting desktop"
                : "Queued · waiting desktop"
        }
        if totalCount > 1 {
            return "Queued #\(position)"
        }
        return isAgentRunning ? "Queued · next turn" : "Queued"
    }

    private var isLocalSending: Bool {
        item.id.hasPrefix("local-queued-")
    }

    private var bubbleShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 18,
            bottomLeadingRadius: 18,
            bottomTrailingRadius: 5,
            topTrailingRadius: 18
        )
    }

    var body: some View {
        HStack {
            Spacer(minLength: 42)
            VStack(alignment: .trailing, spacing: 4) {
                RichMessageView(text: item.prompt, isUserBubble: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(agent.tint.opacity(isLocalSending ? 0.85 : 0.72), in: bubbleShape)
                    .overlay(
                        bubbleShape
                            .stroke(
                                agent.tint.opacity(0.9),
                                style: StrokeStyle(lineWidth: 1, dash: isLocalSending ? [] : [5, 3])
                            )
                    )
                    .contextMenu {
                        Button {
                            UIPasteboard.general.string = item.prompt
                            Haptics.notify(.success)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                        Button {
                            onSelectText(item.prompt)
                        } label: {
                            Label("Select Text", systemImage: "text.cursor")
                        }
                        if item.canSendNow {
                            Button {
                                onSendNow()
                            } label: {
                                Label("Send Now", systemImage: "paperplane.fill")
                            }
                        }
                        if item.removable {
                            Button(role: .destructive) {
                                onRemove()
                            } label: {
                                Label("Cancel Queued Message", systemImage: "trash")
                            }
                        }
                    }

                HStack(spacing: 6) {
                    if let m = item.model, !m.isEmpty {
                        Text(m)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                    if isLocalSending {
                        ProgressView().scaleEffect(0.55)
                        Text("Sending…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "clock")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(agent.tint.opacity(0.85))
                        Text(queueStatusLabel)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)

                        if item.canSendNow {
                            Button {
                                Haptics.impact(.medium)
                                onSendNow()
                            } label: {
                                Label("Send Now", systemImage: "paperplane.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(agent.tint)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(agent.tint.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        if item.removable {
                            Button {
                                onRemove()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Cancel Queued Message")
                        }
                    }
                }
                .padding(.trailing, 4)
            }
        }
    }
}

/// Collapses consecutive intermediate reasoning / tool steps into a crisp expandable summary pill,
/// and streams a live activity timeline inline whenever the agent is actively executing tools.
private struct ToolStepGroupView: View {
    let entries: [TranscriptEntry]
    let agent: AgentKind
    var isActiveTail: Bool = false
    var onSelectText: ((String) -> Void)? = nil
    var onOpenFile: ((String) -> Void)? = nil
    var onOpenSubagent: ((String, String) -> Void)? = nil

    @State private var expanded = false

    private var summaryTitle: String {
        let toolNames = entries.compactMap { e -> String? in
            if e.kind == .thinking { return "Thinking" }
            if e.kind == .fileChange { return "FileChange" }
            return e.toolName
        }
        // Prioritize recent & high-signal tools (MCP servers, Subagents, ImageView, FileChange)
        // so active MCP calls like `MCP · codebase-memory-mcp` are immediately visible.
        var unique: [String] = []
        for n in toolNames.reversed() where !unique.contains(n) {
            unique.append(n)
        }
        let preview = unique.prefix(3).joined(separator: ", ")
        let suffix = unique.count > 3 ? " +\(unique.count - 3)" : ""
        return preview.isEmpty ? "\(entries.count) steps" : "\(entries.count) steps · \(preview)\(suffix)"
    }

    private var recentLiveSteps: [TranscriptEntry] {
        Array(entries.suffix(5))
    }

    private var groupImages: [InlineMediaRef] {
        var out: [InlineMediaRef] = []
        var seen = Set<String>()
        for entry in entries {
            guard entry.toolName == "ImageView" || entry.text.contains("![") else { continue }
            for ref in RichMessageView.extractAllMediaRefs(from: entry.text, maxCount: 16) {
                guard out.count < 16 else { break }
                if seen.insert(ref.rawTarget).inserted {
                    out.append(ref)
                }
            }
        }
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                Haptics.selection()
                withAnimation(.spring(duration: 0.22)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    if isActiveTail {
                        ProgressView()
                            .scaleEffect(0.68)
                            .tint(agent.tint)
                    } else {
                        Image(systemName: "gearshape.2.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isActiveTail ? "Live · \(summaryTitle)" : summaryTitle)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isActiveTail ? .primary : .secondary)
                            .lineLimit(1)
                        if !isActiveTail, !expanded, let latest = entries.last {
                            Text(stepSubtitle(for: latest))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    (isActiveTail ? agent.tint.opacity(0.10) : Color(.tertiarySystemFill).opacity(0.65)),
                    in: RoundedRectangle(cornerRadius: 12)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(isActiveTail ? agent.tint.opacity(0.28) : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            // Live real-time progress feed for active runs (MCP calls, subagents, shell, reasoning)
            if isActiveTail && !expanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(recentLiveSteps.enumerated()), id: \.element.id) { idx, step in
                        let isNewest = idx == recentLiveSteps.count - 1
                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: stepIcon(for: step))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(stepColor(for: step))
                                .frame(width: 20, height: 20)
                                .background(stepColor(for: step).opacity(0.14), in: RoundedRectangle(cornerRadius: 6))

                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(step.toolName ?? (step.kind == .thinking ? "Reasoning" : "Step"))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(isNewest ? .primary : .secondary)
                                        .lineLimit(1)
                                    if let st = step.status, !st.isEmpty, st != "completed" {
                                        Text(st)
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(stepColor(for: step))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(stepColor(for: step).opacity(0.12), in: Capsule())
                                    }
                                }
                                Text(stepSubtitle(for: step))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(isNewest ? .secondary : .tertiary)
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if let ms = step.timestampMs, ms > 0 {
                                Text(Date(timeIntervalSince1970: Double(ms) / 1000.0).formatted(date: .omitted, time: .shortened))
                                    .font(.system(size: 9).monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            isNewest ? Color(.secondarySystemBackground) : Color(.secondarySystemBackground).opacity(0.55),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(isNewest ? stepColor(for: step).opacity(0.28) : Color.primary.opacity(0.04), lineWidth: 1)
                        )
                    }
                }
                .padding(.leading, 4)
                .onTapGesture {
                    Haptics.selection()
                    withAnimation(.spring(duration: 0.22)) {
                        expanded = true
                    }
                }
            }

            if !expanded && !groupImages.isEmpty {
                InlineMediaGalleryStrip(items: groupImages, isUserBubble: false)
                    .padding(.horizontal, 2)
            }

            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(entries) { entry in
                        EntryBubbleView(
                            entry: entry,
                            agent: agent,
                            onSelectText: onSelectText,
                            onOpenArtifact: onOpenFile,
                            onOpenSubagent: onOpenSubagent
                        )
                    }
                }
                .padding(.leading, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private func stepSubtitle(for step: TranscriptEntry) -> String {
        if step.toolName == "ImageView" || step.text.hasPrefix("![") {
            return RichMessageView.extractAllMediaRefs(from: step.text, maxCount: 1).first?.filename ?? step.text
        }
        return step.text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func stepIcon(for step: TranscriptEntry) -> String {
        if step.kind == .thinking { return "brain.head.profile" }
        if step.kind == .fileChange { return "doc.badge.gearshape.fill" }
        let name = (step.toolName ?? "").lowercased()
        if name.contains("mcp") { return "puzzlepiece.extension.fill" }
        if name.contains("subagent") { return "person.2.fill" }
        if name.contains("image") || name.contains("photo") { return "photo.fill" }
        if name.contains("shell") || name.contains("command") || name.contains("bash") { return "terminal.fill" }
        if name.contains("web") || name.contains("search") { return "globe" }
        return "wrench.and.screwdriver.fill"
    }

    private func stepColor(for step: TranscriptEntry) -> Color {
        if step.kind == .thinking { return .purple }
        if step.kind == .fileChange { return .blue }
        let name = (step.toolName ?? "").lowercased()
        if name.contains("mcp") { return .cyan }
        if name.contains("subagent") { return .orange }
        if name.contains("image") { return .green }
        return .indigo
    }
}

private struct EntryBubbleView: View {
    let entry: TranscriptEntry
    let agent: AgentKind
    var onSelectText: ((String) -> Void)? = nil
    var onSubmitInteraction: ((String) -> Void)? = nil
    var onOpenArtifact: ((String) -> Void)? = nil
    var onFocusComposer: (() -> Void)? = nil
    var onCancelRun: (() -> Void)? = nil
    var onOpenSubagent: ((String, String) -> Void)? = nil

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
            let userBubbleShape = UnevenRoundedRectangle(
                topLeadingRadius: 18,
                bottomLeadingRadius: 18,
                bottomTrailingRadius: 5,
                topTrailingRadius: 18
            )
            HStack {
                Spacer(minLength: 42)
                VStack(alignment: .trailing, spacing: 4) {
                    RichMessageView(text: entry.text, isUserBubble: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(agent.tint.gradient, in: userBubbleShape)
                        .contextMenu {
                            Button {
                                UIPasteboard.general.string = entry.text
                                Haptics.notify(.success)
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                            if let onSelectText {
                                Button {
                                    onSelectText(entry.text)
                                } label: {
                                    Label("Select Text", systemImage: "text.cursor")
                                }
                            }
                        }

                    HStack(spacing: 4) {
                        if let m = entry.model, !m.isEmpty {
                            Text(m)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        if entry.status == "sending" {
                            ProgressView().scaleEffect(0.55)
                            Text("Sending…")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        } else {
                            if let formattedTime {
                                Text(formattedTime)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Image(systemName: "checkmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.trailing, 4)
                }
            }

        case .assistant:
            // Full-width assistant layout (avatar header on top) so Markdown tables & code get maximum horizontal width!
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: agent.iconName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(agent.tint)
                        .frame(width: 20, height: 20)
                        .background(agent.tint.opacity(0.14), in: Circle())
                    Text(agent.displayName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let model = entry.model, !model.isEmpty {
                        Text(model)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if let formattedTime {
                        Text(formattedTime)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if let onSelectText {
                        Button {
                            Haptics.selection()
                            onSelectText(entry.text)
                        } label: {
                            Image(systemName: "text.cursor")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Select Text")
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
                .padding(.horizontal, 4)

                RichMessageView(text: entry.text)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color.primary.opacity(0.05), lineWidth: 1)
                    )

                if let interaction = entry.interaction {
                    AgentInteractionCardView(
                        interaction: interaction,
                        tint: agent.tint,
                        isDocked: false,
                        canCancelRun: agent != .agv,
                        onSubmitReply: { reply in
                            onSubmitInteraction?(reply)
                        },
                        onOpenArtifact: { path in
                            onOpenArtifact?(path)
                        },
                        onFocusComposer: {
                            onFocusComposer?()
                        },
                        onCancelRun: {
                            onCancelRun?()
                        }
                    )
                }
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
            let toolMedia = (entry.toolName == "ImageView" || entry.text.contains("!["))
                ? RichMessageView.extractAllMediaRefs(from: entry.text, maxCount: 4)
                : []
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 8) {
                    if !toolMedia.isEmpty {
                        InlineMediaGalleryStrip(items: toolMedia, isUserBubble: false)
                    }
                    if let subThreadId = subagentChildThreadId, let onOpenSubagent {
                        Button {
                            onOpenSubagent(subThreadId, entry.text)
                        } label: {
                            Label("Open Subagent Thread", systemImage: "arrow.up.right.square.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                    } else if let openablePath = openableFilePath, let onOpenArtifact {
                        Button {
                            Haptics.selection()
                            onOpenArtifact(openablePath)
                        } label: {
                            Label("Open File: \((openablePath as NSString).lastPathComponent)", systemImage: "doc.text.magnifyingglass")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    if let args = entry.toolArgs, !args.isEmpty, subagentChildThreadId == nil {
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
                        Text(toolMedia.first?.filename ?? entry.text)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    if let subThreadId = subagentChildThreadId, let onOpenSubagent {
                        Button {
                            onOpenSubagent(subThreadId, entry.text)
                        } label: {
                            HStack(spacing: 3) {
                                Text("Inspect")
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                        }
                        .buttonStyle(.plain)
                    } else if let status = entry.status, !status.isEmpty {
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

    private var subagentChildThreadId: String? {
        guard (entry.toolName ?? "") == "Subagent",
              let raw = entry.toolArgs?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count >= 16,
              !raw.hasPrefix("{"),
              !raw.contains(" ")
        else { return nil }
        return raw
    }

    private var openableFilePath: String? {
        guard let raw = entry.toolArgs?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !raw.contains("\n")
        else { return nil }
        let chars = Array(raw)
        let isWin = chars.count >= 3 && chars[0].isLetter && chars[1] == ":" && (chars[2] == "/" || chars[2] == "\\")
        if (raw.hasPrefix("/") || isWin),
           (entry.kind == .fileChange || ["Read", "Edit", "Write", "read_file", "edit_file", "write_file"].contains(entry.toolName ?? ""))
        {
            return raw
        }
        return nil
    }

    private var toolIcon: String {
        if entry.kind == .fileChange { return "doc.badge.gearshape.fill" }
        let name = (entry.toolName ?? "").lowercased()
        if name.contains("shell") || name.contains("command") || name.contains("bash") {
            return "terminal.fill"
        }
        if name.contains("mcp") {
            return "puzzlepiece.extension.fill"
        }
        if name.contains("subagent") {
            return "person.2.fill"
        }
        if name.contains("image") || name.contains("photo") {
            return "photo.fill"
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
        let name = (entry.toolName ?? "").lowercased()
        if name.contains("mcp") {
            return .cyan
        }
        if name.contains("subagent") {
            return .orange
        }
        if name.contains("image") {
            return .green
        }
        switch entry.kind {
        case .fileChange: return .purple
        case .toolResult: return .teal
        default: return .indigo
        }
    }
}

// MARK: - Interactive Agent Feedback / Choice / Approval Card

private struct AgentInteractionCardView: View {
    let interaction: AgentInteraction
    let tint: Color
    let isDocked: Bool
    var canCancelRun: Bool = true
    let onSubmitReply: (String) -> Void
    let onOpenArtifact: (String) -> Void
    let onFocusComposer: () -> Void
    let onCancelRun: () -> Void
    var onRefresh: (() -> Void)? = nil

    @State private var selections: [Int: Set<String>] = [:]
    @State private var isExpanded = true
    @State private var copiedDetail = false
    @State private var hasSubmitted = false
    @State private var isRefreshing = false

    private var accentColor: Color {
        switch interaction.kind {
        case "desktop_approval": return .orange
        case "plan_review": return .green
        default: return interaction.requiresDesktop ? .orange : tint
        }
    }

    private var headerIcon: String {
        switch interaction.kind {
        case "desktop_approval": return "hand.raised.fill"
        case "plan_review": return "checkmark.seal.fill"
        default: return interaction.requiresDesktop ? "desktopcomputer" : "questionmark.bubble.fill"
        }
    }

    private var isSingleOneTapQuestion: Bool {
        interaction.questions.count == 1 && !(interaction.questions[0].multiSelect)
    }

    private var desktopNoticeText: String {
        if interaction.kind == "question" {
            return "Waiting for your selection in Desktop UI. Messages sent here will queue until resolved."
        }
        return "Waiting for Allow / Deny in Desktop UI. Messages sent here will queue until resolved."
    }

    private func submitOnce(_ reply: String) {
        guard !hasSubmitted, !interaction.requiresDesktop else { return }
        hasSubmitted = true
        onSubmitReply(reply)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: headerIcon)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(accentColor)
                Text(interaction.title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if interaction.pending {
                    Text("Action Needed")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(accentColor, in: Capsule())
                }
                Spacer()
                if isDocked {
                    Button {
                        withAnimation(.spring(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if !isDocked || isExpanded {
                if let summary = interaction.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(isDocked ? 5 : 10)
                }

                if let cmd = interaction.commandDetail, !cmd.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Text(cmd)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            UIPasteboard.general.string = cmd
                            Haptics.notify(.success)
                            copiedDetail = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                copiedDetail = false
                            }
                        } label: {
                            Image(systemName: copiedDetail ? "checkmark" : "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(copiedDetail ? .green : .secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(8)
                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
                }

                if let path = interaction.artifactPath, !path.isEmpty {
                    Button {
                        Haptics.selection()
                        onOpenArtifact(path)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.richtext")
                                .font(.caption)
                            Text((path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            Text("Preview")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 9))
                    }
                    .buttonStyle(.plain)
                }

                if interaction.requiresDesktop {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "desktopcomputer")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(desktopNoticeText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                // Multiple-choice / single-choice questions
                if !interaction.questions.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(interaction.questions.enumerated()), id: \.offset) { qIdx, q in
                            VStack(alignment: .leading, spacing: 6) {
                                if interaction.questions.count > 1 || !isDocked {
                                    Text(interaction.questions.count > 1 ? "\(qIdx + 1). \(q.question)" : q.question)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.primary)
                                }
                                if interaction.requiresDesktop {
                                    // Read-only preview when the agent blocks on Desktop UI modal
                                    ForEach(q.options) { opt in
                                        HStack(spacing: 8) {
                                            Image(systemName: opt.recommended ? "star.fill" : "circle")
                                                .font(.caption2)
                                                .foregroundStyle(opt.recommended ? .orange : .secondary)
                                            Text(opt.label)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .multilineTextAlignment(.leading)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Color(.systemBackground).opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
                                    }
                                } else if q.options.isEmpty {
                                    Button {
                                        Haptics.selection()
                                        onFocusComposer()
                                    } label: {
                                        Label("Type Reply…", systemImage: "keyboard")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                } else {
                                    ForEach(q.options) { opt in
                                        let isSelected = selections[qIdx]?.contains(opt.submitValue) == true
                                        Button {
                                            Haptics.impact(.light)
                                            if isSingleOneTapQuestion {
                                                submitOnce(opt.submitValue)
                                            } else {
                                                var set = selections[qIdx] ?? []
                                                if q.multiSelect {
                                                    if set.contains(opt.submitValue) {
                                                        set.remove(opt.submitValue)
                                                    } else {
                                                        set.insert(opt.submitValue)
                                                    }
                                                } else {
                                                    set = [opt.submitValue]
                                                }
                                                selections[qIdx] = set
                                            }
                                        } label: {
                                            HStack(spacing: 8) {
                                                if !isSingleOneTapQuestion {
                                                    Image(systemName: q.multiSelect
                                                          ? (isSelected ? "checkmark.square.fill" : "square")
                                                          : (isSelected ? "largecircle.fill.circle" : "circle"))
                                                        .font(.caption)
                                                        .foregroundStyle(isSelected ? accentColor : .secondary)
                                                } else {
                                                    Image(systemName: opt.recommended ? "star.fill" : "arrow.right.circle.fill")
                                                        .font(.caption)
                                                        .foregroundStyle(opt.recommended ? .orange : accentColor)
                                                }
                                                Text(opt.label)
                                                    .font(.caption.weight(opt.recommended || isSelected ? .semibold : .regular))
                                                    .foregroundStyle(.primary)
                                                    .multilineTextAlignment(.leading)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                if opt.recommended {
                                                    Text("Recommended")
                                                        .font(.system(size: 9, weight: .bold))
                                                        .foregroundStyle(.orange)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 2)
                                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                                }
                                            }
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 8)
                                            .background(
                                                (isSelected ? accentColor.opacity(0.14) : Color(.systemBackground)),
                                                in: RoundedRectangle(cornerRadius: 10)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10)
                                                    .stroke(isSelected ? accentColor.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 1)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(hasSubmitted)
                                    }
                                }
                            }
                        }

                        if !interaction.requiresDesktop && !isSingleOneTapQuestion {
                            HStack(spacing: 8) {
                                Button {
                                    Haptics.notify(.success)
                                    let formatted = formatMultiQuestionReply()
                                    if !formatted.isEmpty {
                                        submitOnce(formatted)
                                    }
                                } label: {
                                    Label(hasSubmitted ? "Sent" : "Submit Selected", systemImage: hasSubmitted ? "checkmark" : "paperplane.fill")
                                        .font(.caption.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(accentColor)
                                .controlSize(.small)
                                .disabled(hasSubmitted || selections.values.allSatisfy(\.isEmpty))

                                Button {
                                    Haptics.selection()
                                    onFocusComposer()
                                } label: {
                                    Text("Other…")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(hasSubmitted)
                            }
                        }
                    }
                }

                // Quick 1-tap action buttons:
                // - Interactive cards (`!requiresDesktop`): Proceed / Request Changes with double-tap protection.
                // - Desktop-gated cards (`requiresDesktop`): Refresh status (plus Stop only on agents that support remote cancel).
                //   Never render chat-reply actions on desktop-gated cards (prevents queue spam even against older host agents).
                let showInteractiveActions = !interaction.requiresDesktop && !interaction.actions.isEmpty
                let showDesktopControls = interaction.requiresDesktop && (onRefresh != nil || canCancelRun)
                if showInteractiveActions || showDesktopControls {
                    HStack(spacing: 8) {
                        if showInteractiveActions {
                            ForEach(interaction.actions) { action in
                                if action.recommended {
                                    Button {
                                        Haptics.notify(.success)
                                        if action.submitValue.isEmpty {
                                            onFocusComposer()
                                        } else {
                                            submitOnce(action.submitValue)
                                        }
                                    } label: {
                                        Label(hasSubmitted ? "Sent" : action.label, systemImage: "checkmark.circle.fill")
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(accentColor)
                                    .controlSize(.small)
                                    .disabled(hasSubmitted)
                                } else {
                                    Button {
                                        Haptics.impact(.light)
                                        if action.submitValue.isEmpty {
                                            onFocusComposer()
                                        } else {
                                            submitOnce(action.submitValue)
                                        }
                                    } label: {
                                        Text(action.label)
                                            .font(.caption.weight(.semibold))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(hasSubmitted)
                                }
                            }
                        }
                        if interaction.requiresDesktop {
                            if let onRefresh {
                                Button {
                                    guard !isRefreshing else { return }
                                    isRefreshing = true
                                    Haptics.selection()
                                    onRefresh()
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                        isRefreshing = false
                                    }
                                } label: {
                                    Label(isRefreshing ? "Checking…" : "Refresh Status", systemImage: "arrow.clockwise")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(isRefreshing)
                            }
                            if canCancelRun {
                                Button(role: .destructive) {
                                    Haptics.notify(.warning)
                                    onCancelRun()
                                } label: {
                                    Label("Stop", systemImage: "stop.fill")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(accentColor.opacity(0.28), lineWidth: 1)
        )
        .onChange(of: interaction) { _, _ in
            hasSubmitted = false
            selections = [:]
        }
    }

    private func formatMultiQuestionReply() -> String {
        var lines: [String] = []
        for (idx, q) in interaction.questions.enumerated() {
            guard let picked = selections[idx], !picked.isEmpty else { continue }
            let ordered = q.options.map(\.submitValue).filter { picked.contains($0) }
            let joined = ordered.isEmpty ? picked.sorted().joined(separator: ", ") : ordered.joined(separator: ", ")
            if interaction.questions.count == 1 {
                lines.append(joined)
            } else {
                lines.append("A\(idx + 1): \(joined)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Live Task Checklist & Focus Banner (Desktop Progress Parity)

private struct TaskChecklistBanner: View {
    let steps: [TaskStep]
    let liveFocus: String?
    let isRunning: Bool
    let tint: Color

    @State private var expanded = false

    private var doneCount: Int {
        steps.filter(\.isDone).count
    }

    private var activeTitle: String {
        if let f = liveFocus, !f.isEmpty { return f }
        if let active = steps.first(where: \.isInProgress) { return active.title }
        if let next = steps.first(where: { !$0.isDone && !$0.isSkipped }) { return next.title }
        return steps.last?.title ?? "Completed"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                guard !steps.isEmpty else { return }
                Haptics.selection()
                withAnimation(.spring(duration: 0.22)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    if isRunning {
                        ProgressView()
                            .scaleEffect(0.65)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: doneCount == steps.count && !steps.isEmpty ? "checkmark.circle.fill" : "checklist")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(doneCount == steps.count && !steps.isEmpty ? .green : tint)
                    }

                    if !steps.isEmpty {
                        Text("\(doneCount)/\(steps.count)")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(doneCount == steps.count ? .green : tint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((doneCount == steps.count ? Color.green : tint).opacity(0.14), in: Capsule())
                    }

                    Text(activeTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if !steps.isEmpty {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
            .buttonStyle(.plain)

            if expanded && !steps.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: icon(for: step))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(color(for: step))
                                .padding(.top, 1)
                            Text(step.title)
                                .font(.caption)
                                .foregroundStyle(step.isDone || step.isSkipped ? .secondary : .primary)
                                .strikethrough(step.isSkipped)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(Color(.secondarySystemBackground).opacity(0.75))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func icon(for step: TaskStep) -> String {
        if step.isDone { return "checkmark.circle.fill" }
        if step.isInProgress { return "circle.inset.filled" }
        if step.isFailed { return "xmark.circle.fill" }
        if step.isSkipped { return "minus.circle" }
        return "circle"
    }

    private func color(for step: TaskStep) -> Color {
        if step.isDone { return .green }
        if step.isInProgress { return .orange }
        if step.isFailed { return .red }
        return .secondary
    }
}
