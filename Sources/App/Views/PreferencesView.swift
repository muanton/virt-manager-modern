import SwiftUI

struct PreferencesView: View {
    @ObservedObject var prefs: AppPreferences

    private let tabNames = ["Overview", "Console", "Hardware", "Snapshots"]

    var body: some View {
        Form {
            Section {
                Toggle("Share clipboard (SPICE)", isOn: $prefs.spiceClipboardEnabled)
                Toggle("Share clipboard (VNC)", isOn: $prefs.vncClipboardEnabled)
                Toggle("Play guest audio (SPICE)", isOn: $prefs.spiceAudioEnabled)
            } header: {
                Text("Console")
            } footer: {
                Text("Guest sound plays through this Mac's output. The guest needs a sound device (e.g. ich9) and a SPICE display; VNC carries no audio.")
            }
            Section {
                Toggle("Collect memory statistics from guests", isOn: $prefs.guestMemoryStatsEnabled)
            } header: {
                Text("Monitoring")
            } footer: {
                Text("Asks libvirt to poll each running guest's balloon driver every 5 seconds, so memory charts show what the guest actually uses instead of the host memory it holds. Applies to guests with a virtio memballoon.")
            }
            Section("Navigation") {
                Picker("Default tab when opening a VM", selection: $prefs.defaultDetailTab) {
                    ForEach(Array(tabNames.enumerated()), id: \.offset) { i, name in
                        Text(name).tag(i)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 560)
    }
}
