import AppKit
import QuartzCore

/// Presents a full-screen region selection overlay across all connected displays,
/// then hides every panel before capturing the selected rectangle for OCR.
@MainActor
final class ScreenOCROverlayController {
    private final class OverlayState {
        var mode: OCRMode = .auto
        var sendToTranslate = false
        var screenFrames: [NSRect] = []
        var dragStartGlobal: NSPoint?
        var dragCurrentGlobal: NSPoint?
        var pillScreenFrame: NSRect?

        var selectionRectGlobal: NSRect? {
            guard let start = dragStartGlobal, let current = dragCurrentGlobal else { return nil }
            let rect = NSRect(
                x: min(start.x, current.x),
                y: min(start.y, current.y),
                width: abs(current.x - start.x),
                height: abs(current.y - start.y))
            return rect
        }
    }

    private final class OverlayPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private final class OverlayView: NSView {
        private let screenFrame: NSRect
        private let visibleFrame: NSRect
        private unowned let state: OverlayState
        private let onDragChanged: @MainActor () -> Void
        private let onCommit: @MainActor (NSRect) -> Void
        private let onCancel: @MainActor () -> Void
        private let onCycleMode: @MainActor () -> Void
        private let onToggleTranslate: @MainActor () -> Void

        init(
            screenFrame: NSRect,
            visibleFrame: NSRect,
            state: OverlayState,
            onDragChanged: @escaping @MainActor () -> Void,
            onCommit: @escaping @MainActor (NSRect) -> Void,
            onCancel: @escaping @MainActor () -> Void,
            onCycleMode: @escaping @MainActor () -> Void,
            onToggleTranslate: @escaping @MainActor () -> Void
        ) {
            self.screenFrame = screenFrame
            self.visibleFrame = visibleFrame
            self.state = state
            self.onDragChanged = onDragChanged
            self.onCommit = onCommit
            self.onCancel = onCancel
            self.onCycleMode = onCycleMode
            self.onToggleTranslate = onToggleTranslate
            super.init(frame: NSRect(origin: .zero, size: screenFrame.size))
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .crosshair)
        }

        override func mouseDown(with event: NSEvent) {
            guard let point = globalPoint(from: event) else { return }
            state.dragStartGlobal = point
            state.dragCurrentGlobal = point
            onDragChanged()
        }

        override func mouseDragged(with event: NSEvent) {
            guard state.dragStartGlobal != nil, let point = globalPoint(from: event) else { return }
            state.dragCurrentGlobal = point
            onDragChanged()
        }

        override func mouseUp(with event: NSEvent) {
            guard state.dragStartGlobal != nil else { return }
            if let point = globalPoint(from: event) {
                state.dragCurrentGlobal = point
            }
            let rect = state.selectionRectGlobal ?? .zero
            state.dragStartGlobal = nil
            state.dragCurrentGlobal = nil
            onCommit(rect)
        }

        override func rightMouseDown(with event: NSEvent) {
            onCancel()
        }

        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { // Esc
                onCancel()
                return
            }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            if modifiers.isEmpty {
                let key = event.charactersIgnoringModifiers?.lowercased()
                if key == "c" {
                    onCycleMode()
                    return
                }
                if key == "t" {
                    onToggleTranslate()
                    return
                }
            }
            super.keyDown(with: event)
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.clear.setFill()
            bounds.fill()

