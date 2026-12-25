import AVFoundation
import CoreMedia
import Foundation
import UniformTypeIdentifiers

struct ValidatedAsset: Sendable {
    let url: URL
    let asset: AVURLAsset
    let durationMS: Int64
    let videoTimeRange: CMTimeRange
}

enum MediaValidator {
    private static let playlistExtensions: Set<String> = [
        "m3u", "m3u8", "pls", "xspf", "asx", "wpl",
        "smil", "ram", "qtl", "strm", "mpd", "f4m",
        "cue", "b4s", "jspf"
    ]

    private static let playlistUTTypeIdentifiers: [String] = [
        "public.playlist",
        "public.m3u-playlist",
        "com.apple.m3u-playlist",
        "org.xspf.playlist",
        "public.pls-playlist",
        "com.microsoft.windows-media-asx",
        "com.apple.quicktime-link",
        "public.smil"
    ]

    static func validateAndLoad(url: URL) async throws -> ValidatedAsset {
        try Task.checkCancellation()

        // Reject any non-file scheme (http, https, rtsp, data, etc.).
        guard url.isFileURL else {
            throw SceneSearchError.nonFileURL(url.absoluteString)
        }

        // Reject file URLs pointing to a remote host (RFC 8089).
        if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" {
            throw SceneSearchError.nonLocalMedia(url.absoluteString)
        }

        let fileURL = url.standardizedFileURL

        // Fast-reject well-known playlist extensions before touching file contents.
        if playlistExtensions.contains(fileURL.pathExtension.lowercased()) {
            throw SceneSearchError.playlistNotSupported(fileURL.lastPathComponent)
        }

        try validateFileResource(at: fileURL)
        try sniffForPlaylistHeader(at: fileURL)
        try Task.checkCancellation()

        // Create AVURLAsset strictly offline with all external media/alias references forbidden.
        let options: [String: Any] = [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetShouldSupportAliasDataReferencesKey: false,
            AVURLAssetAllowsCellularAccessKey: false,
            AVURLAssetAllowsExpensiveNetworkAccessKey: false,
            AVURLAssetAllowsConstrainedNetworkAccessKey: false
        ]
        let asset = AVURLAsset(url: fileURL, options: options)

        let duration: CMTime
        let isPlayable: Bool
        let hasProtectedContent: Bool
        let videoTracks: [AVAssetTrack]

        do {
            let (loadedDuration, loadedPlayable, loadedProtected, loadedTracks) = try await asset.load(
                .duration,
                .isPlayable,
                .hasProtectedContent,
                .tracks
            )
            duration = loadedDuration
            isPlayable = loadedPlayable
            hasProtectedContent = loadedProtected
            videoTracks = loadedTracks.filter { $0.mediaType == .video }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let description = String(describing: error)
            if description.lowercased().contains("reference") {
                throw SceneSearchError.externalReferenceNotSupported(description)
            }
            throw SceneSearchError.unreadableFile(description)
        }

        try Task.checkCancellation()

        if hasProtectedContent {
            throw SceneSearchError.protectedContentNotSupported(fileURL.lastPathComponent)
        }

        guard isPlayable else {
            throw SceneSearchError.unreadableFile("Asset is not playable: \(fileURL.lastPathComponent)")
        }

        guard let primaryVideoTrack = videoTracks.first else {
            throw SceneSearchError.noVideoTrack(fileURL.lastPathComponent)
        }

        let durationMS = try validateDuration(duration)

        let videoTimeRange: CMTimeRange
        do {
            videoTimeRange = try await primaryVideoTrack.load(.timeRange)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SceneSearchError.unreadableFile(String(describing: error))
        }

        let trackStart = videoTimeRange.start
        let trackDuration = videoTimeRange.duration
        guard trackStart.isValid, trackStart.isNumeric, !trackStart.isIndefinite,
              trackDuration.isValid, trackDuration.isNumeric, !trackDuration.isIndefinite,
              CMTimeGetSeconds(trackDuration) > 0 else {
            throw SceneSearchError.invalidDuration("Video track has an invalid time range.")
        }

        // Check for external/non-self-contained references reported via segment metadata if unavailable above.
        // AVAssetReferenceRestrictions.forbidAll already rejects external URLs and separate local files at load time.

