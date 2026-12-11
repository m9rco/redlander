import AVFoundation
import AVKit
import CryptoKit
import SafariServices
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// In-memory + temp-disk cache for fetched remote host images and streamed videos so
/// scrolling or reopening screenshots/recordings is instantaneous.
final class RemoteMediaCache {
    static let shared = RemoteMediaCache()

    private let imageCache = NSCache<NSString, UIImage>()
    private let diskDir: URL

    private init() {
        imageCache.countLimit = 120
        imageCache.totalCostLimit = 96 * 1024 * 1024
        diskDir = FileManager.default.temporaryDirectory.appendingPathComponent("redlander-media-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDir, withIntermediateDirectories: true)
    }

    private func hashKey(hostScope: String, path: String, variant: String = "full") -> String {
        let digest = SHA256.hash(data: Data("\(hostScope)::\(variant)::\(path)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func image(hostScope: String, path: String, variant: String = "full") -> UIImage? {
        imageCache.object(forKey: hashKey(hostScope: hostScope, path: path, variant: variant) as NSString)
    }

    func store(image: UIImage, hostScope: String, path: String, variant: String = "full") {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        imageCache.setObject(
            image,
            forKey: hashKey(hostScope: hostScope, path: path, variant: variant) as NSString,
            cost: max(1, cost)
        )
    }

    func diskURL(hostScope: String, path: String, ext: String) -> URL {
        diskDir.appendingPathComponent("\(hashKey(hostScope: hostScope, path: path, variant: "disk")).\(ext)")
    }
}

/// Thread-safe deduplicating 512 KiB block fetcher backing `RemoteVideoResourceLoader`.
private actor RemoteVideoBlockCache {
    private let blockSize: Int64 = 512 * 1024
    private let path: String
    private let totalSize: Int64
    private let fetchChunk: @Sendable (String, UInt64, Int) async throws -> FileChunkResult

    private let cache = NSCache<NSNumber, NSData>()
    private var inFlight: [Int64: Task<Data, Error>] = [:]

    init(
        path: String,
        totalSize: Int64,
        fetchChunk: @escaping @Sendable (String, UInt64, Int) async throws -> FileChunkResult
    ) {
        self.path = path
        self.totalSize = totalSize
        self.fetchChunk = fetchChunk
        cache.countLimit = 72
        cache.totalCostLimit = 36 * 1024 * 1024
    }

    func block(at index: Int64) async throws -> Data {
        let key = NSNumber(value: index)
        if let hit = cache.object(forKey: key) {
            return Data(referencing: hit)
        }
        if let existing = inFlight[index] {
            return try await existing.value
        }

        let offset = index * blockSize
        if offset >= totalSize {
            return Data()
        }
        let reqLen = Int(min(blockSize, totalSize - offset))
        let p = path
        let fetcher = fetchChunk

        let task = Task<Data, Error> {
            let res = try await fetcher(p, UInt64(offset), reqLen)
            guard let decoded = Data(base64Encoded: res.dataBase64) else {
                throw AgentClientError.rpcError("Corrupt video stream chunk at offset \(offset).")
            }
            return decoded
        }
        inFlight[index] = task

        do {
            let data = try await task.value
            inFlight.removeValue(forKey: index)
            if !data.isEmpty {
                cache.setObject(data as NSData, forKey: key, cost: data.count)
            }
            return data
        } catch {
            inFlight.removeValue(forKey: index)
            throw error
        }
    }

    func cancelAll() {
        for (_, task) in inFlight {
            task.cancel()
        }
        inFlight.removeAll()
        cache.removeAllObjects()
    }
}

/// Streams remote host `.mp4` / `.mov` / `.m4v` / audio files on-demand over E2E `file.read_chunk`
/// byte ranges so 10-60 MB recordings start playing in seconds and support instant scrubbing.
final class RemoteVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let totalSize: Int64
    private let contentTypeUTI: String
    private let blockSize: Int64 = 512 * 1024
    private let blockCache: RemoteVideoBlockCache
    private let queue = DispatchQueue(label: "dev.redlander.video-stream-loader")
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    let streamingURL: URL

    init(
        path: String,
        filename: String,
        mimeType: String,
        totalSize: UInt64,
        fetchChunk: @escaping @Sendable (String, UInt64, Int) async throws -> FileChunkResult
    ) {
        self.totalSize = Int64(totalSize)
        let ext = (filename as NSString).pathExtension.lowercased()
        let safeExt = ext.isEmpty ? "mp4" : ext
        if let ut = UTType(filenameExtension: safeExt) {
            self.contentTypeUTI = ut.identifier
        } else if let ut = UTType(mimeType: mimeType) {
            self.contentTypeUTI = ut.identifier
        } else {
            self.contentTypeUTI = UTType.mpeg4Movie.identifier
        }
        self.streamingURL = URL(string: "redlander-stream://host/\(UUID().uuidString).\(safeExt)")!
        self.blockCache = RemoteVideoBlockCache(
            path: path,
            totalSize: Int64(totalSize),
            fetchChunk: fetchChunk
        )
        super.init()
    }

    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: streamingURL)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    func cancelAll() {
        queue.async { [weak self] in
            guard let self else { return }
            for (_, task) in self.activeTasks {
                task.cancel()
            }
            self.activeTasks.removeAll()
            let bc = self.blockCache
            Task { await bc.cancelAll() }
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentTypeUTI
            info.contentLength = totalSize
            info.isByteRangeAccessSupported = true
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }

        let reqKey = ObjectIdentifier(loadingRequest)
        let requestedStart = dataRequest.currentOffset
        let targetEnd: Int64 = dataRequest.requestsAllDataToEndOfResource
            ? totalSize
            : min(totalSize, dataRequest.requestedOffset + Int64(dataRequest.requestedLength))

        if requestedStart >= targetEnd {
            loadingRequest.finishLoading()
            return true
        }

        let bc = blockCache
        let bSize = blockSize
        let loaderQueue = queue

        let task = Task { [weak self] in
            var cursor = requestedStart
            do {
                while cursor < targetEnd {
                    if Task.isCancelled || loadingRequest.isCancelled { return }
                    let blockIndex = cursor / bSize
                    let blockData = try await bc.block(at: blockIndex)
                    if Task.isCancelled || loadingRequest.isCancelled { return }
                    if blockData.isEmpty { break }

                    let blockOffset = Int(cursor - blockIndex * bSize)
                    guard blockOffset < blockData.count else { break }
                    let needed = Int(min(Int64(blockData.count - blockOffset), targetEnd - cursor))
                    guard needed > 0 else { break }

                    let slice = blockData.subdata(in: blockOffset..<(blockOffset + needed))
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        loaderQueue.async {
                            if !loadingRequest.isCancelled {
                                dataRequest.respond(with: slice)
                            }
                            cont.resume()
                        }
                    }
                    cursor += Int64(slice.count)
                }

                loaderQueue.async {
                    self?.activeTasks.removeValue(forKey: reqKey)
                    if !loadingRequest.isCancelled {
                        loadingRequest.finishLoading()
                    }
                }
            } catch {
                loaderQueue.async {
                    self?.activeTasks.removeValue(forKey: reqKey)
                    if !loadingRequest.isCancelled {
                        loadingRequest.finishLoading(with: error)
                    }
                }
            }
        }
        activeTasks[reqKey] = task
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let reqKey = ObjectIdentifier(loadingRequest)
        activeTasks.removeValue(forKey: reqKey)?.cancel()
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
    @State private var videoResourceLoader: RemoteVideoResourceLoader?
    @State private var isStreamingVideo = false
    @State private var downloadReceived: Int64 = 0
    @State private var downloadTotal: Int64 = 0
    @State private var isDownloadingMedia = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var wrapLines = true
    @State private var renderMarkdown = true
    @State private var renderHTML = true
    @State private var copiedPath = false
    @State private var savedPhoto = false

    private var currentTarget: RemoteFileTarget {
        targetStack.last ?? initialTarget
    }

    private var isMarkdownFile: Bool {
        let lower = (result?.filename ?? currentTarget.displayName).lowercased()
        return lower.hasSuffix(".md") || lower.hasSuffix(".markdown")
    }

    private var isHTMLFile: Bool {
        let lower = (result?.filename ?? currentTarget.displayName).lowercased()
        return lower.hasSuffix(".html") || lower.hasSuffix(".htm")
    }

    private var parentDirectoryPath: String? {
        let path = result?.path ?? currentTarget.path
        let norm = path.replacingOccurrences(of: "\\", with: "/")
        guard let slash = norm.lastIndex(of: "/"), slash != norm.startIndex else { return nil }
        return String(norm[..<slash])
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
                            VStack(spacing: 16) {
                                Image(systemName: "doc.zipper")
                                    .font(.system(size: 46))
                                    .foregroundStyle(.secondary)
                                Text(res.filename)
                                    .font(.headline)
                                Text("\(res.mimeType) · \(ByteCountFormatter.string(fromByteCount: Int64(res.sizeBytes), countStyle: .file))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Button {
                                    Haptics.impact(.medium)
                                    Task { await downloadStreamingMediaForShare(res) }
                                } label: {
                                    Label("Download & Share", systemImage: "square.and.arrow.down")
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if let text = res.content {
                            if isHTMLFile && renderHTML {
                                RemoteHTMLPreviewView(
                                    hostFilePath: res.path,
                                    htmlContent: text,
                                    store: store,
                                    onOpenHostFile: { nextPath in
                                        stopPlayback()
                                        targetStack.append(RemoteFileTarget(path: nextPath, startLine: nil, endLine: nil))
                                        Task { await loadCurrent() }
                                    }
                                )
                                .id(res.path)
                                .ignoresSafeArea(edges: .bottom)
                            } else if isMarkdownFile && renderMarkdown {
                                ScrollView {
                                    RichMessageView(text: text)
                                        .padding(14)
                                }
                                .background(Color(.systemBackground))
                                .environment(\.openURL, OpenURLAction { url in
                                    if url.scheme?.lowercased() == "file" {
                                        let next = RemoteFileTarget.parse(fileURL: url)
                                        stopPlayback()
                                        targetStack.append(next)
                                        Task { await loadCurrent() }
                                        return .handled
                                    }
                                    if (url.scheme ?? "").isEmpty && url.path.hasPrefix("/") {
                                        stopPlayback()
                                        targetStack.append(RemoteFileTarget(path: url.path, startLine: nil, endLine: nil))
                                        Task { await loadCurrent() }
                                        return .handled
                                    }
                                    return .systemAction
                                })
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
                    } else if avPlayer != nil, let res = result {
                        Button {
                            Haptics.impact(.light)
                            Task { await downloadStreamingMediaForShare(res) }
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                        }
                        .disabled(isDownloadingMedia)
                        .accessibilityLabel("Download Video for Sharing")
                    } else if isHTMLFile && result?.content != nil {
                        Button {
                            Haptics.selection()
                            renderHTML.toggle()
                        } label: {
                            Image(systemName: renderHTML ? "chevron.left.forwardslash.chevron.right" : "globe")
                        }
                        .accessibilityLabel(renderHTML ? "Show HTML Source" : "Render HTML Preview")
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

                    if result?.isDirectory == false, let dirPath = parentDirectoryPath {
                        Button {
                            Haptics.selection()
                            stopPlayback()
                            targetStack.append(RemoteFileTarget(path: dirPath, startLine: nil, endLine: nil))
                            Task { await loadCurrent() }
                        } label: {
                            Image(systemName: "folder")
                        }
                        .accessibilityLabel("Browse Containing Folder")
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
                if isStreamingVideo {
                    Label("Streaming", systemImage: "dot.radiowaves.left.and.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.14), in: Capsule())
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
        videoResourceLoader?.cancelAll()
        videoResourceLoader = nil
        isStreamingVideo = false
    }

    private func downloadStreamingMediaForShare(_ res: FileReadResult) async {
        guard !isDownloadingMedia else { return }
        isDownloadingMedia = true
        downloadReceived = 0
        downloadTotal = Int64(res.sizeBytes)
        do {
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
            isStreamingVideo = false
            Haptics.notify(.success)
        } catch {
            isDownloadingMedia = false
            errorMessage = error.localizedDescription
        }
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
                    RemoteMediaCache.shared.store(image: img, hostScope: scope, path: currentTarget.path, variant: "full")
                }
                return
            }

            // 2. Natively playable video / audio -> instant streaming via AVAssetResourceLoaderDelegate
            //    (unless the full file is already cached on disk, in which case play locally at 0ms).
            if (isVideoMime || isAudioMime) && isNativelyPlayableVideo && res.sizeBytes > 0 {
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                let hostScope = store.activeHost?.id.uuidString ?? "host"
                let ext = (res.filename as NSString).pathExtension.lowercased()
                let cachedURL = RemoteMediaCache.shared.diskURL(
                    hostScope: hostScope,
                    path: currentTarget.path,
                    ext: ext.isEmpty ? "mp4" : ext
                )
                if FileManager.default.fileExists(atPath: cachedURL.path),
                   let attrs = try? FileManager.default.attributesOfItem(atPath: cachedURL.path),
                   let sz = attrs[.size] as? NSNumber,
                   sz.uint64Value == res.sizeBytes
                {
                    localMediaURL = cachedURL
                    isStreamingVideo = false
                    let player = AVPlayer(url: cachedURL)
                    avPlayer = player
                    player.play()
                    return
                }

                let capturedStore = store
                let loader = RemoteVideoResourceLoader(
                    path: currentTarget.path,
                    filename: res.filename,
                    mimeType: res.mimeType,
                    totalSize: res.sizeBytes,
                    fetchChunk: { path, offset, length in
                        try await capturedStore.readRemoteFileChunk(
                            path: path,
                            offset: offset,
                            length: length
                        )
                    }
                )
                videoResourceLoader = loader
                isStreamingVideo = true
                let item = AVPlayerItem(asset: loader.makeAsset())
                let player = AVPlayer(playerItem: item)
                player.automaticallyWaitsToMinimizeStalling = true
                avPlayer = player
                player.play()
                return
            }

            // 3. Large images (> 8 MiB) or non-native containers (.mkv/.webm/.avi) -> full chunked download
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
                            RemoteMediaCache.shared.store(image: img, hostScope: scope, path: currentTarget.path, variant: "full")
                        }
                    } else {
                        errorMessage = "Downloaded image could not be decoded."
                    }
                }
            }
        } catch {
            isDownloadingMedia = false
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - Interactive Local HTML Gallery Viewer (streams relative host assets over E2E)

private final class RedlanderHostSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "redlander-host"

    private let store: AppStore
    private let initialPath: String
    private let initialHTMLData: Data
    private let lock = NSLock()
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private let assetCache = NSCache<NSString, CachedAsset>()

    private final class CachedAsset {
        let data: Data
        let mime: String
        init(data: Data, mime: String) {
            self.data = data
            self.mime = mime
        }
    }

    init(store: AppStore, initialPath: String, htmlContent: String) {
        self.store = store
        self.initialPath = Self.normalizePath(initialPath)
        self.initialHTMLData = Data(htmlContent.utf8)
        self.assetCache.totalCostLimit = 48 * 1024 * 1024
        super.init()
    }

    static func makeURL(for hostPath: String) -> URL {
        let norm = normalizePath(hostPath)
        let posix = norm.hasPrefix("/") ? norm : "/\(norm)"
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = "host"
        comps.path = posix
        return comps.url ?? URL(string: "\(scheme)://host/")!
    }

    static func hostPath(from url: URL) -> String {
        var path = url.path
        let chars = Array(path)
        if chars.count >= 3, chars[0] == "/", chars[1].isLetter, chars[2] == ":" {
            path = String(path.dropFirst())
        }
        return path
    }

    private static func normalizePath(_ p: String) -> String {
        p.replacingOccurrences(of: "\\", with: "/")
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let hostPath = Self.hostPath(from: url)
        let key = ObjectIdentifier(urlSchemeTask)

        // Serve initial HTML immediately at 0ms without an extra round-trip.
        if Self.normalizePath(hostPath) == initialPath {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/html; charset=utf-8",
                    "Content-Length": "\(initialHTMLData.count)",
                ]
            )!
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(initialHTMLData)
            urlSchemeTask.didFinish()
            return
        }

        if let cached = assetCache.object(forKey: hostPath as NSString) {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": cached.mime,
                    "Content-Length": "\(cached.data.count)",
                ]
            )!
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(cached.data)
            urlSchemeTask.didFinish()
            return
        }

