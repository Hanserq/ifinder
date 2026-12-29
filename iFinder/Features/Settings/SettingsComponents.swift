import AppKit
import SwiftUI

// The few pieces more than one Settings pane or editor needs; everything else stays feature-owned.

/// Monochrome line-art icon for the Settings sidebar that blends directly into the black/milk ground.
struct SettingsSidebarIcon: View {
    let tab: SettingsTab
    var isSelected = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let isDark = scheme == .dark
        Image(systemName: tab.sidebarSystemImage)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 14.5, weight: isSelected ? .medium : .regular))
            .foregroundStyle(isDark ? Color.white.opacity(isSelected ? 1.0 : 0.86) : Color.primary.opacity(isSelected ? 1.0 : 0.78))
            .frame(width: Theme.Size.settingsRowIcon, height: Theme.Size.settingsRowIcon)
            .accessibilityHidden(true)
    }
}

struct SettingsTabIcon: View {
    let tab: SettingsTab
    var size = Theme.Size.settingsRowIcon
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let isDark = scheme == .dark
        let style = SettingsSurfaceStyle(
            isDark: isDark, highContrast: contrast == .increased, reduceTransparency: false)
        let cornerRadius = size * IconCache.appIconCornerRatio
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        IconTile(symbol: tab.systemImage, tint: tab.tint)
            .frame(width: size, height: size)
            .overlay {
                if contrast == .increased || isDark {
                    shape.strokeBorder(
                        style.hairlineColor.opacity(contrast == .increased ? 1.0 : 0.75),
                        lineWidth: style.hairlineWidth)
                }
            }
            .shadow(color: .black.opacity(style.iconShadowOpacity), radius: 1, y: 0.5)
    }
}

struct SettingsSymbolTile: View {
    enum Scale {
        /// An app icon's body size, so it matches the app icons in other lists.
        case row
        /// A feature switch's size, for a row that leads with a title and a subtitle.
        case feature
    }

    let symbol: String
    let tint: IconTint
    var scale = Scale.row
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let isDark = scheme == .dark
        let style = SettingsSurfaceStyle(
            isDark: isDark, highContrast: contrast == .increased, reduceTransparency: false)
        Group {
            switch scale {
            case .row:
                let side = SettingsListMetrics.iconSize * IconCache.appIconBody
                IconTile(symbol: symbol, tint: tint, extent: IconCache.appIconBody)
                    .frame(width: SettingsListMetrics.iconSize, height: SettingsListMetrics.iconSize)
                    .overlay {
                        if contrast == .increased {
                            RoundedRectangle(
                                cornerRadius: side * IconCache.appIconCornerRatio, style: .continuous)
                                .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth)
                                .frame(width: side, height: side)
                        }
                    }
            case .feature:
                let side = SettingsListMetrics.featureIconSize
                IconTile(symbol: symbol, tint: tint)
                    .frame(width: side, height: side)
                    .overlay {
                        if contrast == .increased || isDark {
                            RoundedRectangle(
                                cornerRadius: side * IconCache.appIconCornerRatio, style: .continuous)
                                .strokeBorder(
                                    style.hairlineColor.opacity(contrast == .increased ? 1.0 : 0.75),
                                    lineWidth: style.hairlineWidth)
                        }
                    }
            }
        }
        .shadow(color: .black.opacity(style.iconShadowOpacity), radius: 1, y: 0.5)
        .accessibilityHidden(true)
    }
}

struct SettingsInfoRow: View {
    let title: String
    let symbol: String
    let tint: IconTint
    let detail: String?

    var body: some View {
        LabeledContent {
            if let detail {
                Image(systemName: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .help(detail)
                    .accessibilityLabel(detail)
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                SettingsSymbolTile(symbol: symbol, tint: tint)
            }
        }
    }
}

struct SettingsFeatureToggleLabel: View {
    let anchor: SettingsAnchor
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource

