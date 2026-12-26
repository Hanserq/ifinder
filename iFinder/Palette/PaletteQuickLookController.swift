import AppKit
import AVKit
import Carbon.HIToolbox
import QuickLookUI
import SwiftUI

/// The Quick Look preview controller over a palette that stays up behind it.
/// Uses macOS `QLPreviewPanel` normally, and a frameless floating Quick Look video panel
/// when a video moment carries a timestamp (`QLPreviewPanel` has no public seek API).
@MainActor
final class PaletteQuickLookController: NSObject {
    var onKeyLost: (() -> Void)?
    private var item: PreviewItem?
    private var keyObserver: NotificationToken?
    private var videoPanel: VideoQuickLookPanel?
    private var videoKeyObserver: NotificationToken?
    private var videoURL: URL?
    private var videoStartMS: Int64?

    var isVisible: Bool {
        (QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible)
            || (videoPanel?.isVisible == true)
    }

    var acceptsControl: Bool { item != nil }

    func toggle(_ url: URL, title: String? = nil, startMS: Int64? = nil, blurred: Bool = false) {
        if let startMS, startMS > 0 {
            if videoPanel?.isVisible == true, videoURL == url, videoStartMS == startMS {
                close()
                return
            }
            closeSystemPanel()
            showVideoQuickLook(
                url: url, title: title ?? url.lastPathComponent, startMS: startMS, blurred: blurred)
            return
        }

        closeVideoPanel()
        guard !(QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible)
            || item?.previewItemURL != url
        else {
            close()
            return
        }
        item = PreviewItem(url: url, title: title)
        guard let panel = QLPreviewPanel.shared() else { return }
        // Takes key as the palette does: macOS may refuse to activate an accessory app.
        panel.styleMask.insert(.nonactivatingPanel)
        if panel.isVisible { panel.reloadData() }
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        closeVideoPanel()
        closeSystemPanel()
    }

    private func closeSystemPanel() {
        guard QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible else { return }
        QLPreviewPanel.shared().orderOut(nil)
    }

    private func closeVideoPanel() {
        videoKeyObserver = nil
        videoURL = nil
        videoStartMS = nil
        guard let panel = videoPanel else { return }
        panel.stopAndClear()
        panel.orderOut(nil)
        videoPanel = nil
    }

    private func showVideoQuickLook(url: URL, title: String, startMS: Int64, blurred: Bool) {
        let hostPanel = NSApp.keyWindow
        let previous = videoPanel
        previous?.stopAndClear()
        previous?.orderOut(nil)

        let screenFrame = (hostPanel?.screen ?? NSScreen.underCursor ?? NSScreen.primary)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(
            width: min(920, max(560, screenFrame.width * 0.62)),
            height: min(560, max(360, screenFrame.height * 0.62)))
        let origin = CGPoint(
            x: (screenFrame.midX - size.width / 2).rounded(),
            y: (screenFrame.midY - size.height / 2).rounded())
        let rect = NSRect(origin: origin, size: size)

        let panel = VideoQuickLookPanel(
            contentRect: rect,
            url: url,
            title: title,
            startMS: startMS,
            blurred: blurred,
            onClose: { [weak self, weak hostPanel] in
                guard let self else { return }
                self.closeVideoPanel()
                hostPanel?.makeKey()
            })

        videoPanel = panel
        videoURL = url
        videoStartMS = startMS

        let center = NotificationCenter.default
        let token = center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteKeyLost() }
        }
        videoKeyObserver = NotificationToken(token, center: center)
        panel.makeKeyAndOrderFront(nil)
    }

    func beginControl(of panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
        panel.level = .dialog
        panel.collectionBehavior.insert(.fullScreenAuxiliary)
        observeKeyLoss(of: panel)
    }

    func endControl(of panel: QLPreviewPanel) {
        panel.dataSource = nil
        panel.delegate = nil
        keyObserver = nil
        item = nil
    }

    /// Key moves between the palette and the panel, so only its leaving both is a click away.
    func noteKeyLost() {
        DispatchQueue.main.async { [weak self] in
            guard let self, isVisible, NSApp.keyWindow == nil else { return }
            onKeyLost?()
        }
    }

    private func observeKeyLoss(of panel: QLPreviewPanel) {
        let center = NotificationCenter.default
        let token = center.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteKeyLost() }
        }
        keyObserver = NotificationToken(token, center: center)
    }
}

extension PaletteQuickLookController: @MainActor QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel?) -> Int { item == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel?, previewItemAt index: Int) -> (any QLPreviewItem)? {
        item
    }
}

