import SwiftUI

/// Pure optical parameters shared by the compact bar, expanded launcher, and Settings preview.
struct LauncherGlassStyle: Equatable, Sendable {
    static let depthKey = "launcherGlassDepth"
    static let defaultDepth = 0.45

    let isDark: Bool
    let compact: Bool
    let highContrast: Bool
    let reduceTransparency: Bool
    let depth: Double

    var clampedDepth: Double { min(1, max(0, depth)) }

    var usesClearGlass: Bool {
        guard !reduceTransparency, !highContrast else { return false }
        // Clear glass leaves underlying type legible. Reserve it for explicitly low-tint compact bars.
        return compact && clampedDepth < 0.20
    }

    /// Deep cool obsidian in dark mode; neutral milk in light mode.
    var tintColor: Color {
        isDark
            ? Color(red: 0.012, green: 0.015, blue: 0.024)
            : Color.white
    }

    var tintOpacity: Double {
        if reduceTransparency { return 1 }
        if highContrast { return isDark ? 0.88 : 0.86 }
        let f = clampedDepth
        if isDark {
            return compact ? (0.24 + 0.52 * f) : (0.34 + 0.48 * f)
        }
        return compact ? (0.20 + 0.44 * f) : (0.34 + 0.42 * f)
    }

    var sheenTopOpacity: Double {
        if reduceTransparency { return 0 }
        return isDark ? 0.055 : 0.16
    }

    var sheenBottomOpacity: Double {
        if reduceTransparency { return 0 }
        return isDark ? 0.095 : 0.025
    }

    var rimTopOpacity: Double {
        if highContrast { return isDark ? 0.52 : 0.36 }
        return isDark ? 0.30 : 0.65
    }

    var rimMidOpacity: Double {
        if highContrast { return isDark ? 0.24 : 0.18 }
        return isDark ? 0.055 : 0.22
    }

    var rimBottomOpacity: Double {
        if highContrast { return isDark ? 0.32 : 0.24 }
        return isDark ? 0.10 : 0.16
    }

    var rimLineWidth: CGFloat { highContrast ? 1.0 : 0.75 }

    var rimGradient: LinearGradient {
        LinearGradient(
            stops: [
                .init(color: rimColor.opacity(rimTopOpacity), location: 0),
                .init(color: rimColor.opacity(rimMidOpacity), location: 0.35),
                .init(color: rimColor.opacity(rimBottomOpacity), location: 1)
            ],
            startPoint: .top, endPoint: .bottom)
    }

    private var rimColor: Color {
        isDark || !highContrast ? .white : .black
    }

    /// Subtle inner hairline for preview stages, media tiles, and controls inside smoked glass.
    static func innerHairline(isDark: Bool) -> Color {
        isDark ? .white.opacity(0.11) : .black.opacity(0.10)
    }
}

/// Top-lit specular rim shared by compact and expanded floating surfaces.
struct LauncherPanelRim<S: InsettableShape>: View {
    let shape: S
    let compact: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    var body: some View {
        let style = LauncherGlassStyle(
            isDark: scheme == .dark,
            compact: compact,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        shape
            .strokeBorder(style.rimGradient, lineWidth: style.rimLineWidth)
            .allowsHitTesting(false)
    }
}

/// Keep glass at the outer silhouette. Results and selection stay on one readable smoked surface.
struct LauncherGlass: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
    let compact: Bool

