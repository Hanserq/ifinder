import AppKit
import AVFoundation
import FileIndexing
import SwiftUI

/// Caches video-moment thumbnails keyed by file path and timestamp so scrolling stays smooth.
@MainActor
enum VideoFrameThumbnailCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 20 * 1024 * 1024
        return cache
    }()

    static func cached(url: URL, startMS: Int64) -> NSImage? {
        cache.object(forKey: key(url: url, startMS: startMS))
    }

    static func purge() {
        cache.removeAllObjects()
    }

    static func loadAsync(url: URL, startMS: Int64, maxPixel: CGFloat = 480) async -> NSImage? {
        let cacheKey = key(url: url, startMS: startMS)
        if let warm = cache.object(forKey: cacheKey) { return warm }
        let generated = await Task.detached(priority: .userInitiated) {
            await generateFrame(url: url, startMS: startMS, maxPixel: maxPixel)
        }.value
        guard let image = generated else { return nil }
        let cost = Int(image.size.width * image.size.height * 4)
        cache.setObject(image, forKey: cacheKey, cost: max(cost, 1))
        return image
    }

    private static func key(url: URL, startMS: Int64) -> NSString {
        "\(url.path)@\(startMS)" as NSString
    }

    private nonisolated static func generateFrame(
        url: URL, startMS: Int64, maxPixel: CGFloat
    ) async -> NSImage? {
        guard let asset = FileSearchLocalMedia.restrictedAsset(for: url) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let tolerance = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let target = CMTime(value: max(0, startMS), timescale: 1_000)
        guard let result = try? await generator.image(at: target) else { return nil }
        let cgImage = result.image
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

struct FileSearchGrid: View {
    static let columns = 3

    @Environment(\.metrics) private var metrics
    let title: String
    let batch: FileBatchSelection<URL>
    let results: [FileSearchResult]
    let selectedID: FileSearchResult.ID?
    let scroll: ScrollIntent
    var blurred: Bool = false
    var onClearHistory: (() -> Void)? = nil
    let onSelect: (FileSearchResult) -> Void
    let onActivate: (FileSearchResult) -> Void
    let onActions: (FileSearchResult) -> Void
    let onDropped: () -> Void

    private struct RowBucket: Identifiable {
        let id: String
        let items: [FileSearchResult]
    }

    private var buckets: [RowBucket] {
        stride(from: 0, to: results.count, by: Self.columns).map { start in
            let slice = Array(results[start..<min(start + Self.columns, results.count)])
            return RowBucket(id: slice[0].id, items: slice)
        }
    }

    private func selectedRowID(in buckets: [RowBucket]) -> String? {
        guard let selectedID else { return nil }
        return buckets.first { $0.items.contains { $0.id == selectedID } }?.id
    }

    var body: some View {
        let rows = buckets
        let targetRow = selectedRowID(in: rows)
        let firstRowSelected = targetRow != nil && targetRow == rows.first?.id
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: metrics.spacing.md) {
                    HStack(alignment: .center) {
                        SectionHeader(title: title, isFirst: true)
                        if let onClearHistory {
                            Spacer()
                            Button("Clear", action: onClearHistory)
                                .buttonStyle(.plain)
                                .font(metrics.typography.keyCap.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.trailing, metrics.spacing.xs)
                                .help("Clear 3-day recent file search history")
                        }
                    }
                    ForEach(rows) { bucket in
                        HStack(alignment: .top, spacing: metrics.spacing.lg) {
                            ForEach(bucket.items) { result in
                                FileSearchGridCard(
                                    result: result,
                                    selected: result.id == selectedID,
                                    blurred: blurred
                                )
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .contentShape(Rectangle())
                                .onRowClick(
                                    select: { onSelect(result) },
                                    activate: { onActivate(result) },
                                    drag: batch.enabled ? nil : result.rowDrag(dropped: onDropped)
                                )
                                .onRightClick { onActions(result) }
                                .batchCheckbox(batch, id: result.url, name: result.name, grid: true) {
                                    onSelect(result)
                                }
                            }
                            if bucket.items.count < Self.columns {
                                ForEach(0..<(Self.columns - bucket.items.count), id: \.self) { _ in
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                        }
                        .id(bucket.id)
                        .selectionFrame(bucket.id == targetRow)
                    }
                }
                .padding(.horizontal, metrics.spacing.lg)
                .padding(.top, metrics.spacing.xs)
                .padding(.bottom, metrics.spacing.md)
                .hideNativeScrollers()
                .scrollOriginAnchor()
            }
            .edgeDissolve()
            .thinScrollbar()
            .scrollFollowsSelection(
                scroll, row: targetRow, atOrigin: firstRowSelected, proxy: proxy)
        }
        .onDisappear { IconCache.purgeFitted() }
    }
}

private struct FileSearchGridCard: View {
    @Environment(\.metrics) private var metrics
    let result: FileSearchResult
    let selected: Bool
    var blurred: Bool = false
    @State private var thumbnail: NSImage?
    @State private var hovered = false

