import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var store: AppStore
    @State private var showPairSheet = false
    @State private var showIdentitySheet = false
    @State private var selectedHost: HostProfile?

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
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(role: .destructive) {
                                        store.deleteHost(host)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            Text("Paired Hosts")
                        } footer: {
                            Text("All connections use end-to-end Ed25519 + X25519 + ChaCha20-Poly1305 encryption with pinned host fingerprints.")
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
                        showIdentitySheet = true
                    } label: {
                        Image(systemName: "key.fill")
                    }
                    .accessibilityLabel("Device Identity")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showPairSheet = true
                    } label: {
                        Label("Add Host", systemImage: "plus")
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
            Image(systemName: "antenna.radiowaves.left.and.right.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(Color.accentColor)

            Text("Remote Agent Console")
                .font(.title2.weight(.semibold))

            Text("Control local Codex, Antigravity (AGV), and CodeBuddy agents on your Mac or Linux workstation over an end-to-end encrypted relay.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            VStack(alignment: .leading, spacing: 8) {
                Label("Run `redlander-agent pair --center ...` on your Mac", systemImage: "1.circle.fill")
                Label("Or `redlander-agent serve-lan` on local Wi-Fi", systemImage: "2.circle.fill")
                Label("Paste or open the `redlander://` pairing link", systemImage: "3.circle.fill")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding()
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))

            Button {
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

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 42, height: 42)
                Image(systemName: "desktopcomputer")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.headline)
                    Text(host.mode.badgeText)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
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
