import AVKit
import AppKit
import Carbon.HIToolbox
import PDFKit
import SwiftUI

/// Bridges the active `AVPlayer` inside SwiftUI to window-level Quick Look key handling.
@MainActor
private final class PrivateVaultPlaybackHandle {
    var player: AVPlayer?

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    func clear(ifMatching candidate: AVPlayer?) {
        guard let candidate, player === candidate else { return }
        stop()
    }
}

/// In-app viewer for decrypted Private Vault items (videos, images, PDFs, text).
/// Floats above Settings and the launcher palette; PDF pages and video use in-memory loading only.
@MainActor
final class PrivateVaultViewerController {
    struct WindowConfiguration: Equatable {
        let contentSize: CGSize
        let minimumSize: CGSize
        let level: NSWindow.Level
        let collectionBehavior: NSWindow.CollectionBehavior
        let activatesIgnoringOtherApps: Bool
        let closesOnEscape: Bool
    }

    enum ViewerKeyAction: Equatable {
        case close
        case seek(seconds: Double)
        case togglePlayPause
    }

    static let windowConfiguration = WindowConfiguration(
        contentSize: CGSize(width: 860, height: 620),
        minimumSize: CGSize(width: 460, height: 320),
        level: .dialog,
        collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary],
        activatesIgnoringOtherApps: true,
        closesOnEscape: true
    )

    static func keyAction(
        keyCode: Int,
        modifiers: NSEvent.ModifierFlags,
        asciiCharacter: String?,
        hasPlayer: Bool,
        isEditableTextResponder: Bool
    ) -> ViewerKeyAction? {
        let mods = modifiers.intersection([.command, .option, .control, .shift])
        if keyCode == kVK_Escape && mods.isEmpty {
            return .close
        }
        if mods == .command && asciiCharacter?.lowercased() == "y" {
            return .close
        }
        if keyCode == kVK_Space && mods.isEmpty && !isEditableTextResponder {
            return .close
        }
        guard hasPlayer else { return nil }
        switch keyCode {
        case kVK_LeftArrow where mods.isDisjoint(with: [.command, .option, .control]):
            return .seek(seconds: mods.contains(.shift) ? -15 : -5)
        case kVK_RightArrow where mods.isDisjoint(with: [.command, .option, .control]):
            return .seek(seconds: mods.contains(.shift) ? 15 : 5)
        case kVK_ANSI_J where mods.isEmpty:
            return .seek(seconds: -10)
        case kVK_ANSI_K where mods.isEmpty:
            return .togglePlayPause
        case kVK_ANSI_L where mods.isEmpty:
            return .seek(seconds: 10)
        default:
            return nil
        }
    }

    var onClosed: (() -> Void)?
    var onResignKey: (() -> Void)?

    private var window: AppWindowController?
    private var currentKey: String?
    private var activeMovie: PrivateVaultMovie?
    private let playback = PrivateVaultPlaybackHandle()
    private var activeToken: UUID?
    private var isReplacing = false
    private var isClosing = false
    private(set) var isOpening = false
    private var pendingReturnFocus: (() -> Void)?

    var isOpen: Bool { window != nil }
    var isKeyWindow: Bool { window?.nsWindow?.isKeyWindow == true }
    var nsWindow: NSWindow? { window?.nsWindow }

    func isShowing(key: String) -> Bool {
        window != nil && currentKey == key
    }

    func show(
        key: String = "",
        title: String,
        fileName: String,
        payload: PrivateVaultService.ViewerPayload,
        activation: ActivationPolicy,
        onCloseReturnFocus: (() -> Void)? = nil
    ) {
        isReplacing = isOpen
        close()
        isReplacing = false

        currentKey = key
        pendingReturnFocus = onCloseReturnFocus
        if case .video(let movie) = payload {
            activeMovie = movie
        }
        let token = UUID()
        activeToken = token
        isOpening = true

        let config = Self.windowConfiguration
        let controller = AppWindowController(
            title: title,
            contentSize: config.contentSize,
            minimumSize: config.minimumSize,
            resizable: true,
            activation: activation,
            closesOnEscape: config.closesOnEscape,
            windowLevel: config.level,
            collectionBehavior: config.collectionBehavior,
            activatesIgnoringOtherApps: config.activatesIgnoringOtherApps,
            onResignKey: { [weak self] in
                guard let self, self.activeToken == token, !self.isOpening, !self.isClosing else {
                    return
                }
                self.onResignKey?()
            },
            onKeyDown: { [weak self] event in
                guard let self, self.activeToken == token else { return false }
                return self.handleKeyDown(event)
            },
            onClose: { [weak self] in
                guard let self, self.activeToken == token else { return }
                self.isClosing = true
                defer { self.isClosing = false }
                let replacing = self.isReplacing
                let returnFocus = self.pendingReturnFocus
                self.pendingReturnFocus = nil
                self.activeToken = nil
                self.playback.stop()
                self.activeMovie?.invalidate()
                self.activeMovie = nil
                self.currentKey = nil
                self.window = nil
                self.isOpening = false
                if !replacing {
                    returnFocus?()
                    self.onClosed?()
                }
            })
        window = controller
        controller.show {
            PrivateVaultViewerContent(fileName: fileName, payload: payload, playback: playback)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.activeToken == token else { return }
            self.isOpening = false
        }
    }

    func close() {
        isClosing = true
        defer { isClosing = false }
        isOpening = false
        playback.stop()
        activeMovie?.invalidate()
        activeMovie = nil
        currentKey = nil
        let existing = window
        window = nil
        existing?.close()
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let isEditableText = (window?.nsWindow?.firstResponder as? NSTextView)?.isEditable == true
        guard let action = Self.keyAction(
            keyCode: Int(event.keyCode),
            modifiers: event.modifierFlags,
            asciiCharacter: ASCIIKeyboardLayout.character(for: event),
            hasPlayer: playback.player != nil,
            isEditableTextResponder: isEditableText)
        else { return false }

        switch action {
        case .close:
            if !event.isARepeat { close() }
            return true
        case .seek(let seconds):
            if let player = playback.player {
                VideoScrubbing.seekBy(seconds, in: player)
            }
            return true
        case .togglePlayPause:
            if !event.isARepeat, let player = playback.player {
                VideoScrubbing.togglePlayPause(player)
            }
            return true
        }
    }
}

