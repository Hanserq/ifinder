import AppKit
import SwiftUI

/// Local folder scanner and optional NSFW model download panel inside Private Vault.
/// Never auto-moves files: always presents blurred candidates for explicit review and approval.
struct VaultSmartScannerView: View {
    let reviewMove: (VaultImportRequest) -> Void
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
    @AppStorage("vaultScannerBlurPreviews") private var blurPreviews = true

    @State private var selectedFolderPath = ""
    @State private var selectedEngine: NSFWScanEngine = .embeddingGemma2
    @State private var sensitivity: Double = 0.50
    @State private var selectedPaths: Set<String> = []
    @State private var batchName = ""
    @State private var batchError: String?
    @State private var destinationVault: PrivateVaultService.VaultKind = .hidden

    private var scanner: NSFWContentScanner.Status {
        var status = mainApp.status.vaultScanner
        status.candidates = mainApp.vaultScanCandidates
        return status
    }
    private var models: NSFWModelManager.Status { mainApp.status.nsfwModels }
    private var vault: PrivateVaultService.Status { mainApp.status.privateVault }
    private var importStatus: VaultImportCoordinator.Progress? { mainApp.status.vaultImport }
    private var moving: Bool { importStatus?.isRunning == true }
    private var surfaceStyle: SettingsSurfaceStyle {
        SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                scannerControlsCard
                reviewResultsSection
                modelsSection
            }
            .padding(18)
        }
        .disabled(moving)
        .onAppear {
            mainApp.setScannerPaneVisible(true)
            selectedFolderPath = scanner.targetFolderPath
        }
        .onDisappear {
            mainApp.setScannerPaneVisible(false)
        }
        .onChange(of: scanner.scanID) { _, _ in selectedPaths = [] }
        .onChange(of: scanner.candidates) { _, updated in
            let valid = Set(updated.map(\.path))
            selectedPaths = selectedPaths.intersection(valid)
        }
    }

    private var scannerControlsCard: some View {
        let style = surfaceStyle
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                SettingsSymbolTile(symbol: "viewfinder", tint: .indigo)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Scan Folder for Sensitive Media")
                        .font(.headline)
                    Text("Scans up to 2,000 local images and videos. Nothing moves until you confirm.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    blurPreviews.toggle()
                } label: {
                    Label(blurPreviews ? "Blurred" : "Visible", systemImage: blurPreviews ? "eye.slash" : "eye")
                }
                .controlSize(.small)
                .accessibilityLabel(blurPreviews ? "Show scan preview thumbnails" : "Blur scan preview thumbnails")
            }

            HStack(spacing: Theme.Spacing.sm) {
                Group {
                    if selectedFolderPath.isEmpty {
                        Text("Choose a folder of photos or videos to scan locally.")
                    } else {
                        Text(verbatim: selectedFolderPath)
                    }
                }
                .font(.caption)
                .foregroundStyle(selectedFolderPath.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(style.controlFill))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
                Button("Choose Folder…") { pickFolder() }.disabled(scanner.isScanning)
            }

            HStack(spacing: Theme.Spacing.lg) {
                Picker("Model", selection: $selectedEngine) {
                    ForEach(NSFWScanEngine.allCases) { engine in
                        Text(verbatim: engineLabel(engine)).tag(engine)
                    }
                }
                .frame(maxWidth: 320)
                .disabled(scanner.isScanning)

                HStack(spacing: 6) {
                    Text("Sensitivity")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Slider(value: $sensitivity, in: 0.20...0.85)
                        .disabled(scanner.isScanning)
                        .frame(width: 120)
                        .accessibilityLabel("Scan sensitivity")
                    SettingsStatusBadge(
                        title: "\(Int((sensitivity * 100).rounded()))%",
                        monospaced: true)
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
                        .progressViewStyle(.linear)
                    Text(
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
                Label {
                    Text(verbatim: error)
                        .font(.caption)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                }
                .foregroundStyle(.orange)
            } else if !scanner.isScanning, scanner.scannedCount > 0 {
                let totalCandidates = mainApp.status.vaultScannerCandidateCount
                Text(
                    totalCandidates == 0
                        ? String(localized: "Reviewed \(scanner.scannedCount.formatted()) files. No suggestions left to review.")
                        : String(localized: "Reviewed \(scanner.scannedCount.formatted()) files. Check each suggestion before moving it.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
        }
        .padding(16)
        .settingsCardSurface(cornerRadius: Theme.Radius.settingsCard)
    }

    @ViewBuilder
    private var reviewResultsSection: some View {
        let totalCandidates = mainApp.status.vaultScannerCandidateCount
        if totalCandidates > 0 || !scanner.candidates.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text("Review suggestions (\(totalCandidates.formatted()))")
                        .font(.headline)
                        .monospacedDigit()
                    if !selectedPaths.isEmpty {
                        SettingsStatusBadge(
                            title: String(localized: "\(selectedPaths.count.formatted()) selected"),
                            tint: .accentColor,
                            monospaced: true)
                    }
                    Spacer()
                    Button("Select Page (\(scanner.candidates.count.formatted()))") {
                        selectedPaths = Set(scanner.candidates.map(\.path))
                    }
                    .disabled(scanner.candidates.isEmpty)
                    Button("Clear Selection") { selectedPaths.removeAll() }
                        .disabled(selectedPaths.isEmpty)
                }
                .controlSize(.small)

                VaultPageControls(
                    first: mainApp.scannerOffset, next: mainApp.scannerNext,
                    count: mainApp.status.vaultScannerCandidateCount, show: mainApp.showScannerPage)
                if let progress = importStatus, !progress.isRunning, progress.moved < progress.total {
                    HStack(alignment: .top, spacing: Theme.Spacing.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                progress.remaining == 1
                                    ? String(localized: "Moved \(progress.moved.formatted()) of \(progress.total.formatted()). 1 unmoved item stayed below for review.")
                                    : String(localized: "Moved \(progress.moved.formatted()) of \(progress.total.formatted()). \(progress.remaining.formatted()) unmoved items stayed below for review.")
                            )
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            if let error = progress.error {
                                Text(verbatim: error)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.orange.opacity(surfaceStyle.isDark ? 0.12 : 0.08)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.orange.opacity(surfaceStyle.highContrast ? 0.65 : 0.28), lineWidth: surfaceStyle.hairlineWidth))
                }

                moveControls

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 12, alignment: .top)],
                    alignment: .leading,
                    spacing: 12
                ) {
                    ForEach(scanner.candidates) { candidate in
                        let failed = importStatus.map { !$0.isRunning && $0.failedPath == candidate.path } ?? false
                        ScanCandidateCard(
                            candidate: candidate,
                            selected: selectedPaths.contains(candidate.path),
                            failed: failed,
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

    private var moveControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Picker("Destination", selection: $destinationVault) {
                    Text("Hidden Vault").tag(PrivateVaultService.VaultKind.hidden)
                    Text("Private Vault").tag(PrivateVaultService.VaultKind.standard)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                Spacer()
                Button("Move Selected (\(selectedPaths.count.formatted()))…") {
                    reviewSelection()
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    scanner.isScanning || selectedPaths.isEmpty || vault.pendingRecoveryCode != nil
                        || vault.migrationProgress != nil)
            }
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus").foregroundStyle(.secondary)
                TextField("Folder name (optional)", text: $batchName)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: batchName) { _, _ in batchError = nil }
                Button("Use Today") {
                    batchName = Date.now.formatted(.dateTime.day().month(.wide))
                }
                .controlSize(.small)
            }
            if let batchError {
                Text(verbatim: batchError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text("Use a name like “27 December” to group these files. The same name adds to the existing folder. Each file keeps its own restore location.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .settingsCardSurface(cornerRadius: Theme.Radius.settingsCard)
    }

    private func reviewSelection() {
        guard let scanID = scanner.scanID, !scanner.isScanning, !moving else { return }
        let paths = scanner.candidates.map(\.path).filter(selectedPaths.contains)
        guard !paths.isEmpty else { return }
        do {
            let folder = try PrivateVaultService.normalizedBatchFolder(batchName)
            batchName = folder ?? ""
            reviewMove(VaultImportRequest(paths: paths, target: destinationVault, batchFolder: folder, scanID: scanID))
        } catch {
            batchError = error.localizedDescription
        }
    }

    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack {
                Text("Optional Local NSFW Models")
                    .font(.headline)
                Spacer()
                Button("Refresh") { mainApp.send(.refreshNSFWModels) }
                    .controlSize(.small)
            }
            Text("Smart Scanner uses local models. Choose EmbeddingGemma 2 if installed, or download a dedicated model. Suggestions can be wrong.")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ForEach(Array(NSFWModelID.allCases.enumerated()), id: \.element.id) { index, model in
                    if index > 0 { SettingsHairline() }
                    modelRow(model)
                }
            }

            if let error = models.lastError {
                Label {
                    Text(verbatim: error)
                        .font(.caption)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                }
                .foregroundStyle(.orange)
            }

            Text("Some models need a compatible Core ML conversion or the local ONNX helper before scanning.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .settingsCardSurface(cornerRadius: Theme.Radius.settingsCard)
    }

    private func modelRow(_ model: NSFWModelID) -> some View {
        let isInstalled = models.installed.contains(model)
        let isCoreML = models.coreMLReady.contains(model)
        let isONNX = models.onnxReady.contains(model)
        let isDownloading = models.downloading == model
        return HStack(spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: model.displayName)
                    .font(.subheadline.weight(.medium))
                Text(verbatim: model.summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if isDownloading {
                    ProgressView(value: models.progressFraction)
                        .progressViewStyle(.linear)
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
                let isReady = isCoreML || isONNX
                let labelText = isCoreML
                    ? String(localized: "Present (Core ML)")
                    : (isONNX ? String(localized: "Present (ONNX)") : String(localized: "Present · size only"))
                let helpText = isReady
                    ? String(localized: "Detected by file presence in Settings; not digest-verified.")
                    : String(localized: "Detected by file size on disk. Core ML conversion or ONNX helper is required before scanning.")
                SettingsStatusBadge(
                    title: labelText,
                    systemImage: isReady ? "checkmark.circle" : "doc.badge.gearshape",
                    tint: isReady ? .green : .secondary)
                    .help(helpText)
                Button("Remove", role: .destructive) { mainApp.send(.removeNSFWModel(model)) }
                    .controlSize(.small)
            } else {
                Button("Download") { mainApp.send(.downloadNSFWModel(model)) }
                    .controlSize(.small)
                    .disabled(models.downloading != nil)
            }
        }
        .padding(.vertical, 8)
    }

    private func engineLabel(_ engine: NSFWScanEngine) -> String {
        guard let modelID = engine.nsfwModelID else { return engine.displayName }
        if models.coreMLReady.contains(modelID) {
            return String(localized: "\(engine.displayName) (Core ML)")
        }
        if models.onnxReady.contains(modelID) {
            return String(localized: "\(engine.displayName) (Ready)")
        }
        if models.installed.contains(modelID) {
            return String(localized: "\(engine.displayName) (Needs Core ML)")
        }
        return String(localized: "\(engine.displayName) (Not downloaded)")
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Select Folder")
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if url.path != selectedFolderPath {
            selectedPaths.removeAll()
            mainApp.send(.clearVaultScanResults)
        }
        selectedFolderPath = url.path
    }
}

private struct ScanCandidateCard: View {
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
    let candidate: NSFWContentScanner.Candidate
    let selected: Bool
    let failed: Bool
    let blurred: Bool
    let onToggle: () -> Void

    @State private var thumbnail: NSImage?

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
        let borderColor: Color = failed ? .orange : (selected ? .accentColor : style.cardStroke)
        let borderWidth: CGFloat = (failed || selected) ? 1.5 : style.hairlineWidth
        let fillColor: Color = failed
            ? Color.orange.opacity(style.isDark ? 0.14 : 0.09)
            : (selected ? Color.accentColor.opacity(style.isDark ? 0.18 : 0.13) : style.cardFill)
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
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))

                HStack(spacing: 4) {
                    Text(verbatim: candidate.category)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.pink.opacity(0.85), in: Capsule())
                    if failed {
                        Text("Check")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.orange.opacity(0.92), in: Capsule())
                    }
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
                Text("\(Int((candidate.score * 100).rounded()))% match")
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
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(fillColor))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(borderColor, lineWidth: borderWidth))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(
            failed
                ? (selected
                    ? String(localized: "Needs attention, Selected")
                    : String(localized: "Needs attention, Not selected"))
                : (selected
                    ? String(localized: "Selected")
                    : String(localized: "Not selected"))
        )
        .accessibilityAction { onToggle() }
        .task(id: "\(candidate.path)|\(mainApp.status.vaultScannerCandidatesRevision)") {
            thumbnail = nil
            let revision = mainApp.status.vaultScannerCandidatesRevision
            guard let data = await mainApp.fetchScanCandidateThumbnail(
                path: candidate.path,
                isVideo: candidate.isVideo,
                timestampMS: candidate.timestampMS),
                !Task.isCancelled, mainApp.status.privateVault.isUnlocked,
                revision == mainApp.status.vaultScannerCandidatesRevision,
                mainApp.vaultScanCandidates.contains(candidate), candidate.isCurrent,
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
