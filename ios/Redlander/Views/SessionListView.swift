import SwiftUI

struct SessionListView: View {
    @EnvironmentObject private var store: AppStore
    let host: HostProfile

    @State private var selectedFilter: AgentKind? = nil
    @State private var searchText: String = ""
    @State private var showNewSessionSheet = false
    @State private var pushedSession: AgentSession?

    private var filteredSessions: [AgentSession] {
        store.sessions.filter { session in
            if let selectedFilter, session.agent != selectedFilter {
                return false
            }
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            let q = searchText.lowercased()
            return session.title.lowercased().contains(q)
                || session.preview.lowercased().contains(q)
                || session.cwd.lowercased().contains(q)
                || session.agent.displayName.lowercased().contains(q)
        }
    }

    private func count(for agent: AgentKind?) -> Int {
        guard let agent else { return store.sessions.count }
        return store.sessions.filter { $0.agent == agent }.count
    }

    var body: some View {
        List {
            connectionBannerSection

            if let overview = store.hostOverview {
                agentStatusSection(overview: overview)
            }

            filterSection

            Section {
                if store.isLoadingSessions && store.sessions.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("Decrypting agent sessions…")
                        Spacer()
                    }
                    .padding(.vertical, 24)
                } else if filteredSessions.isEmpty {
                    ContentUnavailableView(
                        "No Active Sessions",
                        systemImage: "tray",
                        description: Text("Showing sessions from the last 30 days. Tap compose to start a new Codex, Antigravity, or CodeBuddy task.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(filteredSessions) { session in
                        NavigationLink(value: session) {
                            SessionRowView(session: session)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Sessions (\(filteredSessions.count))")
                    Spacer()
                    if store.isLoadingSessions {
                        ProgressView().scaleEffect(0.75)
                    }
                }
            } footer: {
                HStack {
                    Text(store.includeOlderSessions ? "Showing all history" : "Filtered to last 30 days")
                    Spacer()
                    Button(store.includeOlderSessions ? "Recent 30d only" : "Show older") {
                        Haptics.selection()
                        store.includeOlderSessions.toggle()
                        Task { await store.refreshSessions() }
                    }
                    .font(.caption2.weight(.semibold))
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search sessions, paths, or agents")
        .refreshable {
            Haptics.impact(.light)
            await store.refreshSessions()
        }
        .navigationDestination(for: AgentSession.self) { session in
            ConversationView(initialSession: session)
        }
        .navigationDestination(item: $pushedSession) { session in
            ConversationView(initialSession: session, skipInitialFetch: true)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Haptics.impact(.light)
                    showNewSessionSheet = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .disabled(!store.connectionState.isConnected)
            }
        }
        .sheet(isPresented: $showNewSessionSheet) {
            NewSessionSheet { created in
                pushedSession = created
            }
        }
        .task {
            if store.activeHost?.id != host.id || !store.connectionState.isConnected {
                await store.connect(to: host)
            }
        }
    }

    @ViewBuilder
    private var connectionBannerSection: some View {
        Section {
            HStack(spacing: 10) {
                statusDot
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(statusTitle)
                            .font(.subheadline.weight(.semibold))
                        if case let .connected(_, route) = store.connectionState {
                            Label(route.label, systemImage: route.isLAN ? "bolt.fill" : "cloud.fill")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    (route.isLAN ? Color.green : Color.blue).opacity(0.14),
                                    in: Capsule()
                                )
                                .foregroundStyle(route.isLAN ? .green : .blue)
                        }
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "lock.shield.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                        Text("\(activeSubtitle) · E2E Pinned")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if case .failed = store.connectionState {
                    Button("Reconnect") {
                        Haptics.impact(.medium)
                        Task { await store.connect(to: host) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else if case let .connected(_, route) = store.connectionState {
                    if !route.isLAN, !(store.hostOverview?.lanEndpoints ?? []).isEmpty {
                        Button {
                            Haptics.impact(.medium)
                            Task { await store.connect(to: host, preserveSessionState: true) }
                        } label: {
                            Label("LAN", systemImage: "bolt.fill")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.small)
                    } else {
                        Button {
                            Haptics.impact(.light)
                            Task { await store.refreshSessions() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            if case let .failed(reason) = store.connectionState {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var activeSubtitle: String {
        if case let .connected(_, route) = store.connectionState {
            return route.detail
        }
        return host.mode.subtitle
    }

    @ViewBuilder
    private func agentStatusSection(overview: HostOverview) -> some View {
        Section("Local Agent Runtimes") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(overview.agents) { info in
                        HStack(spacing: 8) {
                            Image(systemName: info.agent.iconName)
                                .font(.subheadline)
                                .foregroundStyle(info.agent.tint)
                                .frame(width: 28, height: 28)
                                .background(info.agent.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(info.displayName)
                                    .font(.caption.weight(.semibold))
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(info.controllable ? .green : (info.installed ? .orange : .gray))
                                        .frame(width: 6, height: 6)
                                    Text(info.controllable ? "Ready" : (info.installed ? "Read-only" : "Offline"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(info.agent.tint.opacity(0.22), lineWidth: 1)
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            .listRowBackground(Color.clear)
        }
    }

    private var filterSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FilterChip(
                        title: "All (\(count(for: nil)))",
                        icon: "square.grid.2x2.fill",
                        isSelected: selectedFilter == nil,
                        tint: .accentColor
                    ) {
                        Haptics.selection()
                        selectedFilter = nil
                    }
                    ForEach(AgentKind.allCases) { kind in
                        FilterChip(
                            title: "\(kind.shortBadge) (\(count(for: kind)))",
                            icon: kind.iconName,
                            isSelected: selectedFilter == kind,
                            tint: kind.tint
                        ) {
                            Haptics.selection()
                            selectedFilter = kind
                        }
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private var statusDot: some View {
        switch store.connectionState {
        case .connected:
            Circle().fill(.green).frame(width: 10, height: 10)
        case .connecting:
            ProgressView().scaleEffect(0.75)
        case .failed:
            Circle().fill(.red).frame(width: 10, height: 10)
        case .disconnected:
            Circle().fill(.gray).frame(width: 10, height: 10)
        }
    }

    private var statusTitle: String {
        switch store.connectionState {
        case let .connected(ms, _): return "Connected · \(ms) ms"
        case .connecting: return "Establishing E2E Tunnel…"
        case .failed: return "Disconnected"
        case .disconnected: return "Not Connected"
        }
    }
}

private struct FilterChip: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(isSelected ? tint : Color(.secondarySystemGroupedBackground), in: Capsule())
                .foregroundStyle(isSelected ? .white : .primary)
                .overlay(
                    Capsule()
                        .stroke(isSelected ? Color.clear : Color.primary.opacity(0.08), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

private struct SessionRowView: View {
    let session: AgentSession

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Label(session.agent.shortBadge, systemImage: session.agent.iconName)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(session.agent.tint.opacity(0.15), in: Capsule())
                    .foregroundStyle(session.agent.tint)

                if session.status == .running {
                    HStack(spacing: 4) {
                        ProgressView().scaleEffect(0.62)
                        Text("Running")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12), in: Capsule())
                } else if session.status == .error {
                    Label("Error", systemImage: "exclamationmark.circle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.red)
                }

                Spacer()

                Text(session.updatedDate, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(session.title.isEmpty ? session.id : session.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)

            if !session.preview.isEmpty && session.preview != session.title {
                Text(session.preview)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(session.shortCwd)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let model = session.model, !model.isEmpty {
                    Spacer()
                    Label(model, systemImage: "cpu")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