private struct PrivateVaultViewerContent: View {
    let fileName: String
    let payload: PrivateVaultService.ViewerPayload
    let playback: PrivateVaultPlaybackHandle

    var body: some View {
        Group {
            switch payload {
            case .imageData(let data):
                if let image = NSImage(data: data) {
                    GeometryReader { proxy in
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                    .background(.black)
                } else {
                    Text(verbatim: "Couldn’t decode image.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .textContent(let text):
                ScrollView {
                    Text(verbatim: text)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                .background(Color(nsColor: .textBackgroundColor))
            case .video(let movie):
                VaultVideoPlayerView(movie: movie, playback: playback).background(.black)
            case .pdfData(let data):
                VaultPDFView(data: data)
            case .unsupported:
                VStack(spacing: 12) {
                    Image(systemName: "doc.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text(verbatim: fileName)
                        .font(.headline)
                    Text("Restore this file to open it in another app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct VaultVideoPlayerView: View {
    let movie: PrivateVaultMovie
    let playback: PrivateVaultPlaybackHandle
    @State private var player: AVPlayer?

    var body: some View {
        VaultAVPlayerRepresentable(player: player)
            .onAppear {
                let next = AVPlayer(playerItem: AVPlayerItem(asset: movie.asset))
                player = next
                playback.player = next
                next.play()
            }
            .onDisappear {
                playback.clear(ifMatching: player)
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
                movie.invalidate()
            }
    }
}

private struct VaultAVPlayerRepresentable: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.allowsPictureInPicturePlayback = false
        view.showsSharingServiceButton = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }
}

private struct VaultPDFView: NSViewRepresentable {
    let data: Data

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = PDFDocument(data: data)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {}

    static func dismantleNSView(_ view: PDFView, coordinator: ()) {
        view.document = nil
    }
}
