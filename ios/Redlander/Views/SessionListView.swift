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
                        ProgressView("Loading agent sessions…")
                        Spacer()
                    }
                    .padding(.vertical, 20)
                } else if filteredSessions.isEmpty {
                    ContentUnavailableView(
                        "No Sessions",
                        systemImage: "tray",
                        description: Text("Tap + to start a new Codex, Antigravity, or CodeBuddy task on \(host.name).")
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
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search sessions or projects")
        .refreshable {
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
                    Text(statusTitle)
                        .font(.subheadline.weight(.semibold))
                    Text("\(host.mode.subtitle) · E2E Pinned")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if case .failed = store.connectionState {
                    Button("Reconnect") {
                        Task { await store.connect(to: host) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else if case .connected = store.connectionState {
                    Button {
                        Task { await store.refreshSessions() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            if case let .failed(reason) = store.connectionState {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private func agentStatusSection(overview: HostOverview) -> some View {
        Section("Local Agents") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(overview.agents) { info in
                        HStack(spacing: 6) {
                            Image(systemName: info.agent.iconName)
                                .font(.caption)
                                .foregroundStyle(info.agent.tint)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(info.displayName)
                                    .font(.caption.weight(.semibold))
                                Text(info.controllable ? "Ready" : (info.installed ? "Read-only" : "Offline"))
                                    .font(.caption2)
                                    .foregroundStyle(info.controllable ? .green : .secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(info.agent.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var filterSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FilterChip(title: "All", isSelected: selectedFilter == nil, tint: .accentColor) {
                        selectedFilter = nil
                    }
                    ForEach(AgentKind.allCases) { kind in
                        FilterChip(
                            title: kind.displayName,
                            isSelected: selectedFilter == kind,
                            tint: kind.tint
                        ) {
                            selectedFilter = kind
                        }
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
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
        case let .connected(ms): return "Connected · \(ms) ms"
        case .connecting: return "Establishing E2E Tunnel…"
        case .failed: return "Disconnected"
        case .disconnected: return "Not Connected"
        }
    }
}

private struct FilterChip: View {
    let title: String
    let isSelected: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(isSelected ? tint : Color.secondary.opacity(0.14), in: Capsule())
                .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

private struct SessionRowView: View {
    let session: AgentSession

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Label(session.agent.shortBadge, systemImage: session.agent.iconName)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(session.agent.tint.opacity(0.16), in: Capsule())
                    .foregroundStyle(session.agent.tint)

                if session.status == .running {
                    HStack(spacing: 4) {
                        ProgressView().scaleEffect(0.65)
                        Text("Running")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                } else if session.status == .error {
                    Text("Error")
                        .font(.caption2.weight(.medium))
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
                Image(systemName: "folder")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(session.shortCwd)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let model = session.model, !model.isEmpty {
                    Spacer()
                    Text(model)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
