import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct NewSessionSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var initialAgent: AgentKind? = nil
    var initialCwd: String? = nil
    let onCreated: (AgentSession) -> Void

    @State private var selectedAgent: AgentKind
    @State private var cwd: String
    @State private var selectedModel: String = ""
    @State private var customModel: String = ""
    @State private var prompt: String = ""
    @State private var pendingAttachments: [PendingAttachment] = []
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showFileImporter = false
    @State private var isCreating = false
    @State private var errorMessage: String?
    @State private var didInitialize = false

    init(
        initialAgent: AgentKind? = nil,
        initialCwd: String? = nil,
        onCreated: @escaping (AgentSession) -> Void
    ) {
        self.initialAgent = initialAgent
        self.initialCwd = initialCwd
        self.onCreated = onCreated
        _selectedAgent = State(initialValue: initialAgent ?? .codex)
        _cwd = State(initialValue: initialCwd ?? "")
    }

    private let starterTemplates: [(title: String, icon: String, text: String)] = [
        ("Review Changes", "doc.text.magnifyingglass", "Inspect git status and recent changes, summarize risks and next steps."),
        ("Run Tests", "checkmark.seal.fill", "Run the project's test suite and fix any failing tests."),
        ("Explore Repo", "map.fill", "Summarize the architecture and key modules of this repository."),
    ]

    private var modelsForAgent: [AgentModelOption] {
        store.availableModels(for: selectedAgent)
    }

    private var selectedRuntime: AgentRuntimeInfo? {
        store.runtimeInfo(for: selectedAgent)
    }

    private var resolvedModel: String? {
        let custom = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        let picked = selectedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return picked.isEmpty ? nil : picked
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Select Agent") {
                    HStack(spacing: 10) {
                        ForEach(AgentKind.allCases) { kind in
                            let info = store.runtimeInfo(for: kind)
                            let ready = info?.controllable ?? true
                            let isSelected = selectedAgent == kind
                            Button {
                                Haptics.selection()
                                selectedAgent = kind
                                syncDefaultModel(for: kind)
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack(alignment: .topTrailing) {
                                        Image(systemName: kind.iconName)
                                            .font(.system(size: 17, weight: .semibold))
                                            .foregroundStyle(isSelected ? .white : kind.tint)
                                            .frame(width: 38, height: 38)
                                            .background(
                                                isSelected ? kind.tint : kind.tint.opacity(0.14),
                                                in: RoundedRectangle(cornerRadius: 10)
                                            )
                                            .fixedSize()
                                        Circle()
                                            .fill(ready ? Color.green : Color.orange)
                                            .frame(width: 8, height: 8)
                                            .offset(x: 3, y: -3)
                                    }
                                    Text(kind.shortBadge)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isSelected ? kind.tint : .primary)
                                    Text(ready ? "Ready" : "Read-only")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(
                                    isSelected ? kind.tint.opacity(0.12) : Color(.secondarySystemGroupedBackground),
                                    in: RoundedRectangle(cornerRadius: 14)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14)
                                        .stroke(isSelected ? kind.tint : Color.primary.opacity(0.06), lineWidth: isSelected ? 1.5 : 1)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    .listRowBackground(Color.clear)

                    if let quota = selectedRuntime?.quota, let badge = quota.compactBadgeText {
                        HStack(spacing: 6) {
                            Image(systemName: "gauge.with.dots.needle.33percent")
                                .font(.caption)
                                .foregroundStyle(selectedAgent.tint)
                            Text(quota.planLabel ?? selectedAgent.displayName)
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text(badge)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Model") {
                    if !modelsForAgent.isEmpty {
                        Picker("Model", selection: $selectedModel) {
                            Text("Agent Default (\(selectedRuntime?.defaultModel ?? "Auto"))")
                                .tag("")
                            ForEach(modelsForAgent) { m in
                                HStack {
                                    Text(m.displayName)
                                    if let ctx = m.shortContextBadge {
                                        Text("· \(ctx)")
                                    }
                                }
                                .tag(m.id)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    TextField("Or enter custom model ID (optional)", text: $customModel)
                        .font(.footnote.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                Section("Workspace Directory") {
                    TextField("/Users/you/project", text: $cwd)
                        .font(.footnote.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    if !store.workspaces.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(store.workspaces.prefix(10), id: \.self) { path in
                                    let normalized = path.replacingOccurrences(of: "\\", with: "/")
                                    let label = normalized.split(separator: "/").last.map(String.init) ?? path
                                    Button {
                                        Haptics.selection()
                                        cwd = path
                                    } label: {
                                        Label(label, systemImage: "folder.fill")
                                            .font(.caption.weight(.medium))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(
                                                cwd == path ? selectedAgent.tint : Color.secondary.opacity(0.14),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(cwd == path ? .white : .primary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }

                Section("Initial Prompt") {
                    TextField("Describe the task to launch on \(store.activeHost?.name ?? "host")…", text: $prompt, axis: .vertical)
                        .lineLimit(4...10)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(starterTemplates, id: \.title) { tpl in
                                Button {
                                    Haptics.selection()
                                    prompt = tpl.text
                                } label: {
                                    Label(tpl.title, systemImage: tpl.icon)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(Color(.tertiarySystemFill), in: Capsule())
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }

                Section("Attachments (Optional)") {
                    HStack(spacing: 10) {
                        Button {
                            Haptics.selection()
                            showPhotoPicker = true
                        } label: {
                            Label("Photos", systemImage: "photo.on.rectangle.angled")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.borderless)

                        Button {
                            Haptics.selection()
                            showFileImporter = true
                        } label: {
                            Label("Files", systemImage: "doc.badge.plus")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                        }
                        .buttonStyle(.borderless)

                        if UIPasteboard.general.hasImages {
                            Button {
                                if let img = UIPasteboard.general.image,
                                   let att = AttachmentLoader.fromUIImage(img, filename: "clipboard-\(Int(Date().timeIntervalSince1970)).jpg")
                                {
                                    pendingAttachments.append(att)
                                    Haptics.notify(.success)
                                }
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.borderless)
                        }
                    }

                    if !pendingAttachments.isEmpty {
                        AttachmentPreviewStrip(attachments: pendingAttachments) { target in
                            pendingAttachments.removeAll { $0.id == target.id }
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("New Agent Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await submit() }
                    } label: {
                        if isCreating {
                            ProgressView()
                        } else {
                            Label("Launch \(selectedAgent.shortBadge)", systemImage: "paperplane.fill")
                                .fontWeight(.semibold)
                                .foregroundStyle(selectedAgent.tint)
                        }
                    }
                    .disabled(
                        isCreating
                            || (prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pendingAttachments.isEmpty)
                            || (selectedRuntime?.controllable == false)
                    )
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
                            errorMessage = error.localizedDescription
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
                            pendingAttachments.append(try AttachmentLoader.fromFileURL(url))
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                case let .failure(err):
                    errorMessage = err.localizedDescription
                }
            }
            .onAppear {
                guard !didInitialize else { return }
                didInitialize = true
                if let initialAgent {
                    selectedAgent = initialAgent
                } else if let firstReady = store.hostOverview?.agents.first(where: { $0.controllable }) {
                    selectedAgent = firstReady.agent
                }
                if let initialCwd, !initialCwd.isEmpty {
                    cwd = initialCwd
                } else if cwd.isEmpty, let first = store.workspaces.first {
                    cwd = first
                }
                syncDefaultModel(for: selectedAgent)
            }
        }
    }

    private func syncDefaultModel(for agent: AgentKind) {
        if let def = store.runtimeInfo(for: agent)?.defaultModel,
           store.availableModels(for: agent).contains(where: { $0.id == def })
        {
            selectedModel = def
        } else {
            selectedModel = ""
        }
    }

    private func submit() async {
        isCreating = true
        errorMessage = nil
        do {
            let created = try await store.createNewSession(
                agent: selectedAgent,
                cwd: cwd.trimmingCharacters(in: .whitespacesAndNewlines),
                prompt: prompt,
                model: resolvedModel,
                attachments: pendingAttachments
            )
            Haptics.notify(.success)
            isCreating = false
            dismiss()
            onCreated(created)
        } catch {
            Haptics.notify(.error)
            isCreating = false
            errorMessage = error.localizedDescription
        }
    }
}
