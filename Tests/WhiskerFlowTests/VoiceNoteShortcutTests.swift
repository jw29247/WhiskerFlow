import AppKit
import XCTest
import WhiskerFlowCore
@testable import WhiskerFlow

@MainActor
final class VoiceNoteShortcutTests: XCTestCase {
    private let rightShift: UInt16 = 60
    private let leftShift: UInt16 = 56
    private let f13 = KeyCombo(keyCode: 105)

    private func keyEvent(_ type: NSEvent.EventType, keyCode: UInt16, modifiers: NSEvent.ModifierFlags = [],
                          isARepeat: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: isARepeat, keyCode: keyCode))
    }

    private func click() throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: .shift,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
    }

    func testOnlyHoldingRightShiftAloneStartsThenReleasesOnce() async throws {
        let delay = ManualDeadline()
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut(sleep: delay.sleep) { actions.append($0) }
        shortcut.flagsChanged(keyCode: leftShift, modifiers: .shift, mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: rightShift, modifiers: [.shift, .command], mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: rightShift, modifiers: [.shift, KeyModifiers(rawValue: 0x06)], mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: rightShift, modifiers: .shift, mouseButtonDown: true)
        XCTAssertNil(shortcut.pending)
        shortcut.flagsChanged(keyCode: rightShift, modifiers: [.shift, KeyModifiers(rawValue: 0x04)], mouseButtonDown: false)
        let hold = try XCTUnwrap(shortcut.pending)
        await delay.untilRequested(1)
        XCTAssertEqual(delay.requested, [350_000_000])
        delay.fire()
        await hold.value
        XCTAssertEqual(actions, [.start])
        shortcut.flagsChanged(keyCode: rightShift, modifiers: [], mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: rightShift, modifiers: [], mouseButtonDown: false)
        XCTAssertEqual(actions, [.start, .release])
    }

    func testQuickTapAndTypingDoNotOpenTheMicrophone() async throws {
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut { actions.append($0) }
        let monitor = HotkeyMonitor(combo: .default, voiceNoteShortcut: shortcut) { _ in XCTFail("Unexpected dictation") }
        let letter = try keyEvent(.keyDown, keyCode: 0, modifiers: .shift)
        for input in 0..<3 {
            shortcut.flagsChanged(keyCode: rightShift, modifiers: .shift, mouseButtonDown: false)
            let hold = try XCTUnwrap(shortcut.pending)
            if input == 1 { monitor.handleKey(letter, source: "local") }
            if input == 2 { shortcut.flagsChanged(keyCode: 55, modifiers: [.shift, .command], mouseButtonDown: false) }
            if input != 0 { XCTAssertNil(shortcut.pending) }
            shortcut.flagsChanged(keyCode: rightShift, modifiers: [], mouseButtonDown: false)
            await hold.value
        }
        XCTAssertEqual(actions, [])
    }

    func testChordSelectionAndShortcutRecorderDiscardEvenAfterRecordingStarts() async throws {
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut(sleep: { _ in }) { actions.append($0) }
        let monitor = HotkeyMonitor(combo: .default, voiceNoteShortcut: shortcut) { _ in XCTFail("Unexpected dictation") }
        for input in 0..<4 {
            actions.removeAll()
            shortcut.flagsChanged(keyCode: rightShift, modifiers: .shift, mouseButtonDown: false)
            let hold = try XCTUnwrap(shortcut.pending)
            await hold.value
            switch input {
            case 0: monitor.handleKey(try click(), source: "global")
            case 1: shortcut.flagsChanged(keyCode: leftShift, modifiers: .shift, mouseButtonDown: false)
            case 2: shortcut.combo = KeyCombo(keyCode: 61, modifiers: .option, isModifierOnly: true)
            default: monitor.setSuspended(true)
            }
            shortcut.flagsChanged(keyCode: rightShift, modifiers: [], mouseButtonDown: false)
            XCTAssertEqual(actions, [.start, .discard])
            shortcut.combo = VoiceNoteShortcut.defaultCombo
            monitor.setSuspended(false)
        }
    }

    func testAnotherModifierCanBeTheShortcut() async {
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut(combo: KeyCombo(keyCode: 61, modifiers: .option, isModifierOnly: true),
                                         sleep: { _ in }) { actions.append($0) }
        shortcut.flagsChanged(keyCode: rightShift, modifiers: .shift, mouseButtonDown: false)
        XCTAssertNil(shortcut.pending, "Right ⇧ is no longer the voice note key")
        shortcut.flagsChanged(keyCode: 61, modifiers: .option, mouseButtonDown: false)
        await shortcut.pending?.value
        shortcut.flagsChanged(keyCode: 61, modifiers: [], mouseButtonDown: false)
        XCTAssertEqual(actions, [.start, .release])
    }

    /// A key or combination is deliberate: typing or clicking while it is held
    /// does not abandon it, and only its own release ends it.
    func testAKeyIsHeldUntilItsOwnRelease() async throws {
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut(combo: f13, sleep: { _ in }) { actions.append($0) }
        let monitor = HotkeyMonitor(combo: .default, voiceNoteShortcut: shortcut) { _ in XCTFail("Unexpected dictation") }
        monitor.handleKey(try keyEvent(.keyDown, keyCode: f13.keyCode, modifiers: .command), source: "global")
        XCTAssertNil(shortcut.pending, "a different combination is not the shortcut")
        monitor.handleKey(try keyEvent(.keyDown, keyCode: f13.keyCode), source: "global")
        await shortcut.pending?.value
        monitor.handleKey(try keyEvent(.keyDown, keyCode: f13.keyCode, isARepeat: true), source: "global")
        monitor.handleKey(try keyEvent(.keyDown, keyCode: 0), source: "global")
        monitor.handleKey(try click(), source: "global")
        shortcut.flagsChanged(keyCode: rightShift, modifiers: .shift, mouseButtonDown: false)
        XCTAssertEqual(actions, [.start])
        monitor.handleKey(try keyEvent(.keyUp, keyCode: f13.keyCode), source: "global")
        XCTAssertEqual(actions, [.start, .release])
    }

    func testACombinationEndsWhenARequiredModifierGoesUp() async {
        var actions: [VoiceNoteShortcut.Action] = []
        let combo = KeyCombo(keyCode: 9, modifiers: [.control, .option])
        let shortcut = VoiceNoteShortcut(combo: combo, sleep: { _ in }) { actions.append($0) }
        shortcut.flagsChanged(keyCode: 59, modifiers: .control, mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: 58, modifiers: [.control, .option], mouseButtonDown: false)
        shortcut.keyEvent(keyCode: 9, modifiers: [.control, .option], isKeyDown: true, isRepeat: false)
        await shortcut.pending?.value
        shortcut.flagsChanged(keyCode: 58, modifiers: .control, mouseButtonDown: false)
        XCTAssertEqual(actions, [.start, .release])
        XCTAssertTrue(VoiceNoteShortcut.mightBeHeld(combo, flags: [.control, .option, .shift]))
        XCTAssertFalse(VoiceNoteShortcut.mightBeHeld(combo, flags: .control))
        XCTAssertTrue(VoiceNoteShortcut.mightBeHeld(f13, flags: []), "a key's own state can't be read")
    }

    /// The discard key is plain Esc, so Esc pressed with the combination's
    /// modifiers still down has to be caught here, before or after the start.
    func testEscWhileHoldingACombinationDiscardsIt() async {
        var actions: [VoiceNoteShortcut.Action] = []
        let combo = KeyCombo(keyCode: 9, modifiers: [.control, .option])
        let shortcut = VoiceNoteShortcut(combo: combo, sleep: { _ in }) { actions.append($0) }
        for registered in [false, true] {
            actions.removeAll()
            shortcut.isRegistered = registered
            let press = {
                if registered {
                    shortcut.registeredHotKey(pressed: true)
                } else {
                    shortcut.keyEvent(keyCode: 9, modifiers: [.control, .option], isKeyDown: true, isRepeat: false)
                }
            }
            press()
            shortcut.keyEvent(keyCode: 53, modifiers: [.control, .option], isKeyDown: true, isRepeat: false)
            XCTAssertNil(shortcut.pending, "Esc during the hold delay")
            if registered { shortcut.registeredHotKey(pressed: false) }
            press()
            await shortcut.pending?.value
            shortcut.keyEvent(keyCode: 53, modifiers: [.control, .option], isKeyDown: true, isRepeat: false)
            shortcut.flagsChanged(keyCode: 58, modifiers: .control, mouseButtonDown: false)
            if registered { shortcut.registeredHotKey(pressed: false) }
            XCTAssertEqual(actions, [.start, .discard])
        }
    }

    func testARegisteredKeyIsFedOnlyByTheSystemHotKey() async {
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut(combo: f13, sleep: { _ in }) { actions.append($0) }
        shortcut.registeredHotKey(pressed: true)
        XCTAssertNil(shortcut.pending, "not registered yet")
        shortcut.isRegistered = true
        shortcut.keyEvent(keyCode: f13.keyCode, modifiers: [], isKeyDown: true, isRepeat: false)
        XCTAssertNil(shortcut.pending, "the observed copy of a registered press is ignored")
        shortcut.registeredHotKey(pressed: true)
        await shortcut.pending?.value
        shortcut.keyEvent(keyCode: f13.keyCode, modifiers: [], isKeyDown: false, isRepeat: false)
        XCTAssertEqual(actions, [.start])
        shortcut.registeredHotKey(pressed: false)
        XCTAssertEqual(actions, [.start, .release])
    }
}
