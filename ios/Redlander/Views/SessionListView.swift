import SwiftUI

struct SessionListView: View {
    @EnvironmentObject private var store: AppStore
    let host: HostProfile

    @State private var selectedFilter: AgentKind? = nil
    @State private var showArchivedOnly = false
    @State private var searchText: String = ""
    @State private var newSessionAgent: AgentKind? = nil
    @State private var showNewSessionSheet = false
    @State private var inspectedAgent: AgentKind? = nil
    @State private var pushedSession: AgentSession?

    private var baseSessions: [AgentSession] {
        showArchivedOnly ? store.archivedSessions : store.sessions
    }

    private var filteredSessions: [AgentSession] {
        baseSessions.filter { session in
            if !showArchivedOnly, let selectedFilter, session.agent != selectedFilter {
                return false
            }
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            let q = searchText.lowercased()
            return session.title.lowercased().contains(q)
                || session.preview.lowercased().contains(q)
                || session.cwd.lowercased().contains(q)
                || (session.model?.lowercased().contains(q) ?? false)
                || session.agent.displayName.lowercased().contains(q)
        }
    }

    private var runningCount: Int {
        store.sessions.filter { $0.status == .running }.count
    }

    private func count(for agent: AgentKind?) -> Int {
        guard let agent else { return store.sessions.count }
        return store.sessions.filter { $0.agent == agent }.count
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            List {
                connectionDashboardSection

                if let overview = store.hostOverview {
                    agentCockpitSection(overview: overview)
                }

                filterSection

                sessionsSection
            }
            .listStyle(.insetGrouped)
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: 54)
            }

            if let archived = store.recentlyArchivedSession {
                HStack(spacing: 10) {
                    Image(systemName: "archivebox.fill")
                        .foregroundStyle(.orange)
                    Text("Archived \"\(archived.title)\"")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button("Restore") {
                        Haptics.impact(.medium)
                        Task { _ = await store.setSessionArchived(archived, archived: false) }
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.orange)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.orange.opacity(0.35), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 68)
                .frame(maxWidth: .infinity, alignment: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if store.connectionState.isConnected {
                Button {
                    Haptics.impact(.medium)
                    newSessionAgent = selectedFilter
                    showNewSessionSheet = true
                } label: {
                    Label("New Session", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(
                            (selectedFilter?.tint ?? Color.accentColor).gradient,
                            in: Capsule()
                        )
                        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                }
                .padding(.trailing, 18)
                .padding(.bottom, 14)
            }
        }
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search sessions, models, or paths")
        .refreshable {
            Haptics.impact(.light)
            if showArchivedOnly {
                await store.loadArchivedSessions()
            } else {
                await store.refreshSessions()
            }
        }
        .navigationDestination(for: AgentSession.self) { session in
            ConversationView(initialSession: session)
        }
        .navigationDestination(item: $pushedSession) { session in
            ConversationView(initialSession: session, skipInitialFetch: true)
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Haptics.impact(.light)
                    Task {
                        if showArchivedOnly {
                            await store.loadArchivedSessions()
                        } else {
                            await store.refreshSessions()
                        }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(!store.connectionState.isConnected)

                Button {
                    Haptics.impact(.light)
                    newSessionAgent = selectedFilter
                    showNewSessionSheet = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .disabled(!store.connectionState.isConnected)
            }
        }
        .sheet(isPresented: $showNewSessionSheet) {
            NewSessionSheet(initialAgent: newSessionAgent) { created in
                pushedSession = created
            }
        }
        .sheet(item: $inspectedAgent) { kind in
            AgentInspectorSheet(
                agent: kind,
                session: nil,
                onStartNewSession: { agentKind, _ in
                    newSessionAgent = agentKind
                    showNewSessionSheet = true
                }
            )
        }
        .task {
            if store.activeHost?.id != host.id || !store.connectionState.isConnected {
                await store.connect(to: host)
            } else {
                await store.reconnectIfNeeded()
                await store.refreshSessionsSilently()
            }
        }
        .task(id: "\(runningCount)-\(store.connectionState.isConnected)") {
            guard runningCount > 0, store.connectionState.isConnected else { return }
            while !Task.isCancelled && runningCount > 0 && store.connectionState.isConnected {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if Task.isCancelled { break }
                await store.refreshSessionsSilently()
            }
        }
    }

    // MARK: - Connection Header

    @ViewBuilder
    private var connectionDashboardSection: some View {
        Section {
            HStack(spacing: 12) {
                statusBadgeIcon

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(statusTitle)
                            .font(.subheadline.weight(.semibold))
                        if case let .connected(_, route) = store.connectionState {
                            HStack(spacing: 4) {
                                Image(systemName: route.isLAN ? "bolt.fill" : "cloud.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(route.label)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                (route.isLAN ? Color.green : Color.blue).opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(route.isLAN ? .green : .blue)
                        }
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "lock.shield.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                        Text(activeSubtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if runningCount > 0 {
                            Text("· \(runningCount) active")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Spacer()

                if case .failed = store.connectionState {
                    Button("Reconnect") {
                        Haptics.impact(.medium)
                        Task { await store.connect(to: host, preferLAN: store.isOnWiFi, preserveSessionState: true, force: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else if case .connecting = store.connectionState, case .center = host.mode {
                    Button {
                        Haptics.impact(.medium)
                        Task { await store.connect(to: host, preferLAN: false, preserveSessionState: true, force: true) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "cloud.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Center")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else if case let .connected(_, route) = store.connectionState,
                          !route.isLAN,
                          store.isOnWiFi,
                          !(store.hostOverview?.lanEndpoints ?? []).isEmpty
                {
                    Button {
                        Haptics.impact(.medium)
                        Task { await store.connect(to: host, preferLAN: true, preserveSessionState: true, force: true) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("LAN")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                } else if case let .connected(_, route) = store.connectionState,
                          route.isLAN,
                          case .center = host.mode
                {
                    Button {
                        Haptics.impact(.medium)
                        Task { await store.connect(to: host, preferLAN: false, preserveSessionState: true, force: true) }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "cloud.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Center")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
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
    private var statusBadgeIcon: some View {
        switch store.connectionState {
        case .connected:
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.green)
                .frame(width: 34, height: 34)
                .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        case .connecting:
            ProgressView()
                .frame(width: 34, height: 34)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        case .failed:
            Image(systemName: "wifi.exclamationmark")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.red)
                .frame(width: 34, height: 34)
                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        case .disconnected:
            Image(systemName: "bolt.slash")
                .font(.subheadline)
                .foregroundStyle(.gray)
                .frame(width: 34, height: 34)
                .background(Color.gray.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var activeSubtitle: String {
        if case .connecting = store.connectionState, let detail = store.connectionStatusDetail {
            return detail
        }
        if case let .connected(_, route) = store.connectionState {
            return route.detail
        }
        return host.mode.subtitle
    }

    private var statusTitle: String {
        switch store.connectionState {
        case let .connected(ms, _): return "E2E Connected · \(ms)ms"
        case .connecting: return "Handshaking E2E…"
        case .failed: return "Disconnected"
        case .disconnected: return "Offline"
        }
    }

    // MARK: - Agent Cockpit Cards (Status + Models + Quota/Credits)

    @ViewBuilder
    private func agentCockpitSection(overview: HostOverview) -> some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(overview.agents) { info in
                        AgentCockpitCard(
                            info: info,
                            sessionCount: count(for: info.agent),
                            isFiltered: selectedFilter == info.agent,
                            onInspect: {
                                Haptics.impact(.light)
                                inspectedAgent = info.agent
                            },
                            onNewSession: {
                                Haptics.impact(.medium)
                                newSessionAgent = info.agent
                                showNewSessionSheet = true
                            }
                        )
                    }
                }
                .padding(.vertical, 2)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            .listRowBackground(Color.clear)
        } header: {
            HStack {
                Text("Agents & Quota")
                Spacer()
                Text("Tap card for models & credits")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .textCase(nil)
            }
        }
    }

    // MARK: - Filter Pills

    private var filterSection: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    FilterChip(
                        title: "All (\(count(for: nil)))",
                        icon: "square.grid.2x2.fill",
                        isSelected: !showArchivedOnly && selectedFilter == nil,
                        tint: .accentColor
                    ) {
                        Haptics.selection()
                        showArchivedOnly = false
                        selectedFilter = nil
                    }
                    ForEach(AgentKind.allCases) { kind in
                        FilterChip(
                            title: "\(kind.shortBadge) (\(count(for: kind)))",
                            icon: kind.iconName,
                            isSelected: !showArchivedOnly && selectedFilter == kind,
                            tint: kind.tint
                        ) {
                            Haptics.selection()
                            showArchivedOnly = false
                            selectedFilter = kind
                        }
                    }
                    FilterChip(
                        title: store.archivedSessions.isEmpty ? "Archived" : "Archived (\(store.archivedSessions.count))",
                        icon: "archivebox.fill",
                        isSelected: showArchivedOnly,
                        tint: .orange
                    ) {
                        Haptics.selection()
                        showArchivedOnly = true
                        Task { await store.loadArchivedSessions() }
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
            .listRowBackground(Color.clear)
        }
    }

    // MARK: - Sessions List

    private var sessionsSection: some View {
        Section {
            if (showArchivedOnly ? store.isLoadingArchived : store.isLoadingSessions) && filteredSessions.isEmpty {
                HStack {
                    Spacer()
                    ProgressView(showArchivedOnly ? "Loading archived sessions…" : "Syncing agent sessions…")
                    Spacer()
                }
                .padding(.vertical, 24)
            } else if filteredSessions.isEmpty {
                ContentUnavailableView(
                    showArchivedOnly ? "No Archived Sessions" : "No Active Sessions",
                    systemImage: showArchivedOnly ? "archivebox" : "tray",
                    description: Text(
                        showArchivedOnly
                            ? "Archived Codex, Antigravity, and CodeBuddy sessions appear here and can be restored with one tap."
                            : "Showing sessions from the last 30 days. Tap New Session to launch a Codex, Antigravity, or CodeBuddy task."
                    )
                )
                .listRowBackground(Color.clear)
            } else {
                ForEach(filteredSessions) { session in
                    NavigationLink(value: session) {
                        SessionRowView(
                            session: session,
                            onRestore: session.archived ? {
                                Haptics.impact(.medium)
                                Task { _ = await store.setSessionArchived(session, archived: false) }
                            } : nil
                        )
                    }
                    .contextMenu {
                        if session.status == .running {
                            Button(role: .destructive) {
                                Haptics.notify(.warning)
                                Task { await store.cancelRun(for: session) }
                            } label: {
                                Label("Stop Run", systemImage: "stop.circle.fill")
                            }
                        }
                        if session.archived {
                            Button {
                                Haptics.impact(.medium)
                                Task { _ = await store.setSessionArchived(session, archived: false) }
                            } label: {
                                Label("Restore Session", systemImage: "arrow.uturn.backward.circle.fill")
                            }
                        } else {
                            Button {
                                Haptics.impact(.medium)
                                Task { _ = await store.setSessionArchived(session, archived: true) }
                            } label: {
                                Label("Archive Session", systemImage: "archivebox.fill")
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: session.archived) {
                        if session.archived {
                            Button {
                                Haptics.impact(.medium)
                                Task { _ = await store.setSessionArchived(session, archived: false) }
                            } label: {
                                Label("Restore", systemImage: "arrow.uturn.backward.circle.fill")
                            }
                            .tint(.green)
                        } else {
                            Button {
                                Haptics.impact(.medium)
                                Task { _ = await store.setSessionArchived(session, archived: true) }
                            } label: {
                                Label("Archive", systemImage: "archivebox.fill")
                            }
                            .tint(.orange)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text(showArchivedOnly ? "Archived Sessions (\(filteredSessions.count))" : "Sessions (\(filteredSessions.count))")
                Spacer()
                if showArchivedOnly ? store.isLoadingArchived : store.isLoadingSessions {
                    ProgressView().scaleEffect(0.75)
                }
            }
        } footer: {
            if showArchivedOnly {
                Text("Swipe left or tap Restore on any archived session to return it to your active list.")
            } else {
                HStack {
                    Text(store.includeOlderSessions ? "Showing all history" : "Active within last 30 days")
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
    }
}

// MARK: - Agent Cockpit Card

private struct AgentCockpitCard: View {
    let info: AgentRuntimeInfo
    let sessionCount: Int
    let isFiltered: Bool
    let onInspect: () -> Void
    let onNewSession: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: info.agent.iconName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(info.agent.tint)
                    .frame(width: 32, height: 32)
                    .background(info.agent.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 9))
                    .fixedSize()

                VStack(alignment: .leading, spacing: 1) {
                    Text(info.displayName)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(info.controllable ? .green : (info.installed ? .orange : .gray))
                            .frame(width: 6, height: 6)
                        Text(info.controllable ? "Ready · \(sessionCount)" : (info.installed ? "Read-only" : "Offline"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                if info.controllable {
                    Button(action: onNewSession) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(info.agent.tint)
                            .frame(width: 24, height: 24)
                            .background(info.agent.tint.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New \(info.displayName) Session")
                }
            }

            // Default model pill
            HStack(spacing: 5) {
                Image(systemName: "cpu")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(info.defaultModel ?? (info.controllable ? "Default model" : "History only"))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if !info.availableModels.isEmpty {
                    Spacer(minLength: 2)
                    Text("\(info.availableModels.count)m")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 0)

            // Quota / Credits strip (always rendered with consistent height so Windows Read-only cards never shrink!)
            if let quota = info.quota {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Image(systemName: quota.creditsRemaining != nil ? "creditcard.fill" : "gauge.medium")
                            .font(.system(size: 10))
                            .foregroundStyle(quotaAccent(quota))
                        Text(quota.compactBadgeText ?? "Active")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(quotaAccent(quota))
                            .lineLimit(1)
                    }
                    if let usedPct = quota.primaryUsedPercent {
                        let frac = min(1.0, max(0.0, usedPct / 100.0))
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.16))
                                Capsule()
                                    .fill(quotaAccent(quota))
                                    .frame(width: max(4, geo.size.width * frac))
                            }
                        }
                        .frame(height: 4)
                    }
                }
            } else {
                HStack(spacing: 4) {
                    Image(systemName: info.installed ? "eye.fill" : "minus.circle")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(info.installed ? "Read-only · CLI offline" : "Not installed")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(11)
        .frame(width: 196, height: 112, alignment: .topLeading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
        .overlay(
            RoundedRectangle(cornerRadius: 15)
                .stroke(
                    isFiltered ? info.agent.tint : info.agent.tint.opacity(0.22),
                    lineWidth: isFiltered ? 1.5 : 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 15))
        .onTapGesture(perform: onInspect)
    }

    private func quotaAccent(_ quota: AgentQuotaInfo) -> Color {
        if let used = quota.primaryUsedPercent {
            if used >= 90 { return .red }
            if used >= 70 { return .orange }
            return .green
        }
        if quota.creditsRemaining != nil { return .green }
        if quota.creditsUsed != nil { return .orange }
        return .secondary
    }
}

// MARK: - Filter Chip

private struct FilterChip: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 11)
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

// MARK: - Session Card Row

private struct SessionRowView: View {
    let session: AgentSession
    var onRestore: (() -> Void)? = nil

    private var accentBarColor: Color {
        if session.archived { return .orange.opacity(0.65) }
        switch session.status {
        case .running: return .orange
        case .error: return .red
        default: return session.agent.tint.opacity(0.55)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2)
                .fill(accentBarColor)
                .frame(width: 3.5)
                .frame(maxHeight: .infinity)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                // Header metadata strip (explicit compact HStacks avoid SwiftUI List's wide Label icon column)
                HStack(spacing: 6) {
                    let isWorkBuddy = (session.agent == .codebuddy && session.source == "workbuddy")
                    let badgeTitle = isWorkBuddy ? "WorkBuddy" : session.agent.shortBadge
                    let badgeTint: Color = isWorkBuddy ? .purple : session.agent.tint

                    HStack(spacing: 4) {
                        Image(systemName: session.agent.iconName)
                            .font(.system(size: 10, weight: .semibold))
                        Text(badgeTitle)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(badgeTint.opacity(0.15), in: Capsule())
                    .foregroundStyle(badgeTint)

                    if session.status == .waitingInput {
                        HStack(spacing: 3) {
                            Image(systemName: "hand.raised.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Needs Input")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                    } else if session.status == .running {
                        HStack(spacing: 4) {
                            ProgressView()
                                .scaleEffect(0.55)
                                .frame(width: 11, height: 11)
                            Text("Running")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                    } else if session.status == .error {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Error")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.red)
                    }

                    if session.archived {
                        HStack(spacing: 3) {
                            Image(systemName: "archivebox.fill")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Archived")
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .foregroundStyle(.orange)
                    }

                    if session.queuedCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.badge.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("\(session.queuedCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                        .foregroundStyle(.blue)
                    }

                    Spacer(minLength: 4)

                    if session.status == .running || session.status == .waitingInput {
                        Text(session.updatedDate, style: .relative)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    } else {
                        Text(Self.staticTimestamp(for: session.updatedDate))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                // Title & Preview
                Text(session.title.isEmpty ? session.id : session.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)

                if !session.preview.isEmpty && session.preview != session.title {
                    Text(session.preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                // Footer: Workspace + Model + Live Context Usage Bar
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(session.shortCwd)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let model = session.model, !model.isEmpty {
                        Text(model)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if let onRestore, session.archived {
                        Button(action: onRestore) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("Restore")
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.green.opacity(0.16), in: Capsule())
                            .foregroundStyle(.green)
                        }
                        .buttonStyle(.borderless)
                    } else if let ctx = session.contextUsage, ctx.usedTokens > 0 {
                        ContextMiniMeter(context: ctx)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    /// Formats a non-ticking static timestamp for finished/idle sessions so timers stop immediately when a session ends.
    private static func staticTimestamp(for date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if cal.isDateInYesterday(date) {
            return "Yest \(date.formatted(date: .omitted, time: .shortened))"
        }
        return date.formatted(.dateTime.month(.twoDigits).day(.twoDigits))
    }
}

private struct ContextMiniMeter: View {
    let context: ContextUsageInfo

    var body: some View {
        HStack(spacing: 5) {
            if let frac = context.usageFraction {
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                        .frame(width: 28, height: 5)
                    Capsule()
                        .fill(context.meterColor)
                        .frame(width: max(3, 28 * frac), height: 5)
                }
            }
            Text(context.percentInt.map { "\($0)%" } ?? TokenFormatter.compact(context.usedTokens))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(context.meterColor)
        }
    }
}