    var body: some View {
        HStack(spacing: Theme.Spacing.lg) {
            SettingsTabIcon(tab: anchor.tab, size: SettingsListMetrics.featureIconSize)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                SettingsRowTitle(anchor, title)
                    .fontWeight(.semibold)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Not `LabeledContent`: its selectable text field eats the taps a `ShortcutRecorder` needs.
struct SettingsRow<Icon: View, Trailing: View>: View {
    let title: String
    var subtitle: String?
    var subtitleLineLimit = 1
    var alignment: VerticalAlignment = .center
    /// Set when a search result points at this row, so its title can carry the pulse.
    var anchor: SettingsAnchor?
    @ViewBuilder var icon: Icon
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: alignment, spacing: Theme.Spacing.lg) {
            icon
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Group {
                    if let anchor {
                        SettingsRowTitle(anchor, verbatim: title)
                    } else {
                        Text(title)
                    }
                }
                .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(subtitleLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                        .truncationMode(.middle)
                        .help(subtitle)
                }
            }
            Spacer(minLength: Theme.Spacing.lg)
            trailing
        }
    }
}

enum SettingsListMetrics {
    static let iconSize = (Theme.Size.settingsRowIcon / IconCache.appIconBody).rounded()
    static let featureIconSize = Theme.Size.settingsRowIcon * 1.5
}

extension SettingsRow where Icon == EmptyView {
    init(
        title: String, subtitle: String? = nil, subtitleLineLimit: Int = 1,
        alignment: VerticalAlignment = .center,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title: title, subtitle: subtitle, subtitleLineLimit: subtitleLineLimit,
            alignment: alignment, icon: { EmptyView() },
            trailing: trailing)
    }

    /// A fixed row a search result lands on, so its title is always iFinder's own text.
    init(
        title: LocalizedStringResource, subtitle: String? = nil, subtitleLineLimit: Int = 1,
        alignment: VerticalAlignment = .center, anchor: SettingsAnchor,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(
            title: title.resolved(), subtitle: subtitle,
            subtitleLineLimit: subtitleLineLimit, alignment: alignment, anchor: anchor,
            icon: { EmptyView() }, trailing: trailing)
    }
}

struct SettingsScopeRow: View {
    let scope: String
    let path: String
    let isMissing: Bool
    let onRemove: () -> Void

    private var isFolder: Bool { (path as NSString).pathExtension != "app" }

    var body: some View {
        LabeledContent {
            HStack(spacing: Theme.Spacing.sm) {
                if isMissing {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help("This location no longer exists.")
                }
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Remove \(scope)")
                .accessibilityLabel("Remove \(scope)")
            }
        } label: {
            HStack {
                Image(nsImage: IconCache.icon(forFile: path))
                    .resizable()
                    .renderingMode(.original)
                    .interpolation(.high)
                    .id(IconCache.style.generation)
                    .frame(
                        width: SettingsListMetrics.iconSize
                            - (isFolder ? Theme.Spacing.xxs + 1 : 0),
                        height: SettingsListMetrics.iconSize - (isFolder ? 1 : 0)
                    )
                    .frame(
                        width: SettingsListMetrics.iconSize,
                        height: SettingsListMetrics.iconSize
                    )
                    .accessibilityHidden(true)
                Text(scope)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isMissing ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
            }
        }
    }
}

extension View {
    func settingsOptionSegment(isSelected: Bool) -> some View {
        modifier(SettingsOptionSegmentModifier(isSelected: isSelected))
    }

    /// Cohesive grouped-form presentation matching the smoked obsidian / neutral milk window ground.
    func settingsFormChrome() -> some View {
        formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(SettingsDetailBackdrop())
    }

    /// Elevated standalone card / banner surface with calm sheen and crisp 0.5pt hairline border.
    func settingsCardSurface(cornerRadius: CGFloat = Theme.Radius.settingsCard) -> some View {
        modifier(SettingsCardSurfaceModifier(cornerRadius: cornerRadius))
    }

    /// Quiet, optically aligned header typography for grouped Settings sections.
    func settingsSectionHeader() -> some View {
        font(Theme.Typography.sectionHeader)
            .foregroundStyle(.secondary)
            .textCase(nil)
    }

