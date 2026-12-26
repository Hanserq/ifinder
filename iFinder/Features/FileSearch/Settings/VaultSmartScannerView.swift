import AppKit
import SwiftUI

/// Local folder scanner and optional NSFW model download panel inside Private Vault.
/// Never auto-moves files: always presents blurred candidates for explicit review and approval.
struct VaultSmartScannerView: View {
    @Environment(MainAppLink.self) private var mainApp
    @AppStorage("vaultScannerBlurPreviews") private var blurPreviews = true

    @State private var selectedFolderPath = ""
    @State private var selectedEngine: NSFWScanEngine = .embeddingGemma2
    @State private var sensitivity: Double = 0.50
    @State private var selectedPaths: Set<String> = []
    @State private var destinationVault: PrivateVaultService.VaultKind = .hidden

    private var scanner: NSFWContentScanner.Status { mainApp.status.vaultScanner }
    private var models: NSFWModelManager.Status { mainApp.status.nsfwModels }
    private var vault: PrivateVaultService.Status { mainApp.status.privateVault }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                scannerControlsCard
                reviewResultsSection
                modelsSection
            }
            .padding(18)
        }
        .onChange(of: scanner.candidates) { _, updated in
            let valid = Set(updated.map(\.path))
            selectedPaths = selectedPaths.intersection(valid)
        }
    }

    private var scannerControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Scan Folder for Sensitive Media", systemImage: "viewfinder")
                    .font(.headline)
                Spacer()
                Button {
                    blurPreviews.toggle()
                } label: {
                    Label(blurPreviews ? "Blurred" : "Visible", systemImage: blurPreviews ? "eye.slash" : "eye")
                }
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Text(
                    verbatim: selectedFolderPath.isEmpty
                        ? "Choose a folder of photos or videos to scan locally."
                        : selectedFolderPath
                )
                .font(.caption)
                .foregroundStyle(selectedFolderPath.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Choose Folder…") { pickFolder() }
            }

            HStack(spacing: 16) {
                Picker("Model", selection: $selectedEngine) {
                    ForEach(NSFWScanEngine.allCases) { engine in
                        Text(verbatim: engineLabel(engine)).tag(engine)
                    }
                }
                .frame(maxWidth: 320)

                HStack(spacing: 6) {
                    Text(verbatim: "Sensitivity")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $sensitivity, in: 0.20...0.85)
                        .frame(width: 120)
                    Text(verbatim: "\(Int((sensitivity * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 34, alignment: .trailing)
                }

                Spacer()

                if scanner.isScanning {
                    Button("Cancel") { mainApp.send(.cancelVaultScan) }
                } else {
                    Button("Scan Folder") {
                        mainApp.send(
                            .startVaultScan(
                                folderPath: selectedFolderPath,
                                engine: selectedEngine,
                                sensitivity: sensitivity))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedFolderPath.isEmpty)
                }
            }

            if scanner.isScanning {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(
                        value: scanner.totalCount > 0 ? Double(scanner.scannedCount) : nil,
                        total: Double(max(1, scanner.totalCount)))
                    Text(
                        verbatim:
                            "Scanning \(scanner.scannedCount.formatted()) / \(scanner.totalCount.formatted()) · \(scanner.currentFileName ?? "")"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()
                }
            }

            if let error = scanner.lastError {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.35)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
    }

    @ViewBuilder
    private var reviewResultsSection: some View {
        if !scanner.candidates.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Text(verbatim: "Review Candidates (\(scanner.candidates.count.formatted()))")
                        .font(.headline)
                    Button("Select All") {
                        selectedPaths = Set(scanner.candidates.map(\.path))
                    }
                    .controlSize(.small)
                    Button("Clear Selection") {
                        selectedPaths.removeAll()
                    }
                    .controlSize(.small)
                    Spacer()
                    Picker("Move to", selection: $destinationVault) {
                        Text(verbatim: "Private Vault").tag(PrivateVaultService.VaultKind.standard)
                        if vault.hiddenVaultRevealed || vault.viewingHiddenVault {
                            Text(verbatim: "Hidden Vault").tag(PrivateVaultService.VaultKind.hidden)
                        }
                    }
                    .frame(width: 210)
                    Button("Move Selected (\(selectedPaths.count.formatted()))") {
                        let target: PrivateVaultService.VaultKind =
                            (vault.hiddenVaultRevealed || vault.viewingHiddenVault)
                            ? destinationVault
                            : .standard
                        mainApp.send(.moveScanCandidatesToVault(Array(selectedPaths), targetVault: target))
                        selectedPaths.removeAll()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(selectedPaths.isEmpty)
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 12, alignment: .top)],
                    alignment: .leading,
                    spacing: 12
                ) {
                    ForEach(scanner.candidates) { candidate in
                        ScanCandidateCard(
                            candidate: candidate,
                            selected: selectedPaths.contains(candidate.path),
                            blurred: blurPreviews,
                            onToggle: {
                                if selectedPaths.contains(candidate.path) {
                                    selectedPaths.remove(candidate.path)
                                } else {
                                    selectedPaths.insert(candidate.path)
                                }
                            })
                    }
                }
            }
        }
    }

    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(verbatim: "Optional Local NSFW Models")
                    .font(.headline)
                Spacer()
                Button("Refresh") { mainApp.send(.refreshNSFWModels) }
                    .controlSize(.small)
            }
            Text(
                verbatim: "EmbeddingGemma 2 Zero-Shot works immediately using your installed 865 MB model (videos & photos, including nudity, explicit, and kissing scenes). Dedicated models download locally into Application Support/Models/ only when you click Download."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            ForEach(NSFWModelID.allCases) { model in
                modelRow(model)
            }

            if let error = models.lastError {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Text(
                verbatim: "To run a downloaded ONNX/Safetensors model natively on Apple Silicon Neural Engine without Python, run: Scripts/convert_nsfw_to_coreml.py <model-id>"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary.opacity(0.25)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
    }

    private func modelRow(_ model: NSFWModelID) -> some View {
        let isInstalled = models.installed.contains(model)
        let isCoreML = models.coreMLReady.contains(model)
        let isDownloading = models.downloading == model
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: model.displayName)
                    .font(.subheadline.weight(.medium))
                Text(verbatim: model.summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if isDownloading {
                    ProgressView(value: models.progressFraction)
                        .frame(maxWidth: 260)
                    Text(
                        verbatim:
                            "\(models.receivedBytes.formatted(.byteCount(style: .file))) / \(models.totalBytes.formatted(.byteCount(style: .file)))"
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isDownloading {
                Button("Cancel") { mainApp.send(.cancelNSFWModelDownload) }
                    .controlSize(.small)
            } else if isInstalled {
                let isReady = isCoreML || models.onnxReady.contains(model)
                let labelText = isCoreML
                    ? "Core ML Ready"
                    : (models.onnxReady.contains(model) ? "Ready (ONNX)" : "Downloaded")
                Label(labelText, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(isReady ? .green : .secondary)
                Button("Remove") { mainApp.send(.removeNSFWModel(model)) }
                    .controlSize(.small)
            } else {
                Button("Download") { mainApp.send(.downloadNSFWModel(model)) }
                    .controlSize(.small)
                    .disabled(models.downloading != nil)
            }
        }
        .padding(.vertical, 4)
    }

    private func engineLabel(_ engine: NSFWScanEngine) -> String {
        guard let modelID = engine.nsfwModelID else { return engine.displayName }
        if models.coreMLReady.contains(modelID) {
            return "\(engine.displayName) (Core ML)"
        }
        if models.onnxReady.contains(modelID) {
            return "\(engine.displayName) (Ready)"
        }
        if models.installed.contains(modelID) {
            return "\(engine.displayName) (Needs Core ML)"
        }
        return "\(engine.displayName) (Not downloaded)"
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Folder"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectedFolderPath = url.path
    }
}

private struct ScanCandidateCard: View {
    @Environment(MainAppLink.self) private var mainApp
    let candidate: NSFWContentScanner.Candidate
    let selected: Bool
    let blurred: Bool
    let onToggle: () -> Void

    @State private var thumbnail: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .frame(height: 112)
                    .overlay {
                        if let thumbnail {
                            GeometryReader { proxy in
                                Image(nsImage: thumbnail)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: proxy.size.width, height: proxy.size.height)
                                    .clipped()
                                    .blur(radius: blurred ? 18 : 0)
                            }
                        } else {
                            Rectangle().fill(.quaternary.opacity(0.6))
                            Image(systemName: candidate.isVideo ? "film" : "photo")
                                .font(.system(size: 26))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                HStack {
                    Text(verbatim: candidate.category)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.pink.opacity(0.85), in: Capsule())
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18))
                        .foregroundStyle(selected ? .accentColor : .white.opacity(0.9))
                }
                .padding(6)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipped()

            Text(verbatim: candidate.fileName)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack {
                Text(verbatim: "\(Int((candidate.score * 100).rounded()))% match")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.pink)
                    .monospacedDigit()
                if let ts = candidate.timestampMS {
                    Text(verbatim: formatMS(ts))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Text(verbatim: candidate.byteSize.formatted(.byteCount(style: .file)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .task(id: candidate.path) {
            guard let data = await mainApp.fetchScanCandidateThumbnail(
                path: candidate.path,
                isVideo: candidate.isVideo,
                timestampMS: candidate.timestampMS),
                let decoded = NSImage(data: data)
            else { return }
            thumbnail = decoded
        }
    }

    private func formatMS(_ ms: Int64) -> String {
        let total = max(0, ms / 1000)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