    var body: some View {
        let style = LauncherGlassStyle(
            isDark: scheme == .dark,
            compact: compact,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        if style.reduceTransparency {
            Color(nsColor: .windowBackgroundColor)
        } else {
            Color.clear
                .glassEffect(style.usesClearGlass ? .clear : .regular, in: Rectangle())
                .overlay(style.tintColor.opacity(style.tintOpacity))
                .overlay {
                    LinearGradient(
                        colors: [
                            Color.white.opacity(style.sheenTopOpacity),
                            .clear,
                            Color.black.opacity(style.sheenBottomOpacity)
                        ],
                        startPoint: .top, endPoint: .bottom)
                }
        }
    }
}

struct LauncherGlassControls: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    var body: some View {
        let style = LauncherGlassStyle(
            isDark: scheme == .dark,
            compact: false,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        LabeledContent {
            HStack(spacing: Theme.Spacing.md) {
                LauncherGlassSwatch(style: style)
                HStack(spacing: Theme.Spacing.xs) {
                    Image(systemName: "circle.dotted")
                    Slider(value: $depth, in: 0...1).frame(width: 132)
                        .accessibilityLabel("Launcher glass tint")
                    Image(systemName: "circle.fill")
                }
                .foregroundStyle(.secondary)
                .disabled(reduceTransparency)
                Button("Reset") { depth = LauncherGlassStyle.defaultDepth }
                    .disabled(abs(depth - LauncherGlassStyle.defaultDepth) < 0.001)
            }
        } label: {
            Text("Launcher glass")
            Text(reduceTransparency ? "Reduce Transparency is on in macOS." :
                "Adjust the smoked tint over your desktop. Applies to both compact and expanded modes.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Live compact swatch so users see the tint curve without dismissing Settings.
private struct LauncherGlassSwatch: View {
    let style: LauncherGlassStyle

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.14, green: 0.56, blue: 0.84),
                    Color(red: 0.54, green: 0.28, blue: 0.78),
                    Color(red: 0.92, green: 0.54, blue: 0.28)
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            if style.reduceTransparency {
                Color(nsColor: .windowBackgroundColor)
            } else {
                style.tintColor.opacity(style.tintOpacity)
                LinearGradient(
                    colors: [Color.white.opacity(style.sheenTopOpacity), .clear, Color.black.opacity(style.sheenBottomOpacity)],
                    startPoint: .top, endPoint: .bottom)
            }
            Circle()
                .fill(style.isDark ? Color.white.opacity(0.85) : Color.black.opacity(0.75))
                .frame(width: 5, height: 5)
                .offset(x: -11)
            Capsule()
                .fill(style.isDark ? Color.white.opacity(0.60) : Color.black.opacity(0.50))
                .frame(width: 16, height: 3)
                .offset(x: 4)
        }
        .frame(width: 44, height: 22)
        .clipShape(shape)
        .overlay(shape.strokeBorder(style.rimGradient, lineWidth: 0.75))
        .accessibilityHidden(true)
    }
}

/// Pure optical tokens for iFinder Settings, derived from `LauncherGlassStyle` so the Settings
/// window matches the launcher's smoked obsidian dark / neutral milk light look while staying calm
/// and legible for dense reading.
struct SettingsSurfaceStyle: Equatable, Sendable {
    let isDark: Bool
    let highContrast: Bool
    let reduceTransparency: Bool
    let depth: Double

    init(
        isDark: Bool,
        highContrast: Bool,
        reduceTransparency: Bool,
        depth: Double = LauncherGlassStyle.defaultDepth
    ) {
        self.isDark = isDark
        self.highContrast = highContrast
        self.reduceTransparency = reduceTransparency
        self.depth = depth
    }

    var launcherStyle: LauncherGlassStyle {
        LauncherGlassStyle(
            isDark: isDark,
            compact: false,
            highContrast: highContrast,
            reduceTransparency: reduceTransparency,
            depth: depth)
    }

    var clampedDepth: Double { launcherStyle.clampedDepth }

    /// Translucent smoked sidebar backing is used only when OS transparency and contrast allow it.
    var usesTranslucentSidebar: Bool { !reduceTransparency && !highContrast }

    var tintColor: Color { launcherStyle.tintColor }

    /// Calm obsidian canvas in dark mode; soft neutral milk ground in light mode.
    var detailBackgroundColor: Color {
        if reduceTransparency {
            return isDark
                ? Color(red: 0.095, green: 0.100, blue: 0.118)
                : Color(red: 0.945, green: 0.949, blue: 0.961)
        }
        return isDark
            ? Color(red: 0.055, green: 0.060, blue: 0.075)
            : Color(red: 0.953, green: 0.957, blue: 0.969)
    }

    /// Sidebar tint opacity matched to the smoked obsidian launcher palette.
    var sidebarTintOpacity: Double {
        if reduceTransparency { return 1 }
        if highContrast { return isDark ? 0.94 : 0.95 }
        let f = clampedDepth
        return isDark ? (0.52 + 0.28 * f) : (0.50 + 0.26 * f)
    }

    var sidebarTintColor: Color {
        isDark ? launcherStyle.tintColor : Color.white
    }

    var sidebarSelectionFill: Color {
        if highContrast {
            return isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.14)
        }
        return isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
    }

    var sidebarSelectionStroke: Color {
        if highContrast {
            return isDark ? Color.white.opacity(0.45) : Color.black.opacity(0.32)
        }
        return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.09)
    }

