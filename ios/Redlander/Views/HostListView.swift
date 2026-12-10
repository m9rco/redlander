import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var showPairSheet = false
    @State private var showIdentitySheet = false
    @State private var pendingDeleteHost: HostProfile? = nil

    var body: some View {
        NavigationStack {
            Group {
                if store.hosts.isEmpty {
                    emptyState
                } else {
                    List {
                        Section {
                            ForEach(store.hosts) { host in
                                NavigationLink(value: host) {
                                    HostRowView(host: host)
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        Haptics.notify(.warning)
                                        pendingDeleteHost = host
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            Text("Paired Workstations")
                        } footer: {
                            Label(
                                "End-to-end encrypted with Ed25519 + X25519 + ChaCha20-Poly1305 and pinned host fingerprints.",
                                systemImage: "lock.shield"
                            )
                            .font(.caption2)
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Redlander")
            .navigationDestination(for: HostProfile.self) { host in
                SessionListView(host: host)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Haptics.impact(.light)
                        showIdentitySheet = true
                    } label: {
                        Image(systemName: "person.badge.key.fill")
                    }
                    .accessibilityLabel("Device Identity")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Haptics.impact(.light)
                        showPairSheet = true
                    } label: {
                        Label("Add Host", systemImage: "plus.circle.fill")
                    }
                }
            }
            .sheet(isPresented: $showPairSheet) {
                PairHostSheet(prefilledInvite: nil)
            }
            .sheet(item: $store.incomingInvite) { invite in
                PairHostSheet(prefilledInvite: invite)
            }
            .sheet(isPresented: $showIdentitySheet) {
                IdentitySheet()
            }
            .alert("Remove Workstation?", isPresented: Binding(
                get: { pendingDeleteHost != nil },
                set: { if !$0 { pendingDeleteHost = nil } }
            )) {
                Button("Cancel", role: .cancel) { pendingDeleteHost = nil }
                Button("Delete", role: .destructive) {
                    if let target = pendingDeleteHost {
                        store.deleteHost(target)
                        pendingDeleteHost = nil
                    }
                }
            } message: {
                Text("Remove \"\(pendingDeleteHost?.name ?? "")\" from your paired hosts? You can re-pair anytime.")
            }
            .alert("Notice", isPresented: Binding(
                get: { store.alertMessage != nil },
                set: { if !$0 { store.alertMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(store.alertMessage ?? "")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 96, height: 96)
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(spacing: 6) {
                Text("Remote Agent Console")
                    .font(.title2.weight(.bold))
                Text("Control local Codex, Antigravity (AGV), and CodeBuddy agents on your Mac or Linux workstation over an E2E encrypted relay.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }

            VStack(alignment: .leading, spacing: 10) {
                Label("Run `redlander-agent pair --center ...` on your Mac", systemImage: "1.circle.fill")
                Label("Or `redlander-agent serve-lan` on local Wi-Fi", systemImage: "2.circle.fill")
                Label("Paste or open the `redlander://` pairing link", systemImage: "3.circle.fill")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding()
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

            Button {
                Haptics.impact(.medium)
                showPairSheet = true
            } label: {
                Label("Pair or Connect Host", systemImage: "link.badge.plus")
                    .font(.headline)
                    .frame(maxWidth: 260)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .padding()
    }
}

private struct HostRowView: View {
    let host: HostProfile

    private var hostIcon: String {
        let lower = host.name.lowercased()
        if lower.contains("win") || lower.contains("pc") {
            return "pc"
        }
        if lower.contains("mb") || lower.contains("book") {
            return "laptopcomputer"
        }
        return "macstudio.fill"
    }

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.accentColor.gradient.opacity(0.16))
                    .frame(width: 46, height: 46)
                Image(systemName: hostIcon)
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.headline)
                    if !host.cachedLanURLs.isEmpty, case .center = host.mode {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.horizontal.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("LAN-First")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundStyle(.green)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.green.opacity(0.14), in: Capsule())
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: host.mode.badgeText == "Center" ? "cloud.fill" : "wifi")
                                .font(.system(size: 10, weight: .semibold))
                            Text(host.mode.badgeText)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                }
                Text("\(host.user) @ \(host.mode.subtitle)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: "lock.shield.fill")
                        .font(.caption2)
                        .foregroundStyle(.green)
                    Text(host.shortFingerprint)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
