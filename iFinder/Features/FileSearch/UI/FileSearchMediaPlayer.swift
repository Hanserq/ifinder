import AVKit
import Carbon.HIToolbox
import Darwin
import SwiftUI

nonisolated enum FileSearchLocalMedia {
    /// Rejects non-local URLs, symlinks, cloud placeholders, and external media references.
    static func isLocalRegularFile(_ url: URL) -> Bool {
        var info = stat()
        guard url.isFileURL, url.host == nil || url.host?.isEmpty == true,
            lstat(url.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG,
            info.st_flags & UInt32(SF_DATALESS) == 0,
            (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) == url.path
        else { return false }
        return true
    }

    static func restrictedAsset(for url: URL) -> AVURLAsset? {
        guard isLocalRegularFile(url) else { return nil }
        return AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetShouldSupportAliasDataReferencesKey: false
        ])
    }

    static func withoutMaterializing<T>(_ body: () -> T) -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { if previous >= 0 { setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous) } }
        return body()
    }
}

/// Shared playback and trackpad scrubbing helpers for both inline previews and the scene window.
enum VideoScrubbing {
    static func togglePlayPause(_ player: AVPlayer) {
        if player.rate == 0 {
            if let item = player.currentItem,
                item.duration.isNumeric, item.duration.seconds > 0,
                player.currentTime().seconds >= item.duration.seconds - 0.1
            {
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            player.play()
        } else {
            player.pause()
        }
    }

    static func seekBy(_ seconds: Double, in player: AVPlayer) {
        guard seconds.isFinite, seconds != 0,
            let item = player.currentItem,
            item.duration.isNumeric, item.duration.seconds > 0
        else { return }
        let duration = item.duration.seconds
        let current = player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0
        let target = min(max(0, current + seconds), duration)
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: tolerance, toleranceAfter: tolerance)
    }

    static func deltaSeconds(for event: NSEvent, duration: Double) -> Double? {
        guard duration.isFinite, duration > 0 else { return nil }
        let dx = Double(event.scrollingDeltaX)
        let dy = Double(event.scrollingDeltaY)
        guard abs(dx) > abs(dy), abs(dx) > 0.25 else { return nil }
        if event.hasPreciseScrollingDeltas {
            let scale = max(0.04, min(0.25, duration / 600.0))
            return -dx * scale
        }
        return -dx * 2.0
    }
}

struct FileSearchMediaPlayer: View {

    @Environment(PaletteState.self) private var palette
    let url: URL
    var startMS: Int64? = nil
    var onQuickLook: (() -> Void)? = nil
    @State private var player: AVPlayer?

    /// One key for both teardown triggers, so no `onChange` races the task.
    private struct PlaybackKey: Equatable {
        let url: URL
        let isVisible: Bool
        let startMS: Int64?
    }

