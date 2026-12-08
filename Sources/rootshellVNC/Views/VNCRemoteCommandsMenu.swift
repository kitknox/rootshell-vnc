//
//  VNCRemoteCommandsMenu.swift
//  rootshellVNC
//
//  The HUD's Commands menu and Pointer picker for a host app's own menu.
//

#if canImport(SwiftUI)
import SwiftUI

/// One item of the Commands menu, sent through `VNCDesktopControls`.
enum VNCDesktopCommand: Equatable {
    case shortcut(RemoteMenuShortcut)
    case command(RemoteCommand)
}

/// The same Commands menu as the HUD (Editing, Apps and Windows, Documents and Tabs, Special Keys, Mac Specific,
/// Other Commands). The view that has `controls` sends the keys. `platform`: whose shortcuts to show.
public struct VNCRemoteCommandsMenu: View {
    let controls: VNCDesktopControls
    let platform: RemoteCommandPlatform

    public init(controls: VNCDesktopControls, platform: RemoteCommandPlatform) {
        self.controls = controls
        self.platform = platform
    }

    public var body: some View {
        Menu {
            Menu(String(localized: "Editing", bundle: .module)) {
                shortcutButtons(RemoteMenuShortcut.editing)
            }
            Menu(String(localized: "Apps and Windows", bundle: .module)) {
                shortcutButtons(RemoteMenuShortcut.applications)
            }
            Menu(String(localized: "Documents and Tabs", bundle: .module)) {
                shortcutButtons(RemoteMenuShortcut.documents)
            }
            Menu(String(localized: "Special Keys", bundle: .module)) {
                shortcutButtons(RemoteMenuShortcut.keys)
                commandButtons(RemoteCommand.keys)
            }
            if platform == .mac {
                Section(String(localized: "Mac Specific", bundle: .module)) {
                    commandButtons(RemoteCommand.macSpecific)
                }
            }
            Section(String(localized: "Other Commands", bundle: .module)) {
                commandButtons(RemoteCommand.systemCommands(for: platform))
            }
        } label: {
            Label(String(localized: "Commands", bundle: .module), systemImage: "command")
        }
    }

    private func shortcutButtons(_ shortcuts: [RemoteMenuShortcut]) -> some View {
        ForEach(RemoteMenuShortcut.available(shortcuts, on: platform)) { shortcut in
            Button(shortcut.menuTitle(for: platform)) { controls.send(.shortcut(shortcut)) }
        }
    }

    private func commandButtons(_ commands: [RemoteCommand]) -> some View {
        ForEach(commands) { command in
            Button(command.title) { controls.send(.command(command)) }
        }
    }
}

/// The HUD's Pointer picker (Touch or Trackpad) for a host menu.
public struct VNCPointerModePicker: View {
    let controls: VNCDesktopControls

    public init(controls: VNCDesktopControls) { self.controls = controls }

    public var body: some View {
        HUDPointerPicker(selection: Binding(
            get: { controls.pointerMode },
            set: { controls.setPointerMode($0) }))
    }
}
#endif