        let capturedStore = store
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await capturedStore.readRemoteFile(path: hostPath, maxBytes: 8 * 1024 * 1024)
                let data: Data
                if let b64 = res.dataBase64, let decoded = Data(base64Encoded: b64) {
                    data = decoded
                } else if let text = res.content {
                    data = Data(text.utf8)
                } else if res.isBinary && res.sizeBytes > 0 {
                    let localURL = try await capturedStore.downloadRemoteBinaryFile(
                        path: hostPath,
                        preferredFilename: res.filename,
                        onProgress: { _, _ in }
                    )
                    data = try Data(contentsOf: localURL)
                } else {
                    data = Data()
                }
                let mime = res.mimeType.isEmpty ? "application/octet-stream" : res.mimeType
                self.assetCache.setObject(CachedAsset(data: data, mime: mime), forKey: hostPath as NSString, cost: max(1, data.count))

                await MainActor.run {
                    guard self.takeTaskIfActive(key) else { return }
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": mime,
                            "Content-Length": "\(data.count)",
                        ]
                    )!
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                }
            } catch {
                await MainActor.run {
                    guard self.takeTaskIfActive(key) else { return }
                    urlSchemeTask.didFailWithError(error)
                }
            }
        }
        lock.lock()
        activeTasks[key] = task
        lock.unlock()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        let task = activeTasks.removeValue(forKey: key)
        lock.unlock()
        task?.cancel()
    }

    private func takeTaskIfActive(_ key: ObjectIdentifier) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeTasks.removeValue(forKey: key) != nil
    }
}

