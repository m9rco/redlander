import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Utilities for loading images from PhotosPicker / clipboard and arbitrary files from `.fileImporter`.
enum AttachmentLoader {
    static let maxFileBytes = 8 * 1024 * 1024
    static let maxImageDimension: CGFloat = 2048

    static func fromUIImage(_ image: UIImage, filename: String = "image.jpg") -> PendingAttachment? {
        let resized = resizeIfNeeded(image, maxDimension: maxImageDimension)
        guard let jpeg = resized.jpegData(compressionQuality: 0.84) else { return nil }
        return PendingAttachment(
            filename: filename,
            mimeType: "image/jpeg",
            data: jpeg,
            thumbnail: resized
        )
    }

    static func fromPhotosItem(_ item: PhotosPickerItem, index: Int) async -> PendingAttachment? {
        guard let raw = try? await item.loadTransferable(type: Data.self), !raw.isEmpty else {
            return nil
        }
        if let img = UIImage(data: raw) {
            let ts = Int(Date().timeIntervalSince1970)
            return fromUIImage(img, filename: "photo-\(ts)-\(index).jpg")
        }
        guard raw.count <= maxFileBytes else { return nil }
        let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "bin"
        let mime = item.supportedContentTypes.first?.preferredMIMEType ?? "application/octet-stream"
        return PendingAttachment(
            filename: "attachment-\(index).\(ext)",
            mimeType: mime,
            data: raw,
            thumbnail: nil
        )
    }

    static func fromFileURL(_ url: URL) throws -> PendingAttachment {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maxFileBytes else {
            throw NSError(
                domain: "RedlanderAttachment",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "\(url.lastPathComponent) exceeds 8 MB limit."]
            )
        }
        let filename = url.lastPathComponent.isEmpty ? "file.bin" : url.lastPathComponent
        let utType = UTType(filenameExtension: url.pathExtension)
        let mime = utType?.preferredMIMEType ?? "application/octet-stream"
        let thumb = mime.hasPrefix("image/") ? UIImage(data: data) : nil
        return PendingAttachment(
            filename: filename,
            mimeType: mime,
            data: data,
            thumbnail: thumb
        )
    }

    private static func resizeIfNeeded(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return image }
        let scale = maxDimension / longest
        let newSize = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

/// Horizontal preview strip of staged files/images above the composer or inside NewSessionSheet.
struct AttachmentPreviewStrip: View {
    let attachments: [PendingAttachment]
    let onRemove: (PendingAttachment) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { att in
                    HStack(spacing: 7) {
                        if let thumb = att.thumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 34, height: 34)
                                .clipShape(RoundedRectangle(cornerRadius: 7))
                        } else {
                            Image(systemName: iconName(for: att))
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 34, height: 34)
                                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(att.filename)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .frame(maxWidth: 130, alignment: .leading)
                            Text(att.sizeLabel)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Button {
                            Haptics.impact(.light)
                            onRemove(att)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 8)
                    .padding(.vertical, 5)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11)
                            .stroke(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func iconName(for att: PendingAttachment) -> String {
        let lower = att.filename.lowercased()
        if lower.hasSuffix(".pdf") { return "doc.richtext.fill" }
        if lower.hasSuffix(".json") || lower.hasSuffix(".yaml") || lower.hasSuffix(".toml") || lower.hasSuffix(".xml") {
            return "curlybraces.square.fill"
        }
        if lower.hasSuffix(".swift") || lower.hasSuffix(".rs") || lower.hasSuffix(".py")
            || lower.hasSuffix(".ts") || lower.hasSuffix(".js") || lower.hasSuffix(".go")
        {
            return "chevron.left.forwardslash.chevron.right"
        }
        if lower.hasSuffix(".md") || lower.hasSuffix(".txt") || lower.hasSuffix(".log") || lower.hasSuffix(".csv") {
            return "doc.text.fill"
        }
        if lower.hasSuffix(".zip") || lower.hasSuffix(".tar") || lower.hasSuffix(".gz") {
            return "doc.zipper"
        }
        return "doc.fill"
    }
}
