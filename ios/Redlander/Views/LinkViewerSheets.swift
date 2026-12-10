import AVKit
import CryptoKit
import SafariServices
import SwiftUI
import UIKit

/// In-memory + temp-disk cache for fetched remote host images and streamed videos so
/// scrolling or reopening screenshots/recordings is instantaneous.
final class RemoteMediaCache {
    static let shared = RemoteMediaCache()

    private let imageCache = NSCache<NSString, UIImage>()
    private let diskDir: URL

    private init() {
        imageCache.countLimit = 80
        imageCache.totalCostLimit = 80 * 1024 * 1024
        diskDir = FileManager.default.temporaryDirectory.appendingPathComponent("redlander-media-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    private func hashKey(hostScope: String, path: String) -> String {
        let digest = SHA256.hash(data: Data("\(hostScope)::\(path)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func image(hostScope: String, path: String) -> UIImage? {
        imageCache.object(forKey: hashKey(hostScope: hostScope, path: path) as NSString)
    }

    func store(image: UIImage, hostScope: String, path: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        imageCache.setObject(image, forKey: hashKey(hostScope: hostScope, path: path) as NSString, cost: max(1, cost))
    }

    func diskURL(hostScope: String, path: String, ext: String) -> URL {
        diskDir.appendingPathComponent("\(hashKey(hostScope: hostScope, path: path)).\(ext)")
    }
}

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

/// Interactive pinch-to-zoom + double-tap zoom + pan image viewer.
struct ZoomableImageView: View {
    let image: UIImage

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            let next = lastScale * value
                            scale = min(6.0, max(1.0, next))
                        }
                        .onEnded { _ in
                            if scale <= 1.02 {
                                withAnimation(.spring(duration: 0.22)) {
                                    scale = 1.0
                                    offset = .zero
                                }
                                lastScale = 1.0
                                lastOffset = .zero
                            } else {
                                lastScale = scale
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            guard scale > 1.02 else { return }
                            offset = CGSize(
                                width: lastOffset.width + value.translation.width,
                                height: lastOffset.height + value.translation.height
                            )
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        }
                )
                .onTapGesture(count: 2) {
                    Haptics.selection()
                    withAnimation(.spring(duration: 0.25)) {
                        if scale > 1.2 {
                            scale = 1.0
                            offset = .zero
                            lastScale = 1.0
                            lastOffset = .zero
                        } else {
                            scale = 2.6
                            lastScale = 2.6
                        }
                    }
                }
        }
        .background(Color.black)
    }
}