        return ValidatedAsset(
            url: fileURL,
            asset: asset,
            durationMS: durationMS,
            videoTimeRange: videoTimeRange
        )
    }

    private static func validateFileResource(at fileURL: URL) throws {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isReadableKey,
            .isAliasFileKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey,
            .volumeIsLocalKey,
            .fileSizeKey
        ]

        let values: URLResourceValues
        do {
            values = try fileURL.resourceValues(forKeys: keys)
        } catch {
            throw SceneSearchError.unreadableFile("Unable to inspect file \(fileURL.lastPathComponent): \(error.localizedDescription)")
        }

        if values.isDirectory == true {
            throw SceneSearchError.unreadableFile("Expected a regular file, got a directory.")
        }

        if values.isAliasFile == true {
            throw SceneSearchError.externalReferenceNotSupported("Alias files are not supported.")
        }

        guard values.isRegularFile == true else {
            throw SceneSearchError.unreadableFile("Path is not a regular file.")
        }

        guard values.isReadable == true,
              FileManager.default.isReadableFile(atPath: fileURL.path) else {
            throw SceneSearchError.unreadableFile("File is not readable.")
        }

        if let isLocal = values.volumeIsLocal, !isLocal {
            throw SceneSearchError.nonLocalMedia("Volume is not local.")
        }

        if values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus != .current {
            throw SceneSearchError.nonLocalMedia("Cloud-backed file is not fully downloaded locally.")
        }

        if let fileSize = values.fileSize, fileSize <= 0 {
            throw SceneSearchError.unreadableFile("File is empty.")
        }

        // LaunchServices (.contentTypeKey) can be unavailable in restricted sandboxes (kLSDataUnavailableErr);
        // fall back to filename-extension UTType and still rely on header sniffing below.
        let contentType = (try? fileURL.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: fileURL.pathExtension)
        if let contentType {
            for identifier in playlistUTTypeIdentifiers {
                if let playlistType = UTType(identifier), contentType.conforms(to: playlistType) {
                    throw SceneSearchError.playlistNotSupported(fileURL.lastPathComponent)
                }
            }
            if contentType.conforms(to: .m3uPlaylist) {
                throw SceneSearchError.playlistNotSupported(fileURL.lastPathComponent)
            }
        }
    }

    private static func sniffForPlaylistHeader(at fileURL: URL) throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw SceneSearchError.unreadableFile("Unable to open file for reading.")
        }
        defer { try? handle.close() }

        let headerData: Data
        do {
            headerData = try handle.read(upToCount: 512) ?? Data()
        } catch {
            throw SceneSearchError.unreadableFile("Unable to read file header.")
        }

        guard !headerData.isEmpty else {
            throw SceneSearchError.unreadableFile("File is empty.")
        }

        // Only inspect text-like prefixes for disguised playlist manifests.
        if let prefix = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .ascii) {
            let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let playlistPrefixes = [
                "#extm3u",
                "#extinf",
                "[playlist]",
                "<asx",
                "<smil",
                "<mpd",
                "<playlist"
            ]
            if playlistPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
                throw SceneSearchError.playlistNotSupported(fileURL.lastPathComponent)
            }
            if trimmed.hasPrefix("<?xml") &&
                (trimmed.contains("<playlist") || trimmed.contains("<asx") ||
                 trimmed.contains("<smil") || trimmed.contains("<mpd")) {
                throw SceneSearchError.playlistNotSupported(fileURL.lastPathComponent)
            }
        }
    }

    static func validateDuration(_ duration: CMTime) throws -> Int64 {
        guard duration.isValid,
              duration.isNumeric,
              !duration.isIndefinite,
              !duration.isNegativeInfinity,
              !duration.isPositiveInfinity else {
            throw SceneSearchError.invalidDuration("Asset duration is not a finite numeric time.")
        }

        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else {
            throw SceneSearchError.invalidDuration("Asset duration must be positive.")
        }

        let scaledMS = seconds * 1_000.0
        guard scaledMS.isFinite, scaledMS < Double(Int64.max) else {
            throw SceneSearchError.invalidDuration("Asset duration overflows millisecond representation.")
        }

        // Floor to milliseconds so all end-exclusive intervals satisfy endMS <= exact duration.
        let durationMS = Int64(scaledMS.rounded(.down))
        guard durationMS > 0 else {
            throw SceneSearchError.invalidDuration("Asset duration is shorter than 1 ms.")
        }

        return durationMS
    }
}
