import SwiftUI
import LibvirtKit

/// Menu-bar actions for the VM shown in the focused window. Published by
/// `DomainDetailView` via `focusedSceneValue`, so the menu (and its keyboard
/// shortcuts) always targets the VM the user is looking at.
struct VMCommandContext {
    enum Action { case start, pause, resume, shutdown, reboot, forceOff, save, clone, delete }

    let name: String
    let isActive: Bool
    let isPaused: Bool
    let hasManagedSave: Bool
    let perform: (Action) -> Void
    let sendKey: (GuestKeyCombo) -> Void
    let selectTab: (Int) -> Void
}

/// App-level actions published by `ContentView`.
struct AppCommandContext {
    let canCreateVM: Bool
    let newVM: () -> Void
    let addConnection: () -> Void
}

private struct VMCommandKey: FocusedValueKey { typealias Value = VMCommandContext }
private struct AppCommandKey: FocusedValueKey { typealias Value = AppCommandContext }

extension FocusedValues {
    var vmCommands: VMCommandContext? {
        get { self[VMCommandKey.self] }
        set { self[VMCommandKey.self] = newValue }
    }
    var appCommands: AppCommandContext? {
        get { self[AppCommandKey.self] }
        set { self[AppCommandKey.self] = newValue }
    }
}

struct AppCommands: Commands {
    @FocusedValue(\.vmCommands) private var vm
    @FocusedValue(\.appCommands) private var app

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Virtual Machine…") { app?.newVM() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(app?.canCreateVM != true)
            Button("Add Connection…") { app?.addConnection() }
                .disabled(app == nil)
        }

        CommandGroup(after: .sidebar) {
            Divider()
            ForEach(Array(["Overview", "Console", "Hardware", "Snapshots"].enumerated()),
                    id: \.offset) { index, title in
                Button(title) { vm?.selectTab(index) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    .disabled(vm == nil)
            }
            Divider()
        }

        CommandMenu("Virtual Machine") {
            if let vm, vm.isActive {
                if vm.isPaused {
                    Button("Resume") { vm.perform(.resume) }
                        .keyboardShortcut(.return, modifiers: .command)
                } else {
                    Button("Pause") { vm.perform(.pause) }
                        .keyboardShortcut("p", modifiers: [.command, .shift])
                }
                Button("Shut Down") { vm.perform(.shutdown) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Reboot") { vm.perform(.reboot) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Save State to Disk…") { vm.perform(.save) }
                    .disabled(vm.isPaused)
                Button("Force Off…") { vm.perform(.forceOff) }
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Divider()
                Menu("Send Key") { SendKeyItems { vm.sendKey($0) } }
            } else {
                Button(vm?.hasManagedSave == true ? "Restore" : "Start") { vm?.perform(.start) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(vm == nil)
            }
            Divider()
            Button("Clone…") { vm?.perform(.clone) }
                .disabled(vm == nil)
            Button("Delete…") { vm?.perform(.delete) }
                .disabled(vm == nil)
        }
    }
}

/// "Send Key" items: chords a Mac keyboard can't type or macOS intercepts.
struct SendKeyItems: View {
    let send: (GuestKeyCombo) -> Void

    var body: some View {
        Button(GuestKeyCombo.ctrlAltDel.label) { send(.ctrlAltDel) }
        Button(GuestKeyCombo.ctrlAltBackspace.label) { send(.ctrlAltBackspace) }
        Divider()
        Menu("Ctrl+Alt+F1…F12") {
            ForEach(GuestKeyCombo.ctrlAltFunctionKeys) { combo in
                Button(combo.label) { send(combo) }
            }
        }
        Divider()
        Button(GuestKeyCombo.printScreen.label) { send(.printScreen) }
        Button(GuestKeyCombo.superKey.label) { send(.superKey) }
    }
}
