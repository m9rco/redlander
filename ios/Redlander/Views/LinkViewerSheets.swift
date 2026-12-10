import SafariServices
import SwiftUI
import UIKit

/// Native in-app Safari viewer for `http://` / `https://` links tapped inside messages.
struct InAppSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        config.barCollapsingEnabled = true
        let vc = SFSafariViewController(url: url, configuration: config)
        vc.dismissButtonStyle = .close
        return vc
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

/// Native remote file / directory / image viewer triggered when tapping `file://` links on iOS.
struct RemoteFileViewerSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let initialTarget: RemoteFileTarget

    @State private var targetStack: [RemoteFileTarget] = []
    @State private var result: FileReadResult?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var wrapLines = true
    @State private var renderMarkdown = true
    @State private var copiedPath = false
    @State private var copiedContent = false

    private var currentTarget: RemoteFileTarget {
        targetStack.last ?? initialTarget
    }

    private var isMarkdownFile: Bool {
        let lower = (result?.filename ?? currentTarget.displayName).lowercased()
        return lower.hasSuffix(".md") || lower.hasSuffix(".markdown")
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading && result == nil {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Fetching from \(store.activeHost?.name ?? "host")…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(currentTarget.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = errorMessage {
                    ContentUnavailableView {
                        Label("Unable to Open File", systemImage: "doc.questionmark")
                    } description: {
                        VStack(spacing: 8) {
                            Text(err)
                            Text(currentTarget.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                    } actions: {
                        Button {
                            UIPasteboard.general.string = currentTarget.path
                            Haptics.notify(.success)
                        } label: {
                            Label("Copy Path", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)

                        Button("Retry") {
                            Task { await loadCurrent() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else if let res = result {
                    VStack(spacing: 0) {
                        fileInfoBar(res)
                        Divider()

                        if res.isDirectory {
                            directoryListView(res)
                        } else if res.isBinary, let b64 = res.dataBase64,
                                  let data = Data(base64Encoded: b64),
                                  let img = UIImage(data: data)
                        {
                            imagePreviewView(img, res: res)
                        } else if res.isBinary {
                            ContentUnavailableView(
                                "Binary File",
                                systemImage: "doc.zipper",
                                description: Text("\(res.mimeType) · \(ByteCountFormatter.string(fromByteCount: Int64(res.sizeBytes), countStyle: .file))")
                            )
                        } else if let text = res.content {
                            if isMarkdownFile && renderMarkdown {
                                ScrollView {
                                    RichMessageView(text: text)
                                        .padding(14)
                                }
                                .background(Color(.systemBackground))
                            } else {
                                codeViewer(text: text, res: res)
                            }
                        }
                    }
                }
            }
            .navigationTitle(currentTarget.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if targetStack.count > 1 {
                        Button {
                            targetStack.removeLast()
                            Task { await loadCurrent() }
                        } label: {
                            Label("Back", systemImage: "chevron.left")
                        }
                    } else {
                        Button("Close") { dismiss() }
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if isMarkdownFile && result?.content != nil {
                        Button {
                            Haptics.selection()
                            renderMarkdown.toggle()
                        } label: {
                            Image(systemName: renderMarkdown ? "chevron.left.forwardslash.chevron.right" : "doc.richtext")
                        }
                        .accessibilityLabel(renderMarkdown ? "View Source" : "View Rendered Markdown")
                    } else if result?.content != nil {
                        Button {
                            Haptics.selection()
                            wrapLines.toggle()
                        } label: {
                            Image(systemName: wrapLines ? "arrow.right.to.line" : "text.alignleft")
                        }
                        .accessibilityLabel(wrapLines ? "Horizontal Scroll" : "Wrap Lines")
                    }

                    if let content = result?.content {
                        Menu {
                            Button {
                                UIPasteboard.general.string = result?.path ?? currentTarget.path
                                Haptics.notify(.success)
                                copiedPath = true
                            } label: {
                                Label("Copy Host Path", systemImage: "folder")
                            }
                            Button {
                                UIPasteboard.general.string = content
                                Haptics.notify(.success)
                                copiedContent = true
                            } label: {
                                Label("Copy File Contents", systemImage: "doc.on.doc")
                            }
                            ShareLink(item: content, subject: Text(currentTarget.displayName)) {
                                Label("Share…", systemImage: "square.and.arrow.up")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
            }
        }
        .task {
            if targetStack.isEmpty {
                targetStack = [initialTarget]
            }
            await loadCurrent()
        }
    }

    private func fileInfoBar(_ res: FileReadResult) -> some View {
        HStack(spacing: 8) {
            Text(res.path)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)

            Spacer(minLength: 4)

            if let s = currentTarget.startLine {
                let label = if let e = currentTarget.endLine, e > s { "L\(s)-\(e)" } else { "L\(s)" }
                Text(label)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.16), in: Capsule())
                    .foregroundStyle(.orange)
            }

            if !res.isDirectory {
                Text(ByteCountFormatter.string(fromByteCount: Int64(res.sizeBytes), countStyle: .file))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Button {
                UIPasteboard.general.string = res.path
                Haptics.notify(.success)
                withAnimation { copiedPath = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    withAnimation { copiedPath = false }
                }
            } label: {
                Image(systemName: copiedPath ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(copiedPath ? .green : .secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
    }

    private func directoryListView(_ res: FileReadResult) -> some View {
        List(res.entries) { entry in
            Button {
                Haptics.selection()
                targetStack.append(RemoteFileTarget(path: entry.path, startLine: nil, endLine: nil))
                Task { await loadCurrent() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                        .foregroundStyle(entry.isDirectory ? .blue : .secondary)
                        .frame(width: 22)
                    Text(entry.name)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    if !entry.isDirectory {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(entry.sizeBytes), countStyle: .file))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    private func imagePreviewView(_ image: UIImage, res: FileReadResult) -> some View {
        ScrollView([.horizontal, .vertical]) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity)
                .padding(12)
        }
        .background(Color(.systemGroupedBackground))
    }

    private func codeViewer(text: String, res: FileReadResult) -> some View {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let baseLine = res.startLine ?? 1
        let highlightStart = currentTarget.startLine
        let highlightEnd = currentTarget.endLine ?? highlightStart

        let content = ScrollViewReader { proxy in
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if res.truncated {
                        Label("Showing partial window (\(res.totalLines ?? lines.count) lines total)", systemImage: "info.circle")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { offset, line in
                        let lineNo = baseLine + offset
                        let isHighlighted: Bool = {
                            guard let hs = highlightStart, let he = highlightEnd else { return false }
                            return lineNo >= hs && lineNo <= he
                        }()
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(lineNo)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(isHighlighted ? .orange : .secondary)
                                .frame(minWidth: 34, alignment: .trailing)
                                .padding(.leading, 8)
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: !wrapLines, vertical: true)
                                .padding(.trailing, 10)
                        }
                        .padding(.vertical, 1.5)
                        .background(isHighlighted ? Color.orange.opacity(0.16) : Color.clear)
                        .overlay(alignment: .leading) {
                            if isHighlighted {
                                Rectangle().fill(Color.orange).frame(width: 3)
                            }
                        }
                        .id(lineNo)
                    }
                }
                .padding(.vertical, 8)
            }
            .onAppear {
                if let hs = highlightStart {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(hs, anchor: .center)
                        }
                    }
                }
            }
        }

        return Group {
            if wrapLines {
                content
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    content.frame(minWidth: UIScreen.main.bounds.width)
                }
            }
        }
        .background(Color(.systemBackground))
    }

    private func loadCurrent() async {
        isLoading = true
        errorMessage = nil
        result = nil
        do {
            result = try await store.readRemoteFile(
                path: currentTarget.path,
                startLine: currentTarget.startLine,
                endLine: currentTarget.endLine
            )
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

/// Full character-selectable text sheet (UITextView) for copying specific excerpts from any message.
struct SelectableTextSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String

    var body: some View {
        NavigationStack {
            SelectableTextView(text: text)
                .ignoresSafeArea(.container, edges: .bottom)
                .navigationTitle("Select Text")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            UIPasteboard.general.string = text
                            Haptics.notify(.success)
                        } label: {
                            Label("Copy All", systemImage: "doc.on.doc")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}

private struct SelectableTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.dataDetectorTypes = [.link]
        tv.font = UIFont.preferredFont(forTextStyle: .callout)
        tv.backgroundColor = .systemBackground
        tv.textContainerInset = UIEdgeInsets(top: 14, left: 12, bottom: 24, right: 12)
        tv.text = text
        return tv
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }
}
