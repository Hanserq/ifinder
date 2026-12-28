import SwiftUI

struct CloudSyncDevicesSection: View {
    @Environment(MainAppLink.self) private var mainApp
    @State private var name = ""
    @State private var removing: SyncDevice?

    private var cloud: MainAppStatus.CloudSync { mainApp.status.cloudSync }

    var body: some View {
        Section {
            LabeledContent {
                SettingsStatusBadge(title: String(localized: "This Mac"))
            } label: {
                TextField("Name", text: $name, prompt: Text("Name"))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .onSubmit { mainApp.send(.renameThisMac(name)) }
                    .accessibilityLabel("This Mac's name")
                Text("iFinder \(DeviceSyncSource.appVersion)")
            }
            ForEach(cloud.otherDevices) { device in
                LabeledContent {
                    Button("Remove…") { removing = device }
                } label: {
                    Text(device.name)
                    Text(
                        "iFinder \(device.appVersion) · last synced \(device.lastSeen, format: .relative(presentation: .named))"
                    )
                }
            }
        } header: {
            SettingsSectionHeader(.iCloudSyncMacs)
        }
        .onAppear { name = cloud.thisMac }
        .onChange(of: cloud.thisMac) { _, updated in name = updated }
        .confirmationDialog(
            "Remove \(removing?.name ?? "")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let removing { mainApp.send(.removeSyncDevice(removing.id)) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("That Mac stops using iCloud Sync until it's turned on there again. Its own data stays.")
        }
    }
}
