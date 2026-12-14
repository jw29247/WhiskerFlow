import Foundation

/// Pure state machine that turns raw key/modifier events into push-to-talk
/// pressed/released transitions for a given `KeyCombo`. Kept free of AppKit so
/// the matching rules — including the tricky release edge cases — are unit
/// testable; `HotkeyMonitor` is the thin `NSEvent` adapter around it.
public struct HotkeyMatcher {
    public private(set) var combo: KeyCombo
    public private(set) var isPressed = false

    public init(combo: KeyCombo) {
        self.combo = combo
    }

    /// Swap in a new combo. Returns `false` if an in-flight press had to be
    /// released because the trigger changed, otherwise `nil`.
    public mutating func update(combo: KeyCombo) -> Bool? {
        guard combo != self.combo else { return nil }
        self.combo = combo
        return reset()
    }

    /// Force the matcher back to released (e.g. when monitoring is suspended).
    public mutating func reset() -> Bool? {
        isPressed ? transition(to: false) : nil
    }

    /// Feed a modifier-flags-changed event. `modifiers` is the full, unmasked
    /// modifier state, including the device-dependent side bits when the event
    /// carries them. Returns the new pressed state if it changed, else `nil`.
    public mutating func handleFlags(keyCode: UInt16, modifiers: KeyModifiers) -> Bool? {
        if combo.isModifierOnly {
            if keyCode == combo.keyCode {
                return transition(to: isModifierKeyHeld(modifiers))
            }
            // The shared flag (e.g. ⌘ exists on both sides) cleared via the
            // mirror key while we were held — treat that as a release so the
            // trigger can't get stuck on.
            if isPressed, !isModifierKeyHeld(modifiers) {
                return transition(to: false)
            }
            return nil
        }

        // Regular-key combo: macOS suppresses keyUp for ordinary keys while ⌘ is
        // held, so a required modifier going up is our reliable release signal.
        guard isPressed else { return nil }
        let required = combo.modifiers.intersection(.comboMask)
        if !modifiers.intersection(.comboMask).isSuperset(of: required) {
            return transition(to: false)
        }
        return nil
    }

    /// Feed a key-down/up event. Returns the new pressed state if it changed.
    public mutating func handleKey(
        keyCode: UInt16,
        modifiers: KeyModifiers,
        isKeyDown: Bool,
        isRepeat: Bool
    ) -> Bool? {
        guard !combo.isModifierOnly, keyCode == combo.keyCode else { return nil }
        if isKeyDown {
            guard !isRepeat else { return nil }
            // All required modifiers — and no others — must be held on press.
            let required = combo.modifiers.intersection(.comboMask)
            guard modifiers.intersection(.comboMask) == required else { return nil }
            return transition(to: true)
        }
        // Release only needs the key itself, so letting go of modifiers first
        // (or the key first) both end the press.
        return transition(to: false)
    }

    /// Feed a pressed or released event of the registered hot key for this
    /// combo. The system has already matched the key and its modifiers, so
    /// only the transition is left; a repeated press while held changes
    /// nothing. A required modifier going up still releases, through
    /// `handleFlags`, so either release signal ends the press exactly once.
    public mutating func handleRegisteredHotKey(pressed: Bool) -> Bool? {
        guard !combo.isModifierOnly else { return nil }
        return transition(to: pressed)
    }

    /// The virtual key code of Escape.
    public static let escapeKeyCode: UInt16 = 53

    /// Whether a key event is the press that discards a dictation in progress:
    /// Escape going down on its own, not a repeat and with no ⌃⌥⇧⌘ held, so
    /// a shortcut such as ⌥Esc in another app never discards anything.
    public static func isDiscardPress(
        keyCode: UInt16,
        modifiers: KeyModifiers,
        isKeyDown: Bool,
        isRepeat: Bool
    ) -> Bool {
        keyCode == escapeKeyCode && isKeyDown && !isRepeat && modifiers.intersection(.comboMask).isEmpty
    }

    /// The shared flag stays set while the mirror key (e.g. Left ⌘) is down, so
    /// prefer the side-specific device bit for the recorded key when present.
    /// Events without device bits (some remappers) fall back to the shared flag.
    private func isModifierKeyHeld(_ modifiers: KeyModifiers) -> Bool {
        guard modifiers.contains(combo.modifiers) else { return false }
        guard let side = Self.deviceSideMasks[combo.keyCode],
              modifiers.rawValue & Self.allDeviceSideBits != 0 else { return true }
        return modifiers.rawValue & side != 0
    }

    /// Whether the same modifier on the other side of the keyboard is down
    /// (Left ⇧ for Right ⇧, and so on), from the side-specific device bits.
    /// False for events without them, and for fn, which has no other side.
    public static func isMirrorKeyHeld(of keyCode: UInt16, modifiers: KeyModifiers) -> Bool {
        guard let mirror = mirrorKeyCodes[keyCode], let side = deviceSideMasks[mirror] else { return false }
        return modifiers.rawValue & side != 0
    }

    private static let mirrorKeyCodes: [UInt16: UInt16] = [
        54: 55, 55: 54, 56: 60, 60: 56, 58: 61, 61: 58, 59: 62, 62: 59
    ]

    /// `NX_DEVICE*KEYMASK` bits carried in the low word of `NSEvent.ModifierFlags`.
    private static let deviceSideMasks: [UInt16: UInt] = [
        59: 0x0001, 56: 0x0002, 60: 0x0004, 55: 0x0008,
        54: 0x0010, 58: 0x0020, 61: 0x0040, 62: 0x2000
    ]
    private static let allDeviceSideBits: UInt = 0x207F

    private mutating func transition(to pressed: Bool) -> Bool? {
        guard pressed != isPressed else { return nil }
        isPressed = pressed
        return pressed
    }
}