/// Direct full-screen viewer for remote web image/video URLs (`https://...png` / `https://...mp4`).
struct WebMediaViewerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let media: InlineMediaRef

    @State private var player: AVPlayer?
    @State private var loadedImage: UIImage?
    @State private var loadError: String?
    @State private var savedToast = false

    var body: some View {
        NavigationStack {
            Group {
                if case let .webURL(url) = media.source {
                    if media.kind == .video {
                        if let player {
                            VideoPlayer(player: player)
                                .ignoresSafeArea(edges: .bottom)
                        } else {
                            ProgressView("Preparing video…")
                        }
                    } else if let img = loadedImage {
                        ZoomableImageView(image: img)
                            .ignoresSafeArea(edges: .bottom)
                    } else if let err = loadError {
                        ContentUnavailableView("Unable to Load Image", systemImage: "photo.badge.exclamationmark", description: Text(err))
                    } else {
                        ProgressView("Loading image…")
                    }
                }
            }
            .navigationTitle(media.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let img = loadedImage {
                        Button {
                            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                            Haptics.notify(.success)
                            savedToast = true
                        } label: {
                            Image(systemName: savedToast ? "checkmark" : "square.and.arrow.down")
                        }
                    }
                    if case let .webURL(url) = media.source {
                        ShareLink(item: url) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    }
                }
            }
        }
        .task {
            guard case let .webURL(url) = media.source else { return }
            if media.kind == .video {
                let p = AVPlayer(url: url)
                player = p
                p.play()
            } else {
                do {
                    let (data, _) = try await URLSession.shared.data(from: url)
                    if let img = UIImage(data: data) {
                        loadedImage = img
                    } else {
                        loadError = "Unsupported image format"
                    }
                } catch {
                    loadError = error.localizedDescription
                }
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}

/// Native remote file / directory / zoomable image / chunked AVPlayer video viewer
/// triggered when tapping `file://` links or inline media cards on iOS.
struct RemoteFileViewerSheet: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let initialTarget: RemoteFileTarget

    @State private var targetStack: [RemoteFileTarget] = []
    @State private var result: FileReadResult?
    @State private var loadedImage: UIImage?
    @State private var localMediaURL: URL?
    @State private var avPlayer: AVPlayer?
    @State private var downloadReceived: Int64 = 0
    @State private var downloadTotal: Int64 = 0
    @State private var isDownloadingMedia = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var wrapLines = true
    @State private var renderMarkdown = true
    @State private var copiedPath = false
    @State private var savedPhoto = false

    private var currentTarget: RemoteFileTarget {
        targetStack.last ?? initialTarget
    }

    private var isMarkdownFile: Bool {
        let lower = (result?.filename ?? currentTarget.displayName).lowercased()
        return lower.hasSuffix(".md") || lower.hasSuffix(".markdown")
    }

    private var isVideoMime: Bool {
        guard let mime = result?.mimeType.lowercased() else { return false }
        return mime.hasPrefix("video/")
    }

    private var isAudioMime: Bool {
        guard let mime = result?.mimeType.lowercased() else { return false }
        return mime.hasPrefix("audio/")
    }

    private var isImageMime: Bool {
        guard let mime = result?.mimeType.lowercased() else { return false }
        return mime.hasPrefix("image/") && mime != "image/svg+xml"
    }

    private var isNativelyPlayableVideo: Bool {
        let ext = ((result?.filename ?? currentTarget.displayName) as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "mp3", "m4a", "wav"].contains(ext)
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
                        } else if isDownloadingMedia {
                            mediaDownloadProgressView(res)
                        } else if let img = loadedImage {
                            ZoomableImageView(image: img)
                                .ignoresSafeArea(edges: .bottom)
                        } else if let player = avPlayer {
                            VideoPlayer(player: player)
                                .ignoresSafeArea(edges: .bottom)
                        } else if let fileURL = localMediaURL {
                            VStack(spacing: 16) {
                                Image(systemName: isVideoMime ? "film.fill" : "doc.fill")
                                    .font(.system(size: 46))
                                    .foregroundStyle(Color.accentColor)
                                Text(res.filename)
                                    .font(.headline)
                                Text("Downloaded \(ByteCountFormatter.string(fromByteCount: Int64(res.sizeBytes), countStyle: .file)). iOS does not natively decode \(res.mimeType) — open in VLC or save to Files.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 28)
                                ShareLink(item: fileURL) {
                                    Label("Share / Open in App…", systemImage: "square.and.arrow.up")
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                            stopPlayback()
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
                    if let img = loadedImage {
                        Button {
                            UIImageWriteToSavedPhotosAlbum(img, nil, nil, nil)
                            Haptics.notify(.success)
                            withAnimation { savedPhoto = true }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                                withAnimation { savedPhoto = false }
                            }
                        } label: {
                            Image(systemName: savedPhoto ? "checkmark" : "square.and.arrow.down")
                                .foregroundStyle(savedPhoto ? .green : .accentColor)
                        }
                        .accessibilityLabel("Save to Photos")

                        if let url = localMediaURL {
                            ShareLink(item: url) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        } else {
                            ShareLink(item: Image(uiImage: img), preview: SharePreview(currentTarget.displayName, image: Image(uiImage: img))) {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                    } else if let fileURL = localMediaURL {
                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                    } else if isMarkdownFile && result?.content != nil {
                        Button {
                            Haptics.selection()
                            renderMarkdown.toggle()
                        } label: {
                            Image(systemName: renderMarkdown ? "chevron.left.forwardslash.chevron.right" : "doc.richtext")
                        }
                    } else if result?.content != nil {
                        Button {
                            Haptics.selection()
                            wrapLines.toggle()
                        } label: {
                            Image(systemName: wrapLines ? "arrow.right.to.line" : "text.alignleft")
                        }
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
        .onDisappear {
            stopPlayback()
        }
    }

    private func mediaDownloadProgressView(_ res: FileReadResult) -> some View {
        let total = max(Int64(res.sizeBytes), downloadTotal, 1)
        let frac = min(1.0, max(0.0, Double(downloadReceived) / Double(total)))
        let recLabel = ByteCountFormatter.string(fromByteCount: downloadReceived, countStyle: .file)
        let totLabel = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return VStack(spacing: 14) {
            Image(systemName: isVideoMime ? "play.rectangle.fill" : "photo.fill")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor)
            Text(isVideoMime ? "Streaming Video Over E2E…" : "Downloading High-Res Image…")
                .font(.subheadline.weight(.semibold))
            ProgressView(value: frac)
                .frame(maxWidth: 260)
            Text("\(recLabel) / \(totLabel) · \(Int((frac * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                let lang = SyntaxHighlighter.Language.resolve(hint: nil, filename: res.filename)
                if lang != .plain && !res.isBinary {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(lang.badgeColor)
                            .frame(width: 6, height: 6)
                        Text(lang.displayLabel)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                }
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
                stopPlayback()
                targetStack.append(RemoteFileTarget(path: entry.path, startLine: nil, endLine: nil))
                Task { await loadCurrent() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: iconForEntry(entry))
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

    private func iconForEntry(_ entry: FileDirEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        switch InlineMediaKind.detect(from: entry.name) {
        case .image: return "photo.fill"
        case .video: return "film.fill"
        case nil: return "doc.text"
        }
    }

    private func codeViewer(text: String, res: FileReadResult) -> some View {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let lang = SyntaxHighlighter.Language.resolve(hint: nil, filename: res.filename)
        let styledLines = SyntaxHighlighter.highlightLines(lines, language: lang)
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
                    ForEach(Array(styledLines.enumerated()), id: \.offset) { offset, styledLine in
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
                            Text(styledLine)
                                .font(.system(size: 12.5, design: .monospaced))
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

    private func stopPlayback() {
        avPlayer?.pause()
        avPlayer = nil
    }

    private func loadCurrent() async {
        stopPlayback()
        isLoading = true
        isDownloadingMedia = false
        errorMessage = nil
        result = nil
        loadedImage = nil
        localMediaURL = nil
        downloadReceived = 0
        downloadTotal = 0

        do {
            let res = try await store.readRemoteFile(
                path: currentTarget.path,
                startLine: currentTarget.startLine,
                endLine: currentTarget.endLine
            )
            result = res
            isLoading = false

            // 1. Inline image <= 8 MiB
            if isImageMime, let b64 = res.dataBase64,
               let data = Data(base64Encoded: b64),
               let img = UIImage(data: data)
            {
                loadedImage = img
                if let scope = store.activeHost?.id.uuidString {
                    RemoteMediaCache.shared.store(image: img, hostScope: scope, path: currentTarget.path)
                }
                return
            }

            // 2. Video, audio, or large image (> 8 MiB) -> chunked E2E download with progress bar
            if isImageMime || isVideoMime || isAudioMime {
                isDownloadingMedia = true
                downloadTotal = Int64(res.sizeBytes)
                let fileURL = try await store.downloadRemoteBinaryFile(
                    path: currentTarget.path,
                    preferredFilename: res.filename,
                    onProgress: { rec, tot in
                        downloadReceived = rec
                        downloadTotal = max(tot, Int64(res.sizeBytes))
                    }
                )
                localMediaURL = fileURL
                isDownloadingMedia = false

                if isImageMime {
                    if let data = try? Data(contentsOf: fileURL), let img = UIImage(data: data) {
                        loadedImage = img
                        if let scope = store.activeHost?.id.uuidString {
                            RemoteMediaCache.shared.store(image: img, hostScope: scope, path: currentTarget.path)
                        }
                    } else {
                        errorMessage = "Downloaded image could not be decoded."
                    }
                } else if isNativelyPlayableVideo {
                    let player = AVPlayer(url: fileURL)
                    avPlayer = player
                    player.play()
                }
            }
        } catch {
            isDownloadingMedia = false
            isLoading = false
            errorMessage = error.localizedDescription
        }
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
