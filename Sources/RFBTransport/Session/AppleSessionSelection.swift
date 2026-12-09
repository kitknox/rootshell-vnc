import Foundation

/// What the viewer asks for when another user owns the remote Mac's screen.
/// macOS Screen Sharing then offers a choice: share that user's screen, or
/// log in to a separate session as the user who authenticated.
public enum AppleSessionPreference: String, Sendable, Equatable, CaseIterable {
    /// Connect to the screen that is on the Mac now.
    case shareConsole
    /// Open a separate session as the authenticated user ("Log in as yourself").
    case separateSession
}

/// The actions of the Mac's session question, one bit each in its mask.
/// The 74-byte answer with action 2 logs in the account that authenticated,
/// so it carries no user name or password. Source: the protocol notes of
/// OpenScreens 1.6.5 (MIT), tried there on macOS 27.
enum AppleSessionAction {
    static let askConsoleUser: UInt8 = 0
    static let shareConsole: UInt8 = 1
    static let separateSession: UInt8 = 2

    /// The action to send, or nil when the Mac does not offer what was asked.
    /// A wish for a separate session never falls back to the other user's screen.
    static func selection(offered mask: UInt32, separate: Bool) -> UInt8? {
        let wanted = separate ? [separateSession] : [shareConsole, askConsoleUser]
        return wanted.first { mask & (1 << UInt32($0)) != 0 }
    }
}
