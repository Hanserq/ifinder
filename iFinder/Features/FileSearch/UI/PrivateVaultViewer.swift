import AVKit
import AppKit
import PDFKit
import SwiftUI

/// In-app viewer for decrypted Private Vault items (videos, images, PDFs, text).
/// Never hands files to Finder, QuickTime, or external apps; deletes ephemeral temp files on close.
@MainActor
final class PrivateVaultViewerController {
    private var window: AppWindowController?
    private var cleanupHandler: (@Sendable () -> Void)?
    private var currentKey: String?

    var isOpen: Bool { window != nil }

    func isShowing(key: String) -> Bool {
        window != nil && currentKey == key
    }

    func show(
        key: String = "",
        title: String,
        fileName: String,
        payload: PrivateVaultService.ViewerPayload,
        activation: ActivationPolicy
    ) {
        close()
        currentKey = key
        let contentSize = CGSize(width: 860, height: 620)
        let controller = AppWindowController(
            title: title,
            contentSize: contentSize,
            minimumSize: CGSize(width: 460, height: 320),
            resizable: true,
            activation: activation,
            closesOnEscape: true)
        if case .tempFile(_, let cleanup) = payload {
            cleanupHandler = cleanup
        }
        window = controller
        controller.show { [weak self] in
            PrivateVaultViewerContent(
                fileName: fileName,
                payload: payload,
                onDisappearCleanup: { self?.runCleanup() })
        }
    }

    func close() {
        currentKey = nil
        window?.close()
        window = nil
        runCleanup()
    }

    private func runCleanup() {
        currentKey = nil
        let handler = cleanupHandler
        cleanupHandler = nil
        handler?()
    }
}

private struct PrivateVaultViewerContent: View {
    let fileName: String
    let payload: PrivateVaultService.ViewerPayload
    let onDisappearCleanup: () -> Void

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
            case .tempFile(let url, _):
                let ext = (fileName as NSString).pathExtension.lowercased()
                if ["mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"].contains(ext) {
                    VaultVideoPlayerView(url: url)
                        .background(.black)
                } else if ext == "pdf" {
                    VaultPDFView(url: url)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "doc.fill")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text(verbatim: fileName)
                            .font(.headline)
                        Text(verbatim: "Preview isn’t available for this file type inside the vault. Restore it to open with another app.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 340)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onDisappear(perform: onDisappearCleanup)
    }
}

private struct VaultVideoPlayerView: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VaultAVPlayerRepresentable(player: player)
            .onAppear {
                let asset = AVURLAsset(url: url, options: [
                    AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
                    AVURLAssetShouldSupportAliasDataReferencesKey: false
                ])
                let next = AVPlayer(playerItem: AVPlayerItem(asset: asset))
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

private struct VaultAVPlayerRepresentable: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }
}

private struct VaultPDFView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.document = PDFDocument(url: url)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        if view.document?.documentURL != url {
            view.document = PDFDocument(url: url)
        }
    }
}
