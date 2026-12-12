import WhiskerFlowAppSupport
import WhiskerFlowCore

/// Left Shift still belongs to the front app. Wait out normal typing, then
/// abandon the entire hold if it turns into a shortcut or a selection.
@MainActor
final class VoiceNoteShortcut {
    enum Action { case start, release, discard }

    static let combo = KeyCombo(keyCode: 56, modifiers: .shift, isModifierOnly: true)
    var isEnabled = true {
        didSet { if !isEnabled { cancel() } }
    }
    private var matcher = HotkeyMatcher(combo: combo)
    private let sleep: DeadlineSleep
    private let onAction: (Action) -> Void
    private(set) var pending: Task<Void, Never>?
    private var active = false

    init(sleep: @escaping DeadlineSleep = systemDeadlineSleep, onAction: @escaping (Action) -> Void) {
        self.sleep = sleep
        self.onAction = onAction
    }

    func flagsChanged(keyCode: UInt16, modifiers: KeyModifiers, mouseButtonDown: Bool) {
        guard isEnabled else { return }
        guard keyCode == Self.combo.keyCode, !mouseButtonDown,
              modifiers.intersection(.all).subtracting(.shift).isEmpty,
              modifiers.rawValue & 0x0004 == 0 else { // NX_DEVICERSHIFTKEYMASK
            cancel()
            return
        }
        guard let pressed = matcher.handleFlags(keyCode: keyCode, modifiers: modifiers) else { return }
        if pressed {
            pending = Task { [weak self, sleep] in
                await sleep(350_000_000)
                guard !Task.isCancelled, let self else { return }
                self.pending = nil
                self.active = true
                self.onAction(.start)
            }
        } else {
            end(.release)
        }
    }

    func cancel() {
        _ = matcher.reset()
        end(.discard)
    }

    private func end(_ action: Action) {
        pending?.cancel()
        pending = nil
        guard active else { return }
        active = false
        onAction(action)
    }
}
