import SwiftUI

/// The room library, inside the Window Management pane: rooms tile with its gap and its grant.
struct RoomsSection: View {
    @Environment(RoomStore.self) private var store
    @Environment(MainAppLink.self) private var mainApp
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        return Section {
            Toggle(isOn: $settings.windowRoomsShowInLauncher) {
                SettingsRowTitle(.windowManagementRooms, "Show rooms in launcher")
            }

            if store.rooms.isEmpty {
                SettingsEmptyState(
                    systemImage: Room.sfSymbol,
                    title: "Save a project's windows as a room, then walk into it with one shortcut.",
                    tint: SettingsTab.windowManagement.tint)
                    .multilineTextAlignment(.center)
            } else {
                ForEach(store.rooms) { room in
                    RoomSettingsRow(room: room, showsInLauncher: settings.windowRoomsShowInLauncher)
                }
            }

            Button {
                mainApp.send(.createRoom)
            } label: {
                SettingsRowTitle(.windowManagementRooms, "New Room")
            }
        } header: {
            SettingsSectionHeader(.windowManagementRooms)
        }
    }
}

private struct RoomSettingsRow: View {
    let room: Room
    let showsInLauncher: Bool

    @Environment(RoomCoordinator.self) private var coordinator
    @Environment(MainAppLink.self) private var mainApp
    @Environment(VisibilityStore.self) private var visibility

    private var subtitle: String {
        "\(room.summary) · \(coordinator.layout(of: room).title)"
    }

    var body: some View {
        let entry = AppEntry(room)
        let isVisible = visibility.isItemVisible(entry)
        SettingsRow(title: room.name, subtitle: subtitle) {
            SettingsSymbolTile(symbol: Room.sfSymbol, tint: SettingsTab.windowManagement.tint)
        } trailing: {
            AliasField(entry: entry)
                .settingsEnabled(showsInLauncher && isVisible)

            ShortcutRecorder(action: .windowRoom(id: room.id))

            Button {
                mainApp.send(.enterRoom(room.id))
            } label: {
                Image(systemName: "play")
                    .frame(width: Theme.Size.settingsRowButton, height: Theme.Size.settingsRowButton)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Enter this room")
            .accessibilityLabel("Enter \(room.name)")

            Button {
                mainApp.send(.editRoomWindows(room.id))
            } label: {
                Image(systemName: "macwindow.badge.plus")
                    .frame(width: Theme.Size.settingsRowButton, height: Theme.Size.settingsRowButton)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Choose its windows")
            .accessibilityLabel("Choose windows for \(room.name)")

            Button {
                coordinator.deleteRoom(room)
            } label: {
                Image(systemName: "trash")
                    .foregroundStyle(Theme.Colors.destructive)
                    .frame(width: Theme.Size.settingsRowButton, height: Theme.Size.settingsRowButton)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Delete")
            .accessibilityLabel("Delete \(room.name)")

            LauncherVisibilityToggle(entry: entry)
        }
    }
}