    /// Dims as well as disables; `.disabled` alone leaves the title at full strength.
    func settingsEnabled(_ isEnabled: Bool) -> some View {
        disabled(!isEnabled).opacity(isEnabled ? 1 : 0.45)
    }

    func settingsEditorTextField() -> some View {
        modifier(SettingsEditorTextField())
    }

    func settingsEditorTextArea(height: CGFloat) -> some View {
        modifier(SettingsEditorTextArea(height: height))
    }

    /// `controlsOnGlass: false` draws the glass behind, so a control keeps its accent colour.
    func settingsEditorPanelSurface(controlsOnGlass: Bool = true) -> some View {
        modifier(SettingsEditorPanelSurface(controlsOnGlass: controlsOnGlass))
    }
}

/// Crisp 0.5pt inner hairline (1.0pt in high contrast) derived from `SettingsSurfaceStyle`.
struct SettingsHairline: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        Rectangle()
            .fill(style.hairlineColor)
            .frame(height: style.hairlineWidth)
            .accessibilityHidden(true)
    }
}

/// Lightweight status, permission, category, or monospaced prefix pill using smoked hairlines.
struct SettingsStatusBadge: View {
    let title: String
    var systemImage: String?
    var tint: Color = .secondary
    var monospaced = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.settingsPill, style: .continuous)
        HStack(spacing: Theme.Spacing.xs) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(monospaced ? .caption.monospaced().weight(.medium) : .caption.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.vertical, Theme.Spacing.xxs)
        .background(style.pillFill, in: shape)
        .overlay(shape.strokeBorder(style.pillStroke, lineWidth: style.hairlineWidth))
    }
}

/// Calm empty-state block for Settings lists and libraries with optical icon tile alignment.
struct SettingsEmptyState: View {
    let systemImage: String
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource?
    var tint: IconTint = .gray

    var body: some View {
        VStack(spacing: Theme.Spacing.md) {
            SettingsSymbolTile(symbol: systemImage, tint: tint, scale: .feature)
            VStack(spacing: Theme.Spacing.xs) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Theme.Spacing.xl)
        .padding(.horizontal, Theme.Spacing.lg)
    }
}

private struct SettingsOptionSegmentModifier: ViewModifier {
    let isSelected: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    func body(content: Content) -> some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.barControl, style: .continuous)
        content
            .frame(
                width: Theme.Size.settingsControlHeight,
                height: Theme.Size.settingsControlHeight
            )
            .contentShape(shape)
            .background {
                if isSelected {
                    shape.fill(style.controlFill)
                }
            }
            .overlay {
                if isSelected {
                    shape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth)
                }
            }
    }
}

private struct SettingsCardSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    func body(content: Content) -> some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background {
                if style.reduceTransparency {
                    shape.fill(Color(nsColor: .controlBackgroundColor))
                } else {
                    ZStack {
                        shape.fill(style.cardFill)
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(style.cardSheenTopOpacity),
                                    .clear,
                                    Color.black.opacity(style.cardSheenBottomOpacity)
                                ],
                                startPoint: .top, endPoint: .bottom))
                    }
                }
            }
            .overlay {
                shape.strokeBorder(style.cardRimGradient, lineWidth: style.cardStrokeWidth)
                    .allowsHitTesting(false)
            }
    }
}

struct SettingsEditorHeader: View {
    let title: LocalizedStringResource
    var subtitle: LocalizedStringResource?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text(title)
                .font(Theme.Typography.panelTitle)
            if let subtitle {
                Text(subtitle)
                    .font(Theme.Typography.rowTitle)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct SettingsEditorField<Content: View>: View {
    let title: LocalizedStringResource
    var labelFont: Font?
    @ViewBuilder var content: Content

    init(
        _ title: LocalizedStringResource, labelFont: Font? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.labelFont = labelFont
        self.content = content()
    }

    var body: some View {
        LabeledContent {
            content
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .trailing)
        } label: {
            Text(title).font(labelFont)
        }
    }
}

private struct SettingsEditorTextField: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    func body(content: Content) -> some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, Theme.Spacing.lg)
            .frame(height: Theme.Size.dialogButtonHeight)
            .background(style.controlFill, in: shape)
            .overlay(shape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
    }
}

