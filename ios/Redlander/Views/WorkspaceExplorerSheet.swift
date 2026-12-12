import SwiftUI

/// Interactive Workspace Git Diff, Session Artifacts/Media & Remote File Tree Explorer.
struct WorkspaceExplorerSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let initialCwd: String
    var sessionEntries: [TranscriptEntry] = []
    var initialTab: ExplorerTab = .git

    enum ExplorerTab: String, CaseIterable, Identifiable {
        case git = "Git"
        case session = "Artifacts"
        case files = "Files"
        var id: String { rawValue }
    }

    struct GitDiffRequest: Identifiable, Hashable {
        let id = UUID()
        let title: String
        let subtitle: String?
        let cwd: String
        let path: String?
        let staged: Bool
        let commit: String?
        let fullFilePath: String?
    }

    @State private var selectedTab: ExplorerTab = .git
    @State private var gitStatus: GitStatusResult?
    @State private var isLoadingGit = false
    @State private var gitError: String?
    @State private var activeDiffRequest: GitDiffRequest?

    @State private var dirStack: [String] = []
    @State private var dirResult: FileReadResult?
    @State private var isLoadingDir = false
    @State private var dirError: String?
    @State private var fileFilter = ""
    @State private var openedFile: RemoteFileTarget?
    @State private var copiedCwd = false

    private var currentDir: String {
        dirStack.last ?? initialCwd
    }

    private var filteredEntries: [FileDirEntry] {
        let entries = dirResult?.entries ?? []
        let q = fileFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return entries }
        return entries.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Segmented switcher: Git | Files
                Picker("Explorer Mode", selection: $selectedTab) {
                    ForEach(ExplorerTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Color(.secondarySystemBackground))

                Divider()

                Group {
                    switch selectedTab {
                    case .git:
                        gitTabBody
                    case .session:
                        sessionArtifactsTabBody
                    case .files:
                        filesTabBody
                    }
                }
            }
            .navigationTitle(workspaceTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Haptics.impact(.light)
                        Task {
                            if selectedTab == .git {
                                await loadGitStatus()
                            } else {
                                await loadDirectory(currentDir)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")
                }
            }
            .sheet(item: $activeDiffRequest) { req in
                GitDiffViewerSheet(
                    request: req,
                    onOpenFullFile: { fullPath in
                        activeDiffRequest = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            openedFile = RemoteFileTarget(path: fullPath, startLine: nil, endLine: nil)
                        }
                    }
                )
            }
            .sheet(item: $openedFile) { target in
                RemoteFileViewerSheet(initialTarget: target)
            }
        }
        .task {
            selectedTab = initialTab
            if dirStack.isEmpty && !initialCwd.isEmpty {
                dirStack = [initialCwd]
            }
            if !initialCwd.isEmpty {
                async let g: Void = loadGitStatus()
                async let d: Void = loadDirectory(initialCwd)
                _ = await (g, d)
                // If this workspace isn't a git repo and we landed on Git, switch cleanly.
                if selectedTab == .git, let status = gitStatus, !status.isRepo {
                    selectedTab = sessionEntries.isEmpty ? .files : .session
                }
            } else if selectedTab != .session {
                selectedTab = .session
            }
        }
        .onChange(of: selectedTab) { _, tab in
            Haptics.selection()
            if tab == .files && dirResult == nil && !isLoadingDir {
                Task { await loadDirectory(currentDir) }
            } else if tab == .git && gitStatus == nil && !isLoadingGit {
                Task { await loadGitStatus() }
            }
        }
    }

    private var workspaceTitle: String {
        let norm = initialCwd.replacingOccurrences(of: "\\", with: "/")
        return norm.split(separator: "/").last.map(String.init) ?? "Review & Files"
    }

    // MARK: - Session Artifacts, Diffs & Media Tab

    private struct SessionArtifactFile: Identifiable, Hashable {
        var id: String { path }
        let path: String
        let label: String
        let kind: String // "edit" | "artifact" | "read"
    }

    private var extractedSessionMedia: [InlineMediaRef] {
        var seen = Set<String>()
        var out: [InlineMediaRef] = []
        for entry in sessionEntries.reversed() {
            for ref in RichMessageView.extractAllMediaRefs(from: entry.text, maxCount: 6) {
                if seen.insert(ref.rawTarget).inserted {
                    out.append(ref)
                }
            }
            if out.count >= 40 { break }
        }
        return out
    }

    private var extractedFileChanges: [TranscriptEntry] {
        sessionEntries.reversed().filter { $0.kind == .fileChange }
    }

    private var extractedArtifactFiles: [SessionArtifactFile] {
        var seen = Set<String>()
        var out: [SessionArtifactFile] = []
        let pattern = #"file://(/[^)\s"'`]+)|(/[A-Za-z0-9._/\-]+\.(?:md|html|htm|zip|pdf|json|csv|txt|swift|rs|py|ts|tsx|js|lua))"#
        let regex = try? NSRegularExpression(pattern: pattern)

        for entry in sessionEntries.reversed() {
            if let p = entry.interaction?.artifactPath, !p.isEmpty, seen.insert(p).inserted {
                let name = (p as NSString).lastPathComponent
                out.append(SessionArtifactFile(path: p, label: name, kind: "artifact"))
            }
            if let p = entry.toolArgs, p.hasPrefix("/"), entry.kind == .fileChange, seen.insert(p).inserted {
                let name = (p as NSString).lastPathComponent
                out.append(SessionArtifactFile(path: p, label: name, kind: "edit"))
            }
            if let regex, entry.kind == .assistant {
                let ns = entry.text as NSString
                let matches = regex.matches(in: entry.text, range: NSRange(location: 0, length: ns.length))
                for m in matches {
                    let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
                    guard r.location != NSNotFound else { continue }
                    let raw = ns.substring(with: r).removingPercentEncoding ?? ns.substring(with: r)
                    if seen.insert(raw).inserted {
                        let name = (raw as NSString).lastPathComponent
                        out.append(SessionArtifactFile(path: raw, label: name, kind: "artifact"))
                    }
                }
            }
            if out.count >= 40 { break }
        }
        return out
    }

    private var sessionArtifactsTabBody: some View {
        List {
            if extractedSessionMedia.isEmpty && extractedFileChanges.isEmpty && extractedArtifactFiles.isEmpty {
                ContentUnavailableView(
                    "No Session Artifacts Yet",
                    systemImage: "sparkles.rectangle.stack",
                    description: Text("Images, videos, modified files, HTML galleries, and Markdown plans from this conversation automatically collect here.")
                )
                .listRowBackground(Color.clear)
            } else {
                if !extractedSessionMedia.isEmpty {
                    Section("Media & Screenshots (\(extractedSessionMedia.count))") {
                        LazyVGrid(
                            columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                            spacing: 10
                        ) {
                            ForEach(extractedSessionMedia) { item in
                                InlineMediaCardView(item: item, isHero: false, isUserBubble: false)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                if !extractedFileChanges.isEmpty {
                    Section("File Edits in Session (\(extractedFileChanges.count))") {
                        ForEach(extractedFileChanges) { fc in
                            Button {
                                Haptics.selection()
                                if let p = fc.toolArgs, !p.isEmpty {
                                    openedFile = RemoteFileTarget(path: p, startLine: nil, endLine: nil)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "doc.badge.gearshape.fill")
                                            .font(.caption)
                                            .foregroundStyle(.purple)
                                        Text(fc.text)
                                            .font(.caption.monospaced().weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        Spacer()
                                        if fc.toolArgs != nil {
                                            Image(systemName: "chevron.right")
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                        }
                                    }
                                    if let diff = fc.toolOutput, !diff.isEmpty {
                                        Text(diff.split(separator: "\n").prefix(3).joined(separator: "\n"))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !extractedArtifactFiles.isEmpty {
                    Section("Documents & Files (\(extractedArtifactFiles.count))") {
                        ForEach(extractedArtifactFiles) { file in
                            Button {
                                Haptics.selection()
                                openedFile = RemoteFileTarget(path: file.path, startLine: nil, endLine: nil)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: file.path.hasSuffix(".html") ? "globe" : (file.path.hasSuffix(".md") ? "doc.richtext" : "doc.text"))
                                        .font(.subheadline)
                                        .foregroundStyle(file.kind == "edit" ? .purple : .blue)
                                        .frame(width: 24)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(file.label)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(file.path)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Git Tab

    @ViewBuilder
    private var gitTabBody: some View {
        if isLoadingGit && gitStatus == nil {
            VStack(spacing: 12) {
                ProgressView()
                Text("Inspecting Git workspace…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err = gitError, gitStatus == nil {
            ContentUnavailableView {
                Label("Git Status Failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(err)
            } actions: {
                Button("Retry") {
                    Task { await loadGitStatus() }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if let status = gitStatus, !status.isRepo {
            ContentUnavailableView {
                Label("Not a Git Repository", systemImage: "arrow.triangle.branch")
            } description: {
                Text(initialCwd)
                    .font(.caption.monospaced())
            } actions: {
                Button {
                    selectedTab = .files
                } label: {
                    Label("Browse Files", systemImage: "folder.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        } else if let status = gitStatus {
            List {
                // Branch & Summary Header
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(status.branch.isEmpty ? "HEAD" : status.branch)
                                .font(.subheadline.weight(.bold).monospaced())
                                .lineLimit(1)

                            if status.ahead > 0 {
                                HStack(spacing: 2) {
                                    Image(systemName: "arrow.up")
                                        .font(.system(size: 9, weight: .bold))
                                    Text("\(status.ahead)")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.14), in: Capsule())
                                .foregroundStyle(.green)
                            }
                            if status.behind > 0 {
                                HStack(spacing: 2) {
                                    Image(systemName: "arrow.down")
                                        .font(.system(size: 9, weight: .bold))
                                    Text("\(status.behind)")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                }
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                                .foregroundStyle(.orange)
                            }

                            Spacer()
                        }

                        Text(status.root)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)

                        if !status.files.isEmpty {
                            let stagedCount = status.files.filter(\.staged).count
                            HStack(spacing: 8) {
                                Button {
                                    Haptics.impact(.light)
                                    activeDiffRequest = GitDiffRequest(
                                        title: "All Changes",
                                        subtitle: "\(status.files.count) modified file(s)",
                                        cwd: status.root,
                                        path: nil,
                                        staged: false,
                                        commit: nil,
                                        fullFilePath: nil
                                    )
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "doc.text.magnifyingglass")
                                            .font(.caption2.weight(.semibold))
                                        Text("All Diff (\(status.files.count))")
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .fixedSize(horizontal: true, vertical: false)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                if stagedCount > 0 {
                                    Button {
                                        Haptics.impact(.light)
                                        activeDiffRequest = GitDiffRequest(
                                            title: "Staged Changes",
                                            subtitle: "\(stagedCount) staged file(s)",
                                            cwd: status.root,
                                            path: nil,
                                            staged: true,
                                            commit: nil,
                                            fullFilePath: nil
                                        )
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "checkmark.circle")
                                                .font(.caption2.weight(.semibold))
                                            Text("Staged (\(stagedCount))")
                                                .font(.caption.weight(.semibold))
                                                .lineLimit(1)
                                        }
                                        .fixedSize(horizontal: true, vertical: false)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Changed Files
                Section {
                    if status.files.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                            Text("Working tree clean")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(status.files) { change in
                            Button {
                                Haptics.selection()
                                let joinedPath = joinHostPath(root: status.root, relative: change.path)
                                activeDiffRequest = GitDiffRequest(
                                    title: change.filename,
                                    subtitle: change.path,
                                    cwd: status.root,
                                    path: change.path,
                                    staged: change.staged && !change.unstaged,
                                    commit: nil,
                                    fullFilePath: change.code.contains("D") ? nil : joinedPath
                                )
                            } label: {
                                HStack(spacing: 10) {
                                    Text(change.shortBadge)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(change.badgeColor)
                                        .frame(width: 28, height: 22)
                                        .background(change.badgeColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(change.filename)
                                            .font(.subheadline.weight(.medium).monospaced())
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        if let dir = change.directoryPath {
                                            Text(dir)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.head)
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    if change.staged && change.unstaged {
                                        Text("S+M")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.blue)
                                    } else if change.staged {
                                        Text("staged")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.green)
                                    } else if change.untracked {
                                        Text("new")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.green)
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("Changes (\(status.files.count))")
                }

                // Recent Commits
                if !status.recentCommits.isEmpty {
                    Section {
                        ForEach(status.recentCommits) { commit in
                            Button {
                                Haptics.selection()
                                activeDiffRequest = GitDiffRequest(
                                    title: commit.shortHash,
                                    subtitle: commit.subject,
                                    cwd: status.root,
                                    path: nil,
                                    staged: false,
                                    commit: commit.hash,
                                    fullFilePath: nil
                                )
                            } label: {
                                HStack(alignment: .top, spacing: 10) {
                                    Text(commit.shortHash)
                                        .font(.caption2.weight(.bold).monospaced())
                                        .foregroundStyle(.blue)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(Color.blue.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(commit.subject)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        HStack(spacing: 6) {
                                            Text(commit.author)
                                            Text("·")
                                            Text(commit.relativeTime)
                                        }
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    }

                                    Spacer(minLength: 4)

                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .padding(.top, 4)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("Recent Commits")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable {
                await loadGitStatus()
            }
        }
    }

    // MARK: - Files Tab

    private var filesTabBody: some View {
        VStack(spacing: 0) {
            // Breadcrumb & Navigation bar
            HStack(spacing: 8) {
                if dirStack.count > 1 {
                    Button {
                        Haptics.selection()
                        dirStack.removeLast()
                        fileFilter = ""
                        Task { await loadDirectory(currentDir) }
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                } else if let parent = parentDirectory(of: currentDir) {
                    Button {
                        Haptics.selection()
                        dirStack = [parent]
                        fileFilter = ""
                        Task { await loadDirectory(parent) }
                    } label: {
                        Image(systemName: "arrow.up.to.line")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("Parent Directory")
                }

                Text(dirResult?.path ?? currentDir)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)

                Spacer(minLength: 4)

                Button {
                    UIPasteboard.general.string = dirResult?.path ?? currentDir
                    Haptics.notify(.success)
                    withAnimation { copiedCwd = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        withAnimation { copiedCwd = false }
                    }
                } label: {
                    Image(systemName: copiedCwd ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                        .foregroundStyle(copiedCwd ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemBackground))

            // Quick filter bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Filter files in folder…", text: $fileFilter)
                    .font(.subheadline)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !fileFilter.isEmpty {
                    Button {
                        fileFilter = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if isLoadingDir && dirResult == nil {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Loading directory…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = dirError, dirResult == nil {
                ContentUnavailableView {
                    Label("Unable to List Folder", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(err)
                } actions: {
                    Button("Retry") {
                        Task { await loadDirectory(currentDir) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if filteredEntries.isEmpty {
                ContentUnavailableView(
                    fileFilter.isEmpty ? "Empty Folder" : "No Matching Files",
                    systemImage: fileFilter.isEmpty ? "folder" : "magnifyingglass"
                )
            } else {
                List(filteredEntries) { entry in
                    Button {
                        Haptics.selection()
                        if entry.isDirectory {
                            dirStack.append(entry.path)
                            fileFilter = ""
                            Task { await loadDirectory(entry.path) }
                        } else {
                            openedFile = RemoteFileTarget(path: entry.path, startLine: nil, endLine: nil)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            let (icon, color) = fileIconAndColor(for: entry)
                            Image(systemName: icon)
                                .font(.subheadline)
                                .foregroundStyle(color)
                                .frame(width: 22)

                            Text(entry.name)
                                .font(.subheadline.monospaced())
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            if entry.isDirectory {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            } else {
                                Text(ByteCountFormatter.string(fromByteCount: Int64(entry.sizeBytes), countStyle: .file))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                .refreshable {
                    await loadDirectory(currentDir)
                }
            }
        }
    }

    // MARK: - Helpers & Loaders

    private func loadGitStatus() async {
        guard !initialCwd.isEmpty else { return }
        isLoadingGit = true
        gitError = nil
        do {
            gitStatus = try await store.fetchGitStatus(cwd: initialCwd)
        } catch {
            gitError = error.localizedDescription
        }
        isLoadingGit = false
    }

    private func loadDirectory(_ path: String) async {
        guard !path.isEmpty else { return }
        isLoadingDir = true
        dirError = nil
        do {
            dirResult = try await store.readRemoteFile(path: path)
        } catch {
            dirError = error.localizedDescription
        }
        isLoadingDir = false
    }

    private func joinHostPath(root: String, relative: String) -> String {
        let useBackslash = root.contains("\\") && !root.contains("/")
        let sep = useBackslash ? "\\" : "/"
        let cleanRoot = root.trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let cleanRel = useBackslash ? relative.replacingOccurrences(of: "/", with: "\\") : relative
        if root.hasPrefix("/") {
            return "/\(cleanRoot)\(sep)\(cleanRel)"
        }
        return "\(cleanRoot)\(sep)\(cleanRel)"
    }

    private func parentDirectory(of path: String) -> String? {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let trimmed = normalized.hasSuffix("/") && normalized.count > 1
            ? String(normalized.dropLast())
            : normalized
        guard let idx = trimmed.lastIndex(of: "/"), idx > trimmed.startIndex else {
            return trimmed.hasPrefix("/") && trimmed != "/" ? "/" : nil
        }
        let parent = String(trimmed[..<idx])
        // Preserve Windows drive root `C:/`
        if parent.count == 2 && parent.hasSuffix(":") {
            return parent + "/"
        }
        return parent
    }

    private func fileIconAndColor(for entry: FileDirEntry) -> (String, Color) {
        if entry.isDirectory {
            return ("folder.fill", .blue)
        }
        switch InlineMediaKind.detect(from: entry.name) {
        case .image: return ("photo.fill", .green)
        case .video: return ("film.fill", .orange)
        case nil: break
        }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return ("swift", .orange)
        case "rs": return ("gearshape.fill", Color(red: 0.85, green: 0.36, blue: 0.18))
        case "md", "markdown": return ("doc.richtext", .purple)
        case "json", "yaml", "yml", "toml": return ("curlybraces", .teal)
        case "sh", "zsh", "bash", "ps1": return ("terminal.fill", .green)
        default:
            let lang = SyntaxHighlighter.Language.resolve(hint: nil, filename: entry.name)
            return lang == .plain ? ("doc.text", .secondary) : ("doc.text.fill", lang.badgeColor)
        }
    }
}

// MARK: - Full-Screen Unified Diff Viewer Sheet

private struct GitDiffViewerSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let request: WorkspaceExplorerSheet.GitDiffRequest
    let onOpenFullFile: (String) -> Void

    @State private var diffResult: GitDiffResult?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var wrapLines = false
    @State private var copied = false

    private var diffLines: [String] {
        guard let text = diffResult?.diff, !text.isEmpty else { return [] }
        return text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    private var stats: (added: Int, deleted: Int) {
        var added = 0
        var deleted = 0
        for l in diffLines {
            if l.hasPrefix("+") && !l.hasPrefix("+++") {
                added += 1
            } else if l.hasPrefix("-") && !l.hasPrefix("---") {
                deleted += 1
            }
        }
        return (added, deleted)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && diffResult == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Loading diff…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = errorMessage {
                    ContentUnavailableView("Unable to Load Diff", systemImage: "exclamationmark.triangle", description: Text(err))
                } else if diffLines.isEmpty {
                    ContentUnavailableView("No Diff Output", systemImage: "checkmark.circle", description: Text("This file has no textual diff changes."))
                } else {
                    VStack(spacing: 0) {
                        diffStatsBar
                        Divider()
                        diffScrollBody
                    }
                }
            }
            .navigationTitle(request.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let fullPath = request.fullFilePath {
                        Button {
                            Haptics.impact(.light)
                            onOpenFullFile(fullPath)
                        } label: {
                            Image(systemName: "doc.text.magnifyingglass")
                        }
                        .accessibilityLabel("Open Full File")
                    }

                    Button {
                        Haptics.selection()
                        wrapLines.toggle()
                    } label: {
                        Image(systemName: wrapLines ? "arrow.right.to.line" : "text.alignleft")
                    }
                    .accessibilityLabel("Toggle Line Wrap")

                    if let diff = diffResult?.diff, !diff.isEmpty {
                        Button {
                            UIPasteboard.general.string = diff
                            Haptics.notify(.success)
                            withAnimation { copied = true }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                                withAnimation { copied = false }
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .foregroundStyle(copied ? .green : .accentColor)
                        }
                        .accessibilityLabel("Copy Diff")
                    }
                }
            }
        }
        .task {
            isLoading = true
            errorMessage = nil
            do {
                diffResult = try await store.fetchGitDiff(
                    cwd: request.cwd,
                    path: request.path,
                    staged: request.staged,
                    commit: request.commit
                )
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    private var diffStatsBar: some View {
        let s = stats
        return HStack(spacing: 8) {
            if let sub = request.subtitle, !sub.isEmpty {
                Text(sub)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 4)
            if s.added > 0 {
                Text("+\(s.added)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.14), in: Capsule())
            }
            if s.deleted > 0 {
                Text("-\(s.deleted)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.14), in: Capsule())
            }
            if diffResult?.truncated == true {
                Text("truncated")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemBackground))
    }

    private var diffScrollBody: some View {
        let list = ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diffLines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(diffLineColor(line))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: !wrapLines, vertical: true)
                        .background(diffLineBackground(line))
                }
            }
            .padding(.vertical, 8)
        }

        return Group {
            if wrapLines {
                list
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    list.frame(minWidth: UIScreen.main.bounds.width)
                }
            }
        }
        .background(Color(.systemBackground))
    }

    private func diffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        if line.hasPrefix("@@") { return .blue }
        if line.hasPrefix("diff ") || line.hasPrefix("index ") || line.hasPrefix("+++") || line.hasPrefix("---") {
            return .secondary
        }
        return .primary
    }

    private func diffLineBackground(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.12) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.12) }
        if line.hasPrefix("@@") { return Color.blue.opacity(0.10) }
        if line.hasPrefix("diff --git") { return Color(.secondarySystemBackground) }
        return .clear
    }
}
