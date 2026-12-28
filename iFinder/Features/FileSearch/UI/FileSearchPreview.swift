import FileIndexing
import SwiftUI

struct FileSearchPreview: View {

    @Environment(\.metrics) private var metrics
    let result: FileSearchResult?
    var blurred: Bool = false
    var onToggleBlur: (() -> Void)? = nil
    var onQuickLook: ((FileSearchResult) -> Void)? = nil

    var body: some View {
        if let result {
            VStack(alignment: .leading, spacing: 0) {
                // Sized before the block below it, which then scrolls in whatever is left.
                FileSearchPreviewStage(
                    result: result,
                    blurred: blurred,
                    onToggleBlur: onToggleBlur,
                    onQuickLook: onQuickLook.map { action in { action(result) } })
                    .aspectRatio(Theme.Size.previewAspectRatio, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .layoutPriority(1)
                if !result.additionalMoments.isEmpty, result.moment?.isVideoMoment == true {
                    MatchingVideoFrames(result: result, blurred: blurred)
                }
                ScrollView {
                    FileSearchInfoSection(result: result)
                }
            }
            .padding(.horizontal, metrics.spacing.xl)
        } else {
            Color.clear
        }
    }
}

/// The file itself. One surface, held across selections: QuickLook renders a swap in about 8 ms.
private struct FileSearchPreviewStage: View {

    @Environment(\.metrics) private var metrics
    @Environment(PaletteState.self) private var palette
    let result: FileSearchResult
    var blurred: Bool = false
    var onToggleBlur: (() -> Void)? = nil
    var onQuickLook: (() -> Void)? = nil

    private var card: RoundedRectangle {
        RoundedRectangle(cornerRadius: metrics.radius.card, style: .continuous)
    }

    var body: some View {
        stage
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, metrics.spacing.xl)
    }

    /// Unmounting is the teardown: an ordered-out panel keeps its tree.
    @ViewBuilder private var stage: some View {
        if result.isDirectory {
            Image(systemName: "folder")
                .font(.system(.largeTitle))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tertiary)
        } else if palette.isVisible {
            let canQuickLook = QuickLookPolicy.supports(result.url, isDirectory: result.isDirectory)
            FileSearchSurface(
                url: result.url,
                startMS: result.moment?.isVideoMoment == true ? result.moment?.startMS : nil,
                pageNumber: result.moment?.pageNumber,
                onQuickLook: canQuickLook ? onQuickLook : nil)
                .blur(radius: blurred ? 20 : 0)
                .clipShape(card)
                .overlay(card.strokeBorder(Theme.Colors.separator.opacity(0.75), lineWidth: 0.5))
                .overlay {
                    if blurred {
                        Button {
                            onToggleBlur?()
                        } label: {
                            Label("Preview blurred · Click to reveal", systemImage: "eye.slash")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.black.opacity(0.65), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if canQuickLook, let onQuickLook {
                        Button(action: onQuickLook) {
                            Label("Quick Look", systemImage: "eye")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(
                            result.moment?.isVideoMoment == true
                                ? "Quick Look at matched timestamp (Space or ⌘Y)"
                                : "Open in native Quick Look (Space or ⌘Y)")
                        .padding(8)
                    }
                }
        } else {
            Color.clear
        }
    }
}

/// The "Information" block; every disk read is gathered once, off the main actor.
private struct FileSearchInfoSection: View {

    @Environment(\.metrics) private var metrics
    let result: FileSearchResult
    @State private var details = Details()

    private struct Details: Equatable, Sendable {
        var typeName: String?
        var bytes: Int?
        var created: Date?
        var modified: Date?
    }

    private struct InfoRow: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    /// Relative day plus the time; shared, `DateFormatter` being expensive to build.
    @MainActor private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.spacing.sm) {
            Text("Information")
                .font(metrics.typography.sectionHeader)
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                let rows = self.rows
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider() }
                    HStack(spacing: metrics.spacing.sm) {
                        Text(row.label).foregroundStyle(.secondary)
                        Spacer(minLength: metrics.spacing.lg)
                        Text(row.value).lineLimit(1).truncationMode(.middle)
                    }
                    .font(metrics.typography.keyCap)
                    .padding(.vertical, metrics.spacing.xs)
                }
            }
        }
        .padding(.vertical, metrics.spacing.md)
        .task(id: result.id) { await loadDetails() }
    }

    private var rows: [InfoRow] {
        var rows: [InfoRow] = []
        if let moment = result.moment {
            let label = moment.source ?? String(localized: "Match")
            rows.append(
                InfoRow(
                    label: label,
                    value: "\(moment.badgeText) · \(moment.excerpt)"))
        }
        rows.append(contentsOf: [
            InfoRow(label: String(localized: "Name"), value: result.name),
            InfoRow(label: String(localized: "Where"), value: result.parentPath),
            InfoRow(
                label: String(localized: "Type"),
                value: details.typeName
                    ?? (result.isDirectory ? String(localized: "Folder") : String(localized: "File")))
        ])
        if let bytes = details.bytes {
            rows.append(
                InfoRow(
                    label: String(localized: "Size"),
                    value: Int64(bytes).formatted(.byteCount(style: .file))))
        }
        if let created = details.created {
            rows.append(
                InfoRow(
                    label: String(localized: "Created"),
                    value: Self.stampFormatter.string(from: created)))
        }
        if let modified = details.modified {
            rows.append(
                InfoRow(
                    label: String(localized: "Modified"),
                    value: Self.stampFormatter.string(from: modified)))
        }
        return rows
    }

    /// The type database spells a folder "folder"; the Type row reads like Finder's Kind.
    private nonisolated static func sentenceCased(_ name: String) -> String {
        name.prefix(1).localizedUppercase + name.dropFirst()
    }

    private func loadDetails() async {
        // Cleared first: the previous file's size must not sit under this one's name.
        details = Details()
        let url = result.url
        let isDirectory = result.isDirectory
        let loaded = await Task.detached(priority: .userInitiated) {
            FileSearchLocalMedia.withoutMaterializing {
                let values = try? url.resourceValues(forKeys: [
                    .contentTypeKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey
                ])
                return Details(
                    typeName: values?.contentType?.localizedDescription.map(Self.sentenceCased),
                    // A folder's own record is a few bytes, which is never what the row means.
                    bytes: isDirectory ? nil : values?.fileSize,
                    created: values?.creationDate,
                    modified: values?.contentModificationDate)
            }
        }.value
        guard !Task.isCancelled else { return }
        details = loaded
    }
}