private struct SettingsEditorTextArea: ViewModifier {
    let height: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    func body(content: Content) -> some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        content
            .scrollContentBackground(.hidden)
            .padding(Theme.Spacing.sm)
            .frame(height: height)
            .background(style.controlFill, in: shape)
            .overlay(shape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
    }
}

private struct SettingsEditorPanelSurface: ViewModifier {
    let controlsOnGlass: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    @ViewBuilder
    func body(content: Content) -> some View {
        let glass = LauncherGlassStyle(
            isDark: scheme == .dark,
            compact: false,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.panel, style: .continuous)
        // In front of the glass: a glass fill is hit-testable and would hide a handle behind it.
        let draggable = content.background(WindowDragBackground())
        if glass.reduceTransparency {
            draggable
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(LauncherPanelRim(shape: shape, compact: false))
        } else if controlsOnGlass {
            draggable
                .background {
                    shape.fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(glass.sheenTopOpacity),
                                .clear,
                                Color.black.opacity(glass.sheenBottomOpacity)
                            ],
                            startPoint: .top, endPoint: .bottom))
                        .allowsHitTesting(false)
                }
                .background(glass.tintColor.opacity(glass.tintOpacity), in: shape)
                .glassEffect(glass.usesClearGlass ? .clear : .regular, in: shape)
                .overlay(LauncherPanelRim(shape: shape, compact: false))
        } else {
            draggable
                .background {
                    ZStack {
                        Color.clear.glassEffect(glass.usesClearGlass ? .clear : .regular, in: shape)
                        shape.fill(glass.tintColor.opacity(glass.tintOpacity))
                        shape.fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(glass.sheenTopOpacity),
                                    .clear,
                                    Color.black.opacity(glass.sheenBottomOpacity)
                                ],
                                startPoint: .top, endPoint: .bottom))
                    }
                    .clipShape(shape)
                }
                .overlay(LauncherPanelRim(shape: shape, compact: false))
        }
    }
}

struct FeatureSwitchSection: View {
    let anchor: SettingsAnchor
    let enableTitle: LocalizedStringResource
    var enableSubtitle: LocalizedStringResource?
    @Binding var isEnabled: Bool
    @Binding var showsInLauncher: Bool
    var launcherTitle: SettingsRowTitle?
    var showsIcon = false
    var showsHeader = true

    var body: some View {
        if showsHeader {
            section
        } else {
            section.settingsAnchor(anchor)
        }
    }

    private var section: some View {
        Section {
            Toggle(isOn: $isEnabled) {
                if showsIcon, let enableSubtitle {
                    SettingsFeatureToggleLabel(
                        anchor: anchor, title: enableTitle, subtitle: enableSubtitle)
                } else {
                    SettingsRowTitle(anchor, enableTitle)
                    if let enableSubtitle { Text(enableSubtitle) }
                }
            }
            Toggle(isOn: $showsInLauncher) {
                if let launcherTitle { launcherTitle } else { Text("Show in launcher") }
            }
            .settingsEnabled(isEnabled)
        } header: {
            if showsHeader {
                SettingsSectionHeader(anchor)
                    .settingsSectionHeader()
            }
        }
    }
}

/// The filter row above a long list, shaped like a search field rather than a form text field.
struct SettingsFilterField: View {
    let prompt: LocalizedStringResource
    @Binding var query: String
    /// The plain field has no bezel: without this only the glyphs are a target.
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            // `prompt:` + `labelsHidden`, or the form makes the placeholder a left-column heading.
            TextField("", text: $query, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .labelsHidden()
                .focused($focused)
                .pointerStyle(.horizontalText)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .contentShape(.rect)
        .onTapGesture { focused = true }
    }
}