    /// Elevated grouped surface: restrained lift on dark obsidian, crisp milk card in light mode.
    var cardFill: Color {
        if reduceTransparency {
            return isDark
                ? Color(red: 0.133, green: 0.141, blue: 0.165)
                : Color.white
        }
        if highContrast {
            return isDark ? Color.white.opacity(0.11) : Color.white
        }
        return isDark ? Color.white.opacity(0.055) : Color.white.opacity(0.90)
    }

    var cardStroke: Color {
        if highContrast {
            return isDark ? Color.white.opacity(0.32) : Color.black.opacity(0.26)
        }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    var controlFill: Color {
        if reduceTransparency {
            return isDark
                ? Color(red: 0.165, green: 0.173, blue: 0.200)
                : Color(red: 0.915, green: 0.920, blue: 0.935)
        }
        if highContrast {
            return isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.11)
        }
        return isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.065)
    }

    var hairlineColor: Color {
        if highContrast {
            return isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.24)
        }
        return LauncherGlassStyle.innerHairline(isDark: isDark)
    }

    var hairlineWidth: CGFloat { highContrast ? 1.0 : Theme.Size.settingsHairline }
    var cardStrokeWidth: CGFloat { highContrast ? 1.0 : Theme.Size.settingsHairline }

    var cardSheenTopOpacity: Double {
        if reduceTransparency { return 0 }
        return isDark ? 0.045 : 0.25
    }

    var cardSheenBottomOpacity: Double {
        if reduceTransparency { return 0 }
        return isDark ? 0.040 : 0.020
    }

    var cardRimGradient: LinearGradient {
        let ink: Color = isDark ? .white : .black
        let top = highContrast ? (isDark ? 0.36 : 0.26) : (isDark ? 0.16 : 0.09)
        let mid = highContrast ? (isDark ? 0.24 : 0.18) : (isDark ? 0.075 : 0.065)
        let bottom = highContrast ? (isDark ? 0.28 : 0.22) : (isDark ? 0.09 : 0.075)
        return LinearGradient(
            stops: [
                .init(color: ink.opacity(top), location: 0),
                .init(color: ink.opacity(mid), location: 0.45),
                .init(color: ink.opacity(bottom), location: 1)
            ],
            startPoint: .top, endPoint: .bottom)
    }

    var pillFill: Color {
        if highContrast {
            return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.08)
        }
        return isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.055)
    }

    var pillStroke: Color {
        if highContrast {
            return isDark ? Color.white.opacity(0.30) : Color.black.opacity(0.24)
        }
        return isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
    }

    var separatorColor: Color {
        if highContrast {
            return isDark ? Color.white.opacity(0.30) : Color.black.opacity(0.26)
        }
        return isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.09)
    }

    var iconShadowOpacity: Double { isDark ? 0.32 : 0.12 }

    /// Smoked obsidian / neutral milk window backing for `NSWindow.backgroundColor`.
    static let windowBackgroundNSColor = NSColor(name: nil) { appearance in
        if appearance.isDark {
            return NSColor(srgbRed: 0.055, green: 0.060, blue: 0.075, alpha: 1)
        }
        return NSColor(srgbRed: 0.953, green: 0.957, blue: 0.969, alpha: 1)
    }
}

/// Resolves the live `SettingsSurfaceStyle` from the current SwiftUI environment.
extension View {
    func settingsSurfaceStyle(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast,
        reduceTransparency: Bool,
        depth: Double
    ) -> SettingsSurfaceStyle {
        SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
    }
}

/// Calm obsidian / neutral milk window canvas placed behind Settings detail `Form`s.
struct SettingsDetailBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        ZStack {
            style.detailBackgroundColor
            if !style.reduceTransparency {
                LinearGradient(
                    colors: [
                        Color.white.opacity(style.isDark ? 0.025 : 0.14),
                        .clear,
                        Color.black.opacity(style.isDark ? 0.06 : 0.015)
                    ],
                    startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

/// Translucent smoked obsidian / milk backing behind the Settings sidebar list.
struct SettingsSidebarBackdrop: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        ZStack {
            if style.reduceTransparency {
                Color(nsColor: .windowBackgroundColor)
            } else {
                if style.usesTranslucentSidebar {
                    Rectangle().fill(.ultraThinMaterial)
                }
                style.sidebarTintColor.opacity(style.sidebarTintOpacity)
                LinearGradient(
                    colors: [
                        Color.white.opacity(style.isDark ? 0.035 : 0.16),
                        .clear,
                        Color.black.opacity(style.isDark ? 0.06 : 0.02)
                    ],
                    startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}