    private var requestKey: String {
        if let moment = result.moment, moment.isVideoMoment, moment.startMS > 0 {
            return "\(result.id)@\(moment.startMS)"
        }
        return result.id
    }

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: metrics.radius.card, style: .continuous)
    }

    private var thumbShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: metrics.radius.row, style: .continuous)
    }

    private var badgeText: String? {
        if let moment = result.moment { return moment.badgeText }
        if result.isDirectory { return String(localized: "Folder") }
        let ext = result.url.pathExtension.uppercased()
        return ext.isEmpty ? nil : ext
    }

    private var subtitle: String {
        if let moment = result.moment, !moment.excerpt.isEmpty {
            return moment.excerpt
        }
        return result.parentPath
    }

    private var fill: Color {
        if selected { return Theme.Colors.selection }
        if hovered { return Theme.Colors.rowHover }
        return Theme.Colors.emojiCell
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.spacing.sm) {
            ZStack(alignment: .bottomLeading) {
                Color.black.opacity(0.24)
                if let thumbnail {
                    GeometryReader { proxy in
                        Image(nsImage: thumbnail)
                            .resizable()
                            .aspectRatio(contentMode: result.isDirectory ? .fit : .fill)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .padding(result.isDirectory ? metrics.spacing.md : 0)
                            .blur(radius: blurred && !result.isDirectory ? 18 : 0)
                            .clipped()
                    }
                    if blurred && !result.isDirectory {
                        Image(systemName: "eye.slash.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(6)
                            .background(.black.opacity(0.45), in: Circle())
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    Image(systemName: result.isDirectory ? "folder.fill" : "doc.fill")
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let badgeText {
                    HStack(spacing: 3) {
                        if let moment = result.moment {
                            Image(systemName: moment.iconName)
                                .font(.system(size: 8, weight: .bold))
                        }
                        Text(verbatim: badgeText)
                            .font(metrics.typography.compactKeyCap.weight(.semibold).monospacedDigit())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .padding(6)
                }
            }
            .frame(height: metrics.scaled(112))
            .frame(maxWidth: .infinity)
            .clipShape(thumbShape)
            .overlay(thumbShape.strokeBorder(Theme.Colors.separator.opacity(0.70), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 2) {
                Text(result.name)
                    .font(metrics.typography.rowTrailing.weight(selected ? .semibold : .medium))
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: subtitle)
                    .font(metrics.typography.keyCap)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 2)
        }
        .padding(metrics.spacing.sm)
        .background(fill, in: cardShape)
        .overlay {
            if selected {
                cardShape.strokeBorder(Theme.Colors.emojiSelectionBorder, lineWidth: 2)
            } else {
                cardShape.strokeBorder(Theme.Colors.cardStroke, lineWidth: 1)
            }
        }
        .armedHover($hovered)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(result.name)
        .accessibilityValue(
            result.moment.map { [$0.source, $0.badgeText, $0.excerpt].compactMap { $0 }.joined(separator: ", ") }
                ?? result.parentPath)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .task(id: requestKey) {
            await loadThumbnail()
        }
    }

    private func loadThumbnail() async {
        if let moment = result.moment, moment.isVideoMoment, moment.startMS > 0 {
            if let warm = VideoFrameThumbnailCache.cached(url: result.url, startMS: moment.startMS) {
                thumbnail = warm
                return
            }
            if let frame = await VideoFrameThumbnailCache.loadAsync(
                url: result.url, startMS: moment.startMS, maxPixel: 480)
            {
                guard !Task.isCancelled else { return }
                thumbnail = frame
                return
            }
        }
        if let warm = FilePreviewThumbnail.cached(result.url, maxPixel: 420) {
            thumbnail = warm
            return
        }
        if !result.isDirectory,
            let rendered = await FilePreviewThumbnail.loadAsync(result.url, maxPixel: 420)
        {
            guard !Task.isCancelled else { return }
            thumbnail = rendered
            return
        }
        guard !Task.isCancelled else { return }
        if let warmIcon = IconCache.cachedFitted(forFile: result.id) {
            thumbnail = warmIcon
            return
        }
        thumbnail = await IconCache.loadFittedAsync(forFile: result.id)
    }
}

struct FileSearchViewModeToggle: View {
    @Binding var selection: FileSearchViewMode
    @Environment(\.metrics) private var metrics

    var body: some View {
        HStack(spacing: 2) {
            ForEach(FileSearchViewMode.allCases) { mode in
                let isActive = selection == mode
                Button {
                    selection = mode
                } label: {
                    Image(systemName: mode.systemImage)
                        .font(.system(size: metrics.scaled(12), weight: .semibold))
                        .foregroundStyle(isActive ? Theme.Colors.textPrimary : Theme.Colors.textSecondary)
                        .frame(width: metrics.scaled(26), height: metrics.scaled(24))
                        .background(
                            RoundedRectangle(cornerRadius: metrics.radius.barControl - 2, style: .continuous)
                                .fill(isActive ? Theme.Colors.controlHover : .clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help(mode.title)
                .accessibilityLabel(mode.title)
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: metrics.radius.barControl, style: .continuous)
                .fill(Theme.Colors.controlSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: metrics.radius.barControl, style: .continuous)
                .strokeBorder(Theme.Colors.cardStroke, lineWidth: 1)
        )
    }
}