private struct RemoteHTMLPreviewView: UIViewRepresentable {
    let hostFilePath: String
    let htmlContent: String
    let store: AppStore
    let onOpenHostFile: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            hostFilePath: hostFilePath,
            schemeHandler: RedlanderHostSchemeHandler(
                store: store,
                initialPath: hostFilePath,
                htmlContent: htmlContent
            ),
            onOpenHostFile: onOpenHostFile
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: RedlanderHostSchemeHandler.scheme)
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.backgroundColor = .systemBackground
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        let url = RedlanderHostSchemeHandler.makeURL(for: hostFilePath)
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let hostFilePath: String
        let schemeHandler: RedlanderHostSchemeHandler
        let onOpenHostFile: (String) -> Void

        init(
            hostFilePath: String,
            schemeHandler: RedlanderHostSchemeHandler,
            onOpenHostFile: @escaping (String) -> Void
        ) {
            self.hostFilePath = hostFilePath.replacingOccurrences(of: "\\", with: "/")
            self.schemeHandler = schemeHandler
            self.onOpenHostFile = onOpenHostFile
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard navigationAction.navigationType == .linkActivated,
                  let url = navigationAction.request.url
            else {
                decisionHandler(.allow)
                return
            }
            if url.scheme == RedlanderHostSchemeHandler.scheme {
                let targetPath = RedlanderHostSchemeHandler.hostPath(from: url)
                // Let same-file #hash anchors stay inside the WebView; open other files natively!
                if targetPath.replacingOccurrences(of: "\\", with: "/") != hostFilePath {
                    decisionHandler(.cancel)
                    onOpenHostFile(targetPath)
                    return
                }
            }
            decisionHandler(.allow)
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