            let localSelection = state.selectionRectGlobal.flatMap { rect -> NSRect? in
                let intersection = rect.intersection(screenFrame)
                guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
                    return nil
                }
                return NSRect(
                    x: intersection.minX - screenFrame.minX,
                    y: intersection.minY - screenFrame.minY,
                    width: intersection.width,
                    height: intersection.height)
            }

            // Dim scrim with crisp transparent cutout when dragging.
            let scrimPath = NSBezierPath(rect: bounds)
            if let cutout = localSelection {
                scrimPath.appendRect(cutout)
                scrimPath.windingRule = .evenOdd
            }
            NSColor.black.withAlphaComponent(0.32).setFill()
            scrimPath.fill()

            if let cutout = localSelection, let fullGlobal = state.selectionRectGlobal {
                drawSelectionBorder(cutout)
                // Draw dimensions badge on the screen containing the selection's bottom-right corner
                // (or top-right edge if bottom-right lies outside all screens).
                let anchor = NSPoint(x: max(fullGlobal.minX, fullGlobal.maxX - 1), y: fullGlobal.minY)
                let isAnchorScreen = screenFrame.contains(anchor)
                let fallbackScreen = !state.screenFrames.contains { $0.contains(anchor) }
                if isAnchorScreen || (fallbackScreen && screenFrame == state.pillScreenFrame) {
                    let singleScreen = state.screenFrames.contains { $0.contains(fullGlobal) }
                    if singleScreen {
                        let scale = window?.backingScaleFactor ?? 1
                        drawDimensionsBadge(
                            for: cutout,
                            width: Int((fullGlobal.width * scale).rounded()),
                            height: Int((fullGlobal.height * scale).rounded()),
                            unit: "px")
                    } else {
                        drawDimensionsBadge(
                            for: cutout,
                            width: Int(fullGlobal.width.rounded()),
                            height: Int(fullGlobal.height.rounded()),
                            unit: "pt")
                    }
                }
            }

            if state.pillScreenFrame == screenFrame {
                drawInstructionPill()
            }
        }

        private func drawSelectionBorder(_ rect: NSRect) {
            let outerPath = NSBezierPath(rect: rect.insetBy(dx: -0.5, dy: -0.5))
            outerPath.lineWidth = 1
            NSColor.black.withAlphaComponent(0.4).setStroke()
            outerPath.stroke()

            let borderPath = NSBezierPath(rect: rect)
            borderPath.lineWidth = 1.5
            NSColor.white.withAlphaComponent(0.95).setStroke()
            borderPath.stroke()

            let arm = min(12, rect.width * 0.35, rect.height * 0.35)
            guard arm >= 4 else { return }
            let corners = NSBezierPath()
            corners.lineWidth = 2.5
            corners.lineCapStyle = .square
            // Bottom-left
            corners.move(to: NSPoint(x: rect.minX, y: rect.minY + arm))
            corners.line(to: NSPoint(x: rect.minX, y: rect.minY))
            corners.line(to: NSPoint(x: rect.minX + arm, y: rect.minY))
            // Bottom-right
            corners.move(to: NSPoint(x: rect.maxX - arm, y: rect.minY))
            corners.line(to: NSPoint(x: rect.maxX, y: rect.minY))
            corners.line(to: NSPoint(x: rect.maxX, y: rect.minY + arm))
            // Top-left
            corners.move(to: NSPoint(x: rect.minX, y: rect.maxY - arm))
            corners.line(to: NSPoint(x: rect.minX, y: rect.maxY))
            corners.line(to: NSPoint(x: rect.minX + arm, y: rect.maxY))
            // Top-right
            corners.move(to: NSPoint(x: rect.maxX - arm, y: rect.maxY))
            corners.line(to: NSPoint(x: rect.maxX, y: rect.maxY))
            corners.line(to: NSPoint(x: rect.maxX, y: rect.maxY - arm))
            NSColor.white.setStroke()
            corners.stroke()
        }

        private func drawDimensionsBadge(for rect: NSRect, width: Int, height: Int, unit: String) {
            let text = "\(width) × \(height) \(unit)"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.white
            ]
            let size = (text as NSString).size(withAttributes: attributes)
            let padX: CGFloat = 8
            let padY: CGFloat = 4
            let badgeSize = NSSize(width: size.width + padX * 2, height: size.height + padY * 2)
            let gap: CGFloat = 8

            var originX = rect.maxX - badgeSize.width
            var originY = rect.minY - badgeSize.height - gap
            if originY < 8 {
                originY = rect.maxY + gap
            }
            if originY + badgeSize.height > bounds.maxY - 8 {
                originY = max(8, rect.minY + 8)
            }
            originX = min(max(8, originX), bounds.maxX - badgeSize.width - 8)

            let badgeRect = NSRect(origin: NSPoint(x: originX, y: originY), size: badgeSize)
            let path = NSBezierPath(roundedRect: badgeRect, xRadius: 6, yRadius: 6)
            NSColor.black.withAlphaComponent(0.78).setFill()
            path.fill()
            path.lineWidth = 0.75
            NSColor.white.withAlphaComponent(0.22).setStroke()
            path.stroke()

            let textOrigin = NSPoint(x: badgeRect.minX + padX, y: badgeRect.minY + padY)
            (text as NSString).draw(at: textOrigin, withAttributes: attributes)
        }

        private func drawInstructionPill() {
            let baseFont = NSFont.systemFont(ofSize: 13, weight: .medium)
            let boldFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
            let muted = NSColor.white.withAlphaComponent(0.72)
            let bright = NSColor.white
            let modeColor: NSColor
            switch state.mode {
            case .auto: modeColor = NSColor.systemCyan
            case .code: modeColor = NSColor.systemOrange
            case .prose: modeColor = NSColor.systemGreen
            }

            let attributed = NSMutableAttributedString(
                string: "Drag to capture text  ·  ",
                attributes: [.font: baseFont, .foregroundColor: bright])
            attributed.append(
                NSAttributedString(
                    string: "C",
                    attributes: [.font: boldFont, .foregroundColor: bright]))
            attributed.append(
                NSAttributedString(
                    string: ": ",
                    attributes: [.font: baseFont, .foregroundColor: muted]))
            attributed.append(
                NSAttributedString(
                    string: state.mode.label,
                    attributes: [.font: boldFont, .foregroundColor: modeColor]))
            attributed.append(
                NSAttributedString(
                    string: "  ·  ",
                    attributes: [.font: baseFont, .foregroundColor: muted]))
            attributed.append(
                NSAttributedString(
                    string: "T: Translate",
                    attributes: [
                        .font: state.sendToTranslate ? boldFont : baseFont,
                        .foregroundColor: state.sendToTranslate ? NSColor.systemBlue : muted
                    ]))
            attributed.append(
                NSAttributedString(
                    string: "  ·  Esc: Cancel",
                    attributes: [.font: baseFont, .foregroundColor: muted]))

            let textSize = attributed.size()
            let padX: CGFloat = 16
            let padY: CGFloat = 9
            let pillSize = NSSize(width: textSize.width + padX * 2, height: textSize.height + padY * 2)

            let localVisibleMaxY = visibleFrame.maxY - screenFrame.minY
            let pillRect = NSRect(
                x: (bounds.width - pillSize.width) * 0.5,
                y: min(localVisibleMaxY - pillSize.height - 20, bounds.maxY - pillSize.height - 24),
                width: pillSize.width,
                height: pillSize.height)

            let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: pillSize.height * 0.5, yRadius: pillSize.height * 0.5)
            NSColor.black.withAlphaComponent(0.78).setFill()
            pillPath.fill()
            pillPath.lineWidth = 1
            NSColor.white.withAlphaComponent(0.2).setStroke()
            pillPath.stroke()

            attributed.draw(at: NSPoint(x: pillRect.minX + padX, y: pillRect.minY + padY))
        }

        private func globalPoint(from event: NSEvent) -> NSPoint? {
            guard let window else { return nil }
            return window.convertPoint(toScreen: event.locationInWindow)
        }
    }

    private let service: ScreenOCRService
    private let onComplete: (@MainActor (Result<OCRResult, ScreenOCRError>) -> Void)?
    private let onSendToTranslate: @MainActor (String) -> Void

    private let state = OverlayState()
    private var panels: [OverlayPanel] = []
    private var overlayViews: [OverlayView] = []
    private var keyMonitor: Any?
    private var previousApp: NSRunningApplication?
    private var didPushCursor = false
    private var captureTask: Task<Void, Never>?

    private(set) var isPresenting = false
    private(set) var isCapturing = false

    init(
        service: ScreenOCRService,
        onComplete: (@MainActor (Result<OCRResult, ScreenOCRError>) -> Void)? = nil,
        onSendToTranslate: (@MainActor (String) -> Void)? = nil
    ) {
        self.service = service
        self.onComplete = onComplete
        self.onSendToTranslate = onSendToTranslate ?? Self.openTranslateInLauncher
    }

    private static func openTranslateInLauncher(text: String) {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return }
        let preferred = Locale.preferredLanguages.first
            .flatMap { Locale.Language(identifier: $0).languageCode?.identifier.lowercased() }
        let target = preferred.flatMap { OfflineTranslateService.resolveLanguageCode($0) } ?? "en"
        let trimmed = truncateUTF8(singleLine, maxBytes: OfflineTranslateService.maxInputBytes)
        AppCore.shared.paletteCoordinator.showPalette(
            mode: .launcher, restoreAnyMode: false, seeding: "tr \(target) \(trimmed)")
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var bytes = 0
        var end = text.startIndex
        for character in text {
            let count = String(character).utf8.count
            guard bytes + count <= maxBytes else { break }
            bytes += count
            end = text.index(after: end)
        }
        return String(text[..<end])
    }

    func beginCapture(
        initialMode: OCRMode = .auto,
        previousApp explicitPreviousApp: NSRunningApplication? = nil
    ) {
        guard !isPresenting, !isCapturing else { return }

        if !service.hasPermission {
            guard service.requestPermissionIfNeeded() else {
                service.reportPermissionMissing(prompted: true)
                return
            }
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        let candidateApp = explicitPreviousApp ?? NSWorkspace.shared.frontmostApplication
        previousApp = candidateApp?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : candidateApp

        state.mode = initialMode
        state.sendToTranslate = false
        state.screenFrames = screens.map(\.frame)
        state.dragStartGlobal = nil
        state.dragCurrentGlobal = nil
        let targetScreen = NSScreen.underCursor ?? NSScreen.primary ?? screens[0]
        state.pillScreenFrame = targetScreen.frame

        isPresenting = true
        NSCursor.crosshair.push()
        didPushCursor = true

        var keyPanel: OverlayPanel?
        for screen in screens {
            let panel = OverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none

            let view = OverlayView(
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame,
                state: state,
                onDragChanged: { [weak self] in self?.redrawAll() },
                onCommit: { [weak self] rect in self?.commitSelection(rect) },
                onCancel: { [weak self] in self?.cancel() },
                onCycleMode: { [weak self] in self?.cycleMode() },
                onToggleTranslate: { [weak self] in self?.toggleTranslate() })
            panel.contentView = view
            panel.setFrame(screen.frame, display: true)
            panel.orderFrontRegardless()

            panels.append(panel)
            overlayViews.append(view)
            if screen == targetScreen {
                keyPanel = panel
            }
        }

        if let keyPanel {
            keyPanel.makeKeyAndOrderFront(nil)
            if let contentView = keyPanel.contentView {
                keyPanel.makeFirstResponder(contentView)
            }
        }
        NSApp.activate()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection([.command, .control, .option])
            let keyChar = event.charactersIgnoringModifiers?.lowercased()
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.isPresenting else { return false }
                if keyCode == 53 { // Esc
                    self.cancel()
                    return true
                }
                if modifiers.isEmpty, keyChar == "c" {
                    self.cycleMode()
                    return true
                }
                if modifiers.isEmpty, keyChar == "t" {
                    self.toggleTranslate()
                    return true
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    func cancel() {
        captureTask?.cancel()
        captureTask = nil
        let appToRestore = previousApp
        let wasPresenting = isPresenting
        teardownOverlays()
        previousApp = nil
        isCapturing = false
        if wasPresenting {
            appToRestore?.activate()
        }
    }

    // MARK: - Private Flow

    private func cycleMode() {
        state.mode = state.mode.next
        redrawAll()
    }

    private func toggleTranslate() {
        state.sendToTranslate.toggle()
        redrawAll()
    }

    private func redrawAll() {
        for view in overlayViews {
            view.needsDisplay = true
        }
    }

    private func commitSelection(_ appKitRect: NSRect) {
        let mode = state.mode
        let shouldTranslate = state.sendToTranslate
        let appToRestore = previousApp
        let standardized = appKitRect.standardized

        // Always remove all overlay panels before capturing or returning control.
        teardownOverlays()
        previousApp = nil

        guard standardized.width >= ScreenOCRService.minimumRegionSize,
            standardized.height >= ScreenOCRService.minimumRegionSize
        else {
            appToRestore?.activate()
            return
        }

        let cgRect = ScreenOCRService.cgRectFromAppKit(standardized)
        isCapturing = true
        captureTask = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.isCapturing = false
                    self?.captureTask = nil
                }
            }
            guard let self else { return }
            let result = await self.service.captureAndRecognize(
                rect: cgRect, mode: mode, excludeOwnWindows: true)
            guard !Task.isCancelled else { return }
            if shouldTranslate, case .success(let ocr) = result {
                self.onSendToTranslate(ocr.text)
            } else {
                appToRestore?.activate()
            }
            self.onComplete?(result)
        }
    }

    private func teardownOverlays() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if didPushCursor {
            NSCursor.pop()
            didPushCursor = false
        }
        for panel in panels {
            panel.alphaValue = 0
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        overlayViews.removeAll()
        state.sendToTranslate = false
        state.screenFrames = []
        state.dragStartGlobal = nil
        state.dragCurrentGlobal = nil
        state.pillScreenFrame = nil
        isPresenting = false
        CATransaction.flush()
    }
}
