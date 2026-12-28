import AVKit
import AppKit
import PDFKit
import SwiftUI

/// In-app viewer for decrypted Private Vault items (videos, images, PDFs, text).
/// PDF pages and video use in-memory data and asset loading inside iFinder.
@MainActor
final class PrivateVaultViewerController {
    private var window: AppWindowController?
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
            closesOnEscape: true,
            onClose: { [weak self] in
                self?.currentKey = nil
                self?.window = nil
            })
        window = controller
        controller.show { PrivateVaultViewerContent(fileName: fileName, payload: payload) }
    }

    func close() {
        currentKey = nil
        window?.close()
        window = nil
    }
}

private struct PrivateVaultViewerContent: View {
    let fileName: String
    let payload: PrivateVaultService.ViewerPayload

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
                VaultVideoPlayerView(movie: movie).background(.black)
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
    @State private var player: AVPlayer?

    var body: some View {
        VaultAVPlayerRepresentable(player: player)
            .onAppear {
                let next = AVPlayer(playerItem: AVPlayerItem(asset: movie.asset))
                player = next
                next.play()
            }
            .onDisappear {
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
