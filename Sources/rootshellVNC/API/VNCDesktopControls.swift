//
//  VNCDesktopControls.swift
//  rootshellVNC
//
//  Lets a host app drive items of the HUD menu from its own menu (the Mac menu bar).
//

import Foundation
import Observation

/// Requests from the host app to `RemoteDesktopView`. The view watches the counters: each increase is one request.
/// Pass one object to the view and keep it in the host.
@MainActor
@Observable
public final class VNCDesktopControls {
    /// Attaching, swapping, or removing a controller moves the counters the
    /// view sees without a request; the view only acts within one identity.
    let identity = UUID()

    #if canImport(UIKit)
    /// Shows or hides the file transfers panel (the HUD item "File Transfers").
    public private(set) var fileTransfersToggleRequests = 0
    #endif
    /// Opens the Curtain Mode prompt (turning curtain mode on asks for a message first).
    /// Ignored unless the session is connected and `supportsCurtainMode`.
    public private(set) var curtainPromptRequests = 0

    // The host's own menu shows the HUD's Commands and Pointer items.
    /// Commands a host menu asked for, in order, until the view takes them.
    private var pendingCommands: [VNCDesktopCommand] = []
    public private(set) var commandRequests = 0
    /// The pointer mode of the view (Touch or Trackpad). The view keeps it current.
    public internal(set) var pointerMode: RemotePointerMode = .direct
    /// The mode of the latest `setPointerMode` call, applied by the view.
    public private(set) var requestedPointerMode: RemotePointerMode = .direct
    public private(set) var pointerModeRequests = 0

    public init() {}

    /// Changes the pointer mode of the view, like the HUD's Pointer item.
    public func setPointerMode(_ mode: RemotePointerMode) {
        requestedPointerMode = mode
        pointerModeRequests &+= 1
    }

    func send(_ command: VNCDesktopCommand) {
        pendingCommands.append(command)
        commandRequests &+= 1
    }

    /// The newest `count` commands: the requests the view saw arrive. Older
    /// ones were sent while no view was watching and are dropped, not replayed.
    func takePendingCommands(newest count: Int) -> [VNCDesktopCommand] {
        defer { pendingCommands = [] }
        return Array(pendingCommands.suffix(max(0, count)))
    }

    #if canImport(UIKit)
    public func toggleFileTransfers() { fileTransfersToggleRequests &+= 1 }
    #endif
    public func requestCurtainPrompt() { curtainPromptRequests &+= 1 }
}
