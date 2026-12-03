import ImageIO
import SwiftUI

/// Horizontal thumbnail strip of pasted images shown inline above the
/// composer text field on both iOS and macOS.
struct ComposerAttachmentsStrip: View {
    var agent: String
    var items: [PendingAttachment]

    private let tileSize: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(items) { item in
                        ComposerAttachmentTile(agent: agent, item: item, size: tileSize)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)
            }
            .frame(height: tileSize + 18)
            Theme.lineSoft.frame(height: 1).padding(.horizontal, 12)
        }
        .control("composer.attachments", label: "\(items.count)")
    }
}

private struct ComposerAttachmentTile: View {
    var agent: String
    var item: PendingAttachment
    var size: CGFloat
    @Environment(AppStore.self) private var store
    @State private var thumbnail: PlatformImage?

    private var cacheKey: String { "draft:\(item.id)" }

    private var stateDescription: String {
        if item.uploading { return "Uploading" }
        if let error = item.error { return "Upload failed: \(error)" }
        return "Ready"
    }

    var body: some View {
        ZStack {
            if let image = thumbnail ?? FileCache.shared.image(cacheKey) {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .accessibilityLabel(item.name)
                    .accessibilityValue(stateDescription)
            } else {
                VStack(spacing: 3) {
                    Image(systemName: "photo")
                        .font(.system(size: 18))
                        .foregroundStyle(Theme.muted)
                    Text(AppFile(id: "", name: item.name, mime: item.mime, size: item.size).badge)
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Theme.text2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.chip)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.name)
                .accessibilityValue(stateDescription)
            }

            if item.uploading {
                Color.black.opacity(0.35)
                    .overlay {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .colorScheme(.dark)
                    }
                    .accessibilityLabel("Uploading \(item.name)")
            } else if let error = item.error {
                CButton("composer.attachment.retry.\(item.id)") {
                    store.retryDraftAttachment(agent: agent, id: item.id)
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Retry")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Theme.red.opacity(0.82))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry uploading \(item.name)")
                .accessibilityHint(error)
                #if os(macOS)
                .help(error)
                #endif
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(item.error == nil ? Theme.line : Theme.red, lineWidth: 1)
        )
        .overlay(alignment: .topTrailing) {
            CButton("composer.attachment.remove.\(item.id)") {
                FileCache.shared.remove(cacheKey)
                store.removeDraftAttachment(agent, id: item.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .frame(width: 20, height: 20)
                    .background(Theme.ink, in: Circle())
                    .overlay(Circle().stroke(Theme.card, lineWidth: 1.5))
                    .foregroundStyle(.white)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel("Remove \(item.name)")
            #if os(macOS)
            .help("Remove \(item.name)")
            #endif
        }
        .accessibilityElement(children: .contain)
        .control("composer.attachment.\(item.id)", label: item.name)
        .task(id: item.id) {
            if let cached = FileCache.shared.image(cacheKey) {
                thumbnail = cached
                return
            }
            guard let data = store.draftAttachmentData(for: item.id),
                  let image = Self.makeThumbnail(from: data) else { return }
            FileCache.shared.store(image, cacheKey)
            thumbnail = image
        }
    }

    private static func makeThumbnail(from data: Data, maxPixelSize: Int = 192) -> PlatformImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return PlatformImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return PlatformImage(data: data)
        }
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #else
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }
}