extension PaletteQuickLookController: @MainActor QLPreviewPanelDelegate {
    func previewPanel(_ panel: QLPreviewPanel?, handle event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        let isCommandY = event.modifierFlags.contains(.command)
            && ASCIIKeyboardLayout.character(for: event)?.lowercased() == "y"
        let isBareSpace = event.keyCode == 49
            && event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
        guard isCommandY || isBareSpace else { return false }
        if !event.isARepeat { close() }
        return true
    }
}

private final class PreviewItem: NSObject, QLPreviewItem {
    let previewItemURL: URL?
    let previewItemTitle: String?

    init(url: URL, title: String?) {
        previewItemURL = url
        previewItemTitle = title
    }
}

/// Frameless floating Quick Look-style panel that seeks directly to `startMS` and plays.
@MainActor
private final class VideoQuickLookPanel: NSPanel {
    private let state: VideoQuickLookState
    private let onClose: () -> Void

    init(
        contentRect: NSRect, url: URL, title: String, startMS: Int64,
        blurred: Bool, onClose: @escaping () -> Void
    ) {
        self.state = VideoQuickLookState(url: url, title: title, startMS: startMS, isBlurred: blurred)
        self.onClose = onClose
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false)
        isFloatingPanel = true
        level = .dialog
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        minSize = NSSize(width: 420, height: 260)

        let root = VideoQuickLookView(state: state, onClose: onClose)
        let host = NSHostingView(rootView: root)
        host.wantsLayer = true
        contentView = host
        state.start()
    }

    override var canBecomeKey: Bool { true }

    func stopAndClear() {
        state.stop()
    }

    override func cancelOperation(_ sender: Any?) {
        onClose()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = Int(event.keyCode)
            let isCmdY = mods == .command && ASCIIKeyboardLayout.character(for: event)?.lowercased() == "y"
            if key == kVK_Escape || isCmdY || (key == kVK_Space && mods.isEmpty) {
                if !event.isARepeat { onClose() }
                return
            }
            if let player = state.player {
                switch key {
                case kVK_LeftArrow:
                    VideoScrubbing.seekBy(mods.contains(.shift) ? -15 : -5, in: player)
                    return
                case kVK_RightArrow:
                    VideoScrubbing.seekBy(mods.contains(.shift) ? 15 : 5, in: player)
                    return
                case kVK_ANSI_J:
                    VideoScrubbing.seekBy(-10, in: player)
                    return
                case kVK_ANSI_K:
                    VideoScrubbing.togglePlayPause(player)
                    return
                case kVK_ANSI_L:
                    VideoScrubbing.seekBy(10, in: player)
                    return
                default:
                    break
                }
            }
        }
        super.sendEvent(event)
    }
}

@MainActor
@Observable
private final class VideoQuickLookState {
    let url: URL
    let title: String
    let startMS: Int64
    var player: AVPlayer?
    var failed = false
    var isBlurred: Bool
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    init(url: URL, title: String, startMS: Int64, isBlurred: Bool) {
        self.url = url
        self.title = title
        self.startMS = startMS
        self.isBlurred = isBlurred
    }

    func start() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            guard let asset = FileSearchLocalMedia.restrictedAsset(for: url) else {
                failed = true
                return
            }
            let item = AVPlayerItem(asset: asset)
            let next = AVPlayer(playerItem: item)
            player = next
            let safeStart = max(0, startMS)
            if safeStart > 0 {
                let target: CMTime
                if let duration = try? await asset.load(.duration),
                    duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0
                {
                    let maxMS = max(0, Int64((duration.seconds * 1_000).rounded(.down)) - 100)
                    target = CMTime(value: min(safeStart, maxMS), timescale: 1_000)
                } else {
                    target = CMTime(value: safeStart, timescale: 1_000)
                }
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
    }

    func stop() {
        loadTask?.cancel()
        loadTask = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }
}

private struct VideoQuickLookView: View {
    let state: VideoQuickLookState
    let onClose: () -> Void

    private let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
            if state.failed {
                Text(verbatim: "Couldn’t preview this video")
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FloatingPlayerView(player: state.player)
                    .blur(radius: state.isBlurred ? 24 : 0)
            }
            if state.isBlurred && !state.failed {
                Button {
                    state.isBlurred = false
                } label: {
                    Label("Blurred · Click to reveal", systemImage: "eye.slash")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.68), in: Capsule())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 9, weight: .bold))
                    Text(verbatim: state.title)
                        .font(.callout.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.55), in: Capsule())
                Spacer()
                Button {
                    state.isBlurred.toggle()
                } label: {
                    Image(systemName: state.isBlurred ? "eye.slash" : "eye")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .help(state.isBlurred ? "Reveal video preview" : "Blur video preview")
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(.black.opacity(0.55), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Close Quick Look (Space or Esc)")
            }
            .padding(12)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 1))
    }
}

private struct FloatingPlayerView: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
