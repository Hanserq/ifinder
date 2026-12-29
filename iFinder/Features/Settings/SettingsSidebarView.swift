import SwiftUI

struct SettingsSidebarView: View {
    @Environment(SettingsNavigationState.self) private var navigation
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    let isCollapsed: Bool
    let onExpand: () -> Void

    @State private var query = ""
    @State private var highlighted: SettingsSearchEntry.ID?
    @FocusState private var searchFocused: Bool

    private var style: SettingsSurfaceStyle {
        SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
    }

    private var results: [SettingsSearchEntry] { SettingsSearchCatalog.results(for: query) }
    private var orderedTabs: [SettingsTab] { SettingsSection.allCases.flatMap(\.tabs) }

    var body: some View {
        VStack(spacing: 0) {
            if isCollapsed {
                collapsedRail
            } else {
                searchBar
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
                if query.isEmpty {
                    expandedBrowse
                } else {
                    found
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(SettingsSidebarBackdrop())
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(style.hairlineColor)
                .frame(width: style.hairlineWidth)
                .ignoresSafeArea()
        }
        .onExitCommand { query = "" }
        .onChange(of: query) { _, newValue in
            if newValue.isEmpty { highlighted = nil }
        }
        .onChange(of: isCollapsed) { _, collapsed in
            if collapsed {
                searchFocused = false
                query = ""
                highlighted = nil
            }
        }
        .focusable(false)
        .onKeyPress(.upArrow) {
            stepSelection(by: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            stepSelection(by: 1)
            return .handled
        }
        .background(focusShortcut)
    }

    private var searchBar: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.secondary)
            TextField("", text: $query, prompt: Text("Search"))
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($searchFocused)
                .labelsHidden()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(style.controlFill, in: shape)
        .overlay(shape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
        .contentShape(shape)
        .onTapGesture { searchFocused = true }
    }

    private var expandedBrowse: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(SettingsSection.allCases.enumerated()), id: \.element.id) { index, section in
                        Text(section.title)
                            .settingsSectionHeader()
                            .padding(.horizontal, 10)
                            .padding(.top, index == 0 ? 6 : 14)
                            .padding(.bottom, 4)
                        ForEach(section.tabs) { tab in
                            SettingsSidebarRow(
                                tab: tab,
                                isSelected: navigation.tab == tab,
                                style: style
                            ) {
                                navigation.select(tab)
                            }
                            .id(tab)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.automatic)
            .onAppear {
                proxy.scrollTo(navigation.tab)
            }
            .onChange(of: isCollapsed) { _, _ in
                proxy.scrollTo(navigation.tab)
            }
            .onChange(of: navigation.tab) { _, next in
                proxy.scrollTo(next)
            }
        }
    }

    private var collapsedRail: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    Button {
                        onExpand()
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(80))
                            searchFocused = true
                        }
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .symbolRenderingMode(.monochrome)
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(style.isDark ? Color.white.opacity(0.75) : Color.primary.opacity(0.72))
                            .frame(width: 38, height: 30)
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("Search Settings  ⌘F")
                    .accessibilityLabel("Search Settings")
                    .padding(.top, 6)

                    ForEach(Array(SettingsSection.allCases.enumerated()), id: \.element.id) { index, section in
                        Rectangle()
                            .fill(style.hairlineColor)
                            .frame(width: 24, height: style.hairlineWidth)
                            .padding(.vertical, index == 0 ? 4 : 6)
                            .accessibilityHidden(true)
                        ForEach(section.tabs) { tab in
                            SettingsCollapsedTabButton(
                                tab: tab,
                                isSelected: navigation.tab == tab,
                                style: style
                            ) {
                                navigation.select(tab)
                            }
                            .id(tab)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.automatic)
            .onAppear {
                proxy.scrollTo(navigation.tab)
            }
            .onChange(of: isCollapsed) { _, _ in
                proxy.scrollTo(navigation.tab)
            }
            .onChange(of: navigation.tab) { _, next in
                proxy.scrollTo(next)
            }
        }
    }

    @ViewBuilder private var found: some View {
        if results.isEmpty {
            ContentUnavailableView.search(text: query)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    Text("Results")
                        .settingsSectionHeader()
                        .padding(.horizontal, 10)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                    ForEach(results) { entry in
                        SettingsSearchResultRow(
                            entry: entry,
                            isSelected: highlighted == entry.id,
                            style: style
                        ) {
                            highlighted = entry.id
                            navigation.select(entry.tab, revealing: entry.target)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
    }

    private func stepSelection(by delta: Int) {
        if !isCollapsed, !query.isEmpty {
            guard !results.isEmpty else { return }
            let current = highlighted.flatMap { id in results.firstIndex { $0.id == id } } ?? -1
            let next = min(max(0, current + delta), results.count - 1)
            let entry = results[next]
            highlighted = entry.id
            navigation.select(entry.tab, revealing: entry.target)
            return
        }
        let tabs = orderedTabs
        guard let index = tabs.firstIndex(of: navigation.tab) else { return }
        let next = min(max(0, index + delta), tabs.count - 1)
        if next != index { navigation.select(tabs[next]) }
    }

    /// ⌘F expands the rail if collapsed, then focuses the search bar.
    private var focusShortcut: some View {
        Button("Search Settings") {
            if isCollapsed {
                onExpand()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    searchFocused = true
                }
            } else {
                searchFocused = true
            }
        }
        .keyboardShortcut("f", modifiers: .command)
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }
}

private struct SettingsSidebarRow: View {
    let tab: SettingsTab
    let isSelected: Bool
    let style: SettingsSurfaceStyle
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(spacing: Theme.Spacing.md) {
                SettingsSidebarIcon(tab: tab, isSelected: isSelected)
                Text(tab.title)
                    .font(.body.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(style.isDark ? Color.white.opacity(isSelected ? 1.0 : 0.88) : .primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                shape.fill(
                    isSelected
                        ? style.sidebarSelectionFill
                        : (hovered ? style.controlFill.opacity(0.6) : .clear)))
            .overlay(
                shape.strokeBorder(
                    isSelected ? style.sidebarSelectionStroke : .clear,
                    lineWidth: style.hairlineWidth))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SettingsCollapsedTabButton: View {
    let tab: SettingsTab
    let isSelected: Bool
    let style: SettingsSurfaceStyle
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            SettingsSidebarIcon(tab: tab, isSelected: isSelected)
                .frame(width: 38, height: 30)
                .background(
                    shape.fill(
                        isSelected
                            ? style.sidebarSelectionFill
                            : (hovered ? style.controlFill.opacity(0.6) : .clear)))
                .overlay(
                    shape.strokeBorder(
                        isSelected ? style.sidebarSelectionStroke : .clear,
                        lineWidth: style.hairlineWidth))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(tab.title)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SettingsSearchResultRow: View {
    let entry: SettingsSearchEntry
    let isSelected: Bool
    let style: SettingsSurfaceStyle
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(alignment: .center, spacing: Theme.Spacing.md) {
                SettingsSidebarIcon(tab: entry.tab, isSelected: isSelected)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text(entry.title)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(style.isDark ? .white : .primary)
                        .lineLimit(1)
                    Text(entry.breadcrumb)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                shape.fill(
                    isSelected
                        ? style.sidebarSelectionFill
                        : (hovered ? style.controlFill.opacity(0.6) : .clear)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
