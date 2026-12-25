import AVKit
import SwiftUI

struct FileSearchMediaPlayer: View {

    @Environment(PaletteState.self) private var palette
    let url: URL
    var startMS: Int64? = nil
    @State private var player: AVPlayer?

    /// One key for both teardown triggers, so no `onChange` races the task.
    private struct PlaybackKey: Equatable {
        let url: URL
        let isVisible: Bool
        let startMS: Int64?
    }

    var body: some View {
        PlayerSurface(player: player)
            .task(id: PlaybackKey(url: url, isVisible: palette.isVisible, startMS: startMS)) {
                stop()
                guard palette.isVisible else { return }
                let next = AVPlayer(url: url)
                player = next
                if let startMS {
                    await next.seek(to: CMTime(value: startMS, timescale: 1_000),
                        toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
            .onDisappear(perform: stop)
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

    func makeNSView(context: Context) -> AVPlayerView {
        let view = PreviewPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        guard view.player !== player else { return }
        view.player = player
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// Clicking play must not move the keyboard off the search field, and a transport button would.
private final class PreviewPlayerView: AVPlayerView, KeyboardFocusRefusing {}

/// The launcher dismisses on Return. This in-app player owns playback until Escape or close.
struct ScenePlayback: View {
    let url: URL
    let startMS: Int64
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        PlayerSurface(player: player)
            .background(.black)
            .overlay {
                if failed {
                    Text("Couldn’t play this scene").foregroundStyle(.white)
                } else if player == nil {
                    ProgressView()
                }
            }
            .task {
                let asset = AVURLAsset(url: url, options: [
                    AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
                    AVURLAssetShouldSupportAliasDataReferencesKey: false
                ])
                let next = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                let ready = await next.seek(to: CMTime(value: startMS, timescale: 1_000),
                    toleranceBefore: .zero, toleranceAfter: .zero)
                guard !Task.isCancelled else { return }
                guard ready else { failed = true; return }
                player = next
                next.play()
            }
            .onDisappear {
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
            }
    }
}
