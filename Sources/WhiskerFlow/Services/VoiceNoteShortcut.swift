import WhiskerFlowAppSupport
import WhiskerFlowCore

/// The held voice note shortcut, which the user can change.
///
/// A modifier key on its own (Right ⇧ by default) still belongs to the front
/// app. Wait out normal typing, then abandon the entire hold if it turns into
/// a shortcut or a selection. A key or key combination is deliberate, so only
/// its own release ends the hold; the system consumes it as a registered hot
/// key when it can (`isRegistered`).
@MainActor
final class VoiceNoteShortcut {
    enum Action { case start, release, discard }

    nonisolated static let defaultCombo = KeyCombo(keyCode: 60, modifiers: .shift, isModifierOnly: true)
    static let holdDelay: UInt64 = 350_000_000

    var combo: KeyCombo {
        didSet {
            guard combo != oldValue else { return }
            cancel()
            matcher = HotkeyMatcher(combo: combo)
        }
    }
    var isEnabled = true {
        didSet { if !isEnabled { cancel() } }
    }
    /// While the system consumes the combination as a registered hot key, its
    /// presses come only from `registeredHotKey`, so none is counted twice.
    var isRegistered = false {
        didSet { if isRegistered != oldValue { cancel() } }
    }
    private var matcher: HotkeyMatcher
    private let sleep: DeadlineSleep
    private let onAction: (Action) -> Void
    private(set) var pending: Task<Void, Never>?
    private var active = false

    init(combo: KeyCombo = defaultCombo, sleep: @escaping DeadlineSleep = systemDeadlineSleep,
         onAction: @escaping (Action) -> Void) {
        self.combo = combo
        self.matcher = HotkeyMatcher(combo: combo)
        self.sleep = sleep
        self.onAction = onAction
    }

    /// Whether the shortcut could still be held, judged from the modifier
    /// flags now down. A key's own state can't be read this way, so a key
    /// without modifiers always counts as held.
    nonisolated static func mightBeHeld(_ combo: KeyCombo, flags: KeyModifiers) -> Bool {
        flags.contains(combo.modifiers)
    }

    func flagsChanged(keyCode: UInt16, modifiers: KeyModifiers, mouseButtonDown: Bool) {
        guard isEnabled else { return }
        if combo.isModifierOnly {
            guard keyCode == combo.keyCode, !mouseButtonDown,
                  modifiers.intersection(.all).subtracting(combo.modifiers).isEmpty,
                  !HotkeyMatcher.isMirrorKeyHeld(of: combo.keyCode, modifiers: modifiers) else {
                cancel()
                return
            }
        }
        // For a key combination, a required modifier going up ends the hold.
        apply(matcher.handleFlags(keyCode: keyCode, modifiers: modifiers))
    }

    /// A key going down or up. Any key turns a modifier held on its own into
    /// typing or a shortcut. Esc discards a held key or combination even with
    /// its modifiers still down, which the plain-Esc discard key would ignore.
    func keyEvent(keyCode: UInt16, modifiers: KeyModifiers, isKeyDown: Bool, isRepeat: Bool) {
        guard isEnabled else { return }
        let isEscape = isKeyDown && keyCode == HotkeyMatcher.escapeKeyCode && keyCode != combo.keyCode
        guard !combo.isModifierOnly, !isEscape else {
            cancel()
            return
        }
        guard !isRegistered else { return }
        apply(matcher.handleKey(keyCode: keyCode, modifiers: modifiers, isKeyDown: isKeyDown, isRepeat: isRepeat))
    }

    /// A click or scroll turns a modifier held on its own into a selection.
    func pointerEvent() {
        if combo.isModifierOnly { cancel() }
    }

    /// A pressed or released event of the registered hot key.
    func registeredHotKey(pressed: Bool) {
        guard isEnabled, isRegistered else { return }
        apply(matcher.handleRegisteredHotKey(pressed: pressed))
    }

    func cancel() {
        _ = matcher.reset()
        end(.discard)
    }

    private func apply(_ transition: Bool?) {
        guard let pressed = transition else { return }
        guard pressed else {
            end(.release)
            return
        }
        pending?.cancel()
        pending = Task { [weak self, sleep] in
            await sleep(Self.holdDelay)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.active = true
            self.onAction(.start)
        }
    }

    private func end(_ action: Action) {
        pending?.cancel()
        pending = nil
        guard active else { return }
        active = false
        onAction(action)
    }
}