    var body: some View {
        PlayerSurface(player: player, interactive: false, onDoubleClick: onQuickLook)
            .task(id: PlaybackKey(url: url, isVisible: palette.isVisible, startMS: startMS)) {
                stop()
                guard palette.isVisible, let asset = FileSearchLocalMedia.restrictedAsset(for: url)
                else { return }
                let next = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                player = next
                if let startMS, startMS > 0 {
                    let target = await Self.clampedTime(startMS: startMS, in: asset)
                    guard !Task.isCancelled else { return }
                    let exact = await next.seek(
                        to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    if !exact, !Task.isCancelled {
                        let fallback = CMTime(seconds: 0.5, preferredTimescale: 600)
                        _ = await next.seek(
                            to: target, toleranceBefore: fallback, toleranceAfter: fallback)
                    }
                }
            }
            .onDisappear(perform: stop)
    }

    fileprivate static func clampedTime(startMS: Int64, in asset: AVURLAsset) async -> CMTime {
        let safeStart = max(0, startMS)
        if let duration = try? await asset.load(.duration),
            duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0
        {
            let maxMS = max(0, Int64((duration.seconds * 1_000).rounded(.down)) - 100)
            return CMTime(value: min(safeStart, maxMS), timescale: 1_000)
        }
        return CMTime(value: safeStart, timescale: 1_000)
    }

    /// Dropping the item too: a paused player still holds its asset reader and decoder open.
    private func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

/// `AVPlayerView`, since SwiftUI's `VideoPlayer` traps instantiating its own generic metadata.
private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer?
    let interactive: Bool
    var onDoubleClick: (() -> Void)? = nil

    func makeNSView(context: Context) -> AVPlayerView {
        let view: AVPlayerView
        if interactive {
            let interactiveView = InteractivePlayerView()
            view = interactiveView
        } else {
            let previewView = PreviewPlayerView()
            previewView.onDoubleClick = onDoubleClick
            view = previewView
        }
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = interactive
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if let preview = view as? PreviewPlayerView {
            preview.onDoubleClick = onDoubleClick
        }
        guard view.player !== player else { return }
        view.player = player
        if interactive, player != nil {
            DispatchQueue.main.async {
                view.window?.makeFirstResponder(view)
            }
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// Clicking play must not move the keyboard off the search field, and a transport button would.
/// Video surface clicks toggle playback and horizontal trackpad gestures scrub forward/backward.
private final class PreviewPlayerView: AVPlayerView, KeyboardFocusRefusing {
    var onDoubleClick: (() -> Void)?

    private func isAboveTransportBar(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return bounds.contains(point) && point.y > 48
    }

    override func mouseDown(with event: NSEvent) {
        if isAboveTransportBar(event), let player {
            if event.clickCount == 2, let onDoubleClick {
                onDoubleClick()
                return
            }
            if event.clickCount == 1 {
                VideoScrubbing.togglePlayPause(player)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if let player,
            let duration = player.currentItem?.duration.seconds,
            let delta = VideoScrubbing.deltaSeconds(for: event, duration: duration)
        {
            VideoScrubbing.seekBy(delta, in: player)
            return
        }
        super.scrollWheel(with: event)
    }

    override func swipe(with event: NSEvent) {
        if let player, event.deltaX != 0 {
            VideoScrubbing.seekBy(event.deltaX < 0 ? 5 : -5, in: player)
            return
        }
        super.swipe(with: event)
    }
}

/// Full keyboard-focusable player used by `ScenePlayback`: Space toggles playback, arrows/J/L seek,
/// and horizontal trackpad gestures scrub forward/backward.
private final class InteractivePlayerView: AVPlayerView {
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard let player else { return super.keyDown(with: event) }
        let hasShift = event.modifierFlags.contains(.shift)
        switch Int(event.keyCode) {
        case kVK_Space:
            VideoScrubbing.togglePlayPause(player)
        case kVK_LeftArrow:
            VideoScrubbing.seekBy(hasShift ? -15 : -5, in: player)
        case kVK_RightArrow:
            VideoScrubbing.seekBy(hasShift ? 15 : 5, in: player)
        case kVK_ANSI_J:
            VideoScrubbing.seekBy(-10, in: player)
        case kVK_ANSI_K:
            VideoScrubbing.togglePlayPause(player)
        case kVK_ANSI_L:
            VideoScrubbing.seekBy(10, in: player)
        default:
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if bounds.contains(point), point.y > 48, event.clickCount == 1, let player {
            window?.makeFirstResponder(self)
            VideoScrubbing.togglePlayPause(player)
            return
        }
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        if let player,
            let duration = player.currentItem?.duration.seconds,
            let delta = VideoScrubbing.deltaSeconds(for: event, duration: duration)
        {
            VideoScrubbing.seekBy(delta, in: player)
            return
        }
        super.scrollWheel(with: event)
    }

    override func swipe(with event: NSEvent) {
        if let player, event.deltaX != 0 {
            VideoScrubbing.seekBy(event.deltaX < 0 ? 5 : -5, in: player)
            return
        }
        super.swipe(with: event)
    }
}

/// The launcher dismisses on Return. This in-app player owns playback until Escape or close.
struct ScenePlayback: View {
    let url: URL
    let startMS: Int64
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        PlayerSurface(player: player, interactive: true)
            .background(.black)
            .overlay {
                if failed {
                    Text("Couldn’t play this scene").foregroundStyle(.white)
                } else if player == nil {
                    ProgressView()
                }
            }
            .task {
                guard let asset = FileSearchLocalMedia.restrictedAsset(for: url) else {
                    failed = true
                    return
                }
                let item = AVPlayerItem(asset: asset)
                let next = AVPlayer(playerItem: item)
                player = next
                if startMS > 0 {
                    let target = await FileSearchMediaPlayer.clampedTime(startMS: startMS, in: asset)
                    guard !Task.isCancelled else { return }
                    let exact = await next.seek(
                        to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    if !exact, !Task.isCancelled {
                        let fallback = CMTime(seconds: 0.5, preferredTimescale: 600)
                        _ = await next.seek(
                            to: target, toleranceBefore: fallback, toleranceAfter: fallback)
                    }
                }
                guard !Task.isCancelled else { return }
                if item.status == .failed {
                    failed = true
                    return
                }
                next.play()
            }
            .onDisappear {
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
            }
    }
}
