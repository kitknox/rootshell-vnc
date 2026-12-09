import Observation

/// A HUD hold is an additional owner of a remote modifier. Keyboard shortcuts,
/// hardware key transitions, and pointer chords must not release that owner.
@MainActor
@Observable
final class RemoteModifierHold {
    private var heldKeysyms: [UInt32] = []
    @ObservationIgnored private var ordinaryDown: Set<UInt32> = []

    func isHolding(_ keysym: UInt32) -> Bool {
        heldKeysyms.contains(keysym)
    }

    /// Returns whether this action changes the key's wire state.
    func setHeld(_ held: Bool, keysym: UInt32) -> Bool {
        guard held != isHolding(keysym) else { return false }
        if held {
            heldKeysyms.append(keysym)
        } else {
            heldKeysyms.removeAll { $0 == keysym }
        }
        return !ordinaryDown.contains(keysym)
    }

    func forwardOrdinaryTransition(down: Bool, keysym: UInt32) -> Bool {
        switch keysym {
        case KeyboardInputHandler.keysymControlL, KeyboardInputHandler.keysymAltL,
             KeyboardInputHandler.keysymMetaL, KeyboardInputHandler.keysymShiftL,
             KeyboardInputHandler.keysymSuperL:
            if down {
                ordinaryDown.insert(keysym)
            } else {
                ordinaryDown.remove(keysym)
            }
            return !isHolding(keysym)
        default:
            return true
        }
    }

    func releaseAll() -> [UInt32] {
        let keyUps = heldKeysyms.reversed().filter { !ordinaryDown.contains($0) }
        heldKeysyms.removeAll()
        return keyUps
    }

    /// Transport replacement must never replay input state from its predecessor.
    func reset() {
        heldKeysyms.removeAll()
        ordinaryDown.removeAll()
    }
}