private struct MatchingVideoFrames: View {
    @Environment(AppCore.self) private var core
    @Environment(\.metrics) private var metrics
    let result: FileSearchResult
    let blurred: Bool

    var body: some View {
        let frames = ([result.moment].compactMap { $0 } + result.additionalMoments)
            .sorted { $0.startMS < $1.startMS }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(frames, id: \.startMS) { frame in
                    Button {
                        core.fileSearchCoordinator.open(result.selecting(frame))
                    } label: {
                        VideoMomentTile(url: result.url, moment: frame, blurred: blurred)
                            .overlay {
                                if frame == result.moment {
                                    RoundedRectangle(cornerRadius: metrics.radius.barControl, style: .continuous)
                                        .strokeBorder(Color.accentColor, lineWidth: 1.5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help(blurred ? frame.timestamp : frame.excerpt)
                    .accessibilityLabel("Play at \(frame.timestamp)")
                }
            }
        }
        .frame(height: 56)
        .padding(.top, 8)
    }
}

private struct VideoMomentTile: View {
    @Environment(\.metrics) private var metrics
    let url: URL
    let moment: FileSearchResult.Moment
    let blurred: Bool
    @State private var thumbnail: NSImage?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black.opacity(0.25)
            if !blurred, let thumbnail {
                Image(nsImage: thumbnail).resizable().scaledToFill()
                    .frame(width: 94, height: 54).clipped()
            }
            Label(moment.timestamp, systemImage: "play.fill")
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(.black.opacity(0.65), in: Capsule())
                .padding(4)
        }
        .frame(width: 94, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: metrics.radius.barControl, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: metrics.radius.barControl, style: .continuous)
                .strokeBorder(Theme.Colors.separator.opacity(0.55), lineWidth: 0.5))
        .task(id: "\(url.path)|\(moment.startMS)|\(blurred)") {
            thumbnail = nil
            guard !blurred else { return }
            let image = await VideoFrameThumbnailCache.loadAsync(url: url, startMS: moment.startMS)
            if !Task.isCancelled { thumbnail = image }
        }
    }
}
