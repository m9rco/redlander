import SwiftUI

/// Detailed Agent Inspector showing live Context Window breakdown, Model Switcher,
/// Quota / Credits remaining, and quick Agent actions.
struct AgentInspectorSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let agent: AgentKind
    let session: AgentSession?
    var onCompactContext: (() -> Void)? = nil
    var onStartNewSession: ((AgentKind, String) -> Void)? = nil

    private var runtime: AgentRuntimeInfo? {
        store.runtimeInfo(for: agent)
    }

    private var activeModel: String? {
        if let session {
            return store.effectiveModel(for: session)
        }
        return runtime?.defaultModel
    }

    var body: some View {
        NavigationStack {
            List {
                if let session {
                    contextWindowSection(session: session)
                }

                quotaSection

                modelSelectorSection

                if let session {
                    quickActionsSection(session: session)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("\(agent.displayName) Console")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Context Window Breakdown

    @ViewBuilder
    private func contextWindowSection(session: AgentSession) -> some View {
        Section("Context Window") {
            if let ctx = session.contextUsage {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(ctx.compactSummary)
                            .font(.title3.weight(.bold).monospacedDigit())
                        Spacer()
                        if let pct = ctx.percentInt {
                            Text("\(pct)%")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(ctx.meterColor)
                        }
                    }

                    if let frac = ctx.usageFraction {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.16))
                                Capsule()
                                    .fill(ctx.meterColor.gradient)
                                    .frame(width: max(6, geo.size.width * frac))
                            }
                        }
                        .frame(height: 8)
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        metricTile(
                            title: "Active Context",
                            value: TokenFormatter.compact(ctx.usedTokens),
                            icon: "square.stack.3d.up.fill",
                            tint: ctx.meterColor
                        )
                        if let maxTok = ctx.maxTokens {
                            metricTile(
                                title: "Window Limit",
                                value: TokenFormatter.compact(maxTok),
                                icon: "arrow.up.left.and.arrow.down.right",
                                tint: .blue
                            )
                        }
                        if let cached = ctx.cachedTokens, cached > 0 {
                            metricTile(
                                title: "Cached Input",
                                value: TokenFormatter.compact(cached),
                                icon: "bolt.shield.fill",
                                tint: .teal
                            )
                        }
                        if let out = ctx.outputTokens, out > 0 {
                            metricTile(
                                title: "Last Output",
                                value: TokenFormatter.compact(out),
                                icon: "text.bubble.fill",
                                tint: .indigo
                            )
                        }
                        if let total = ctx.totalTokens, total > ctx.usedTokens {
                            metricTile(
                                title: "Cumulative",
                                value: TokenFormatter.compact(total),
                                icon: "sum",
                                tint: .purple
                            )
                        }
                        if let cr = ctx.creditsUsed, cr > 0 {
                            metricTile(
                                title: "Session Credits",
                                value: TokenFormatter.credits(cr),
                                icon: "sparkles",
                                tint: .orange
                            )
                        }
                    }
                    .padding(.top, 2)
                }
                .padding(.vertical, 4)
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "chart.bar.xaxis")
                        .foregroundStyle(.secondary)
                    Text("Token usage will appear once the session runs a turn.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func metricTile(title: String, value: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Quota & Credits

    @ViewBuilder
    private var quotaSection: some View {
        Section("Quota & Model Credits") {
            if let quota = runtime?.quota {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(quota.planLabel ?? agent.displayName, systemImage: agent.iconName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(agent.tint)
                        Spacer()
                        if let rem = quota.creditsRemaining {
                            Label("\(TokenFormatter.credits(rem)) \(quota.creditsUnit ?? "cr")", systemImage: "creditcard.fill")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.green.opacity(0.14), in: Capsule())
                                .foregroundStyle(.green)
                        } else if let used = quota.creditsUsed, used > 0 {
                            Label("\(TokenFormatter.credits(used)) cr used", systemImage: "flame.fill")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }

                    if let usedPct = quota.primaryUsedPercent {
                        let frac = min(1.0, max(0.0, usedPct / 100.0))
                        let leftPct = Int(max(0, min(100, 100.0 - usedPct)).rounded())
                        let barColor: Color = frac >= 0.9 ? .red : (frac >= 0.7 ? .orange : .green)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack {
                                Text("\(quota.primaryWindowLabel ?? "Window") Quota")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(leftPct)% remaining (\(Int(usedPct.rounded()))% used)")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(barColor)
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.secondary.opacity(0.16))
                                    Capsule()
                                        .fill(barColor.gradient)
                                        .frame(width: max(4, geo.size.width * frac))
                                }
                            }
                            .frame(height: 7)
                            if let resetDate = quota.primaryResetDate {
                                HStack(spacing: 4) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.caption2)
                                    Text("Resets \(resetDate, style: .relative)")
                                        .font(.caption2)
                                }
                                .foregroundStyle(.secondary)
                            }
                        }
                    }

                    if let note = quota.note, !note.isEmpty {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } else {
                Text("No local quota telemetry reported by \(agent.displayName).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Model Switcher

    @ViewBuilder
    private var modelSelectorSection: some View {
        let models = store.availableModels(for: agent)
        Section {
            if models.isEmpty {
                Text("No model catalog discovered for \(agent.displayName).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(models) { model in
                    let isSelected = activeModel == model.id
                    Button {
                        Haptics.selection()
                        if let session {
                            store.setModelOverride(model.id, for: session)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(model.displayName)
                                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                    if model.isDefault {
                                        Text("Default")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.secondary.opacity(0.14), in: Capsule())
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                HStack(spacing: 6) {
                                    Text(model.id)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                    if let badge = model.shortContextBadge {
                                        Text("· \(badge) ctx")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(agent.tint)
                            }
                        }
                    }
                    .disabled(session == nil)
                }
            }
        } header: {
            Text(session == nil ? "Available Models (\(models.count))" : "Switch Model for Next Turn")
        } footer: {
            if session != nil {
                Text("Selected model is applied to subsequent messages and queued prompts in this session.")
                    .font(.caption2)
            }
        }
    }

    // MARK: - Quick Actions

    @ViewBuilder
    private func quickActionsSection(session: AgentSession) -> some View {
        Section("Agent Actions") {
            if let onCompactContext, session.controllable {
                Button {
                    Haptics.impact(.medium)
                    dismiss()
                    onCompactContext()
                } label: {
                    Label("Compact Context (/compact)", systemImage: "arrow.down.right.and.arrow.up.left")
                }
            }
            if let onStartNewSession {
                Button {
                    Haptics.impact(.light)
                    dismiss()
                    onStartNewSession(session.agent, session.cwd)
                } label: {
                    Label("Start Fresh Session in Same Workspace", systemImage: "plus.bubble.fill")
                }
            }
            Button {
                Haptics.impact(.medium)
                let targetArchived = !session.archived
                dismiss()
                Task { _ = await store.setSessionArchived(session, archived: targetArchived) }
            } label: {
                if session.archived {
                    Label("Restore Archived Session", systemImage: "arrow.uturn.backward.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("Archive Session", systemImage: "archivebox")
                        .foregroundStyle(.orange)
                }
            }
            HStack {
                Label("Workspace", systemImage: "folder")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(session.cwd.isEmpty ? "~" : session.cwd)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }
}
