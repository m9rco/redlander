import SwiftUI

struct NewSessionSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let onCreated: (AgentSession) -> Void

    @State private var selectedAgent: AgentKind = .codex
    @State private var cwd: String = ""
    @State private var model: String = ""
    @State private var prompt: String = ""
    @State private var isCreating = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Agent") {
                    Picker("Target Agent", selection: $selectedAgent) {
                        ForEach(AgentKind.allCases) { kind in
                            Label(kind.displayName, systemImage: kind.iconName).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Workspace Directory") {
                    TextField("/Users/you/project", text: $cwd)
                        .font(.footnote.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)

                    if !store.workspaces.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(store.workspaces.prefix(8), id: \.self) { path in
                                    Button {
                                        cwd = path
                                    } label: {
                                        Text(URL(fileURLWithPath: path).lastPathComponent)
                                            .font(.caption)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(
                                                cwd == path ? selectedAgent.tint : Color.secondary.opacity(0.15),
                                                in: Capsule()
                                            )
                                            .foregroundStyle(cwd == path ? .white : .primary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                Section("Prompt") {
                    TextField("Describe the task to run on your Mac…", text: $prompt, axis: .vertical)
                        .lineLimit(4...10)
                }

                Section("Optional Model Override") {
                    TextField("Leave blank for agent default", text: $model)
                        .font(.footnote.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("New Agent Task")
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
                            Text("Start").fontWeight(.semibold)
                        }
                    }
                    .disabled(isCreating || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if cwd.isEmpty, let first = store.workspaces.first {
                    cwd = first
                }
            }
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
                model: model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : model
            )
            isCreating = false
            dismiss()
            onCreated(created)
        } catch {
            isCreating = false
            errorMessage = error.localizedDescription
        }
    }
}
