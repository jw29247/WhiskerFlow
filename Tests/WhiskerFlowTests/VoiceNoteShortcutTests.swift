import AppKit
import XCTest
import WhiskerFlowCore
@testable import WhiskerFlow

@MainActor
final class VoiceNoteShortcutTests: XCTestCase {
    func testOnlyHoldingLeftShiftAloneStartsThenReleasesOnce() async throws {
        let delay = ManualDeadline()
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut(sleep: delay.sleep) { actions.append($0) }
        shortcut.flagsChanged(keyCode: 60, modifiers: .shift, mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: 56, modifiers: [.shift, .command], mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: 56, modifiers: [.shift, KeyModifiers(rawValue: 0x06)], mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: 56, modifiers: .shift, mouseButtonDown: true)
        XCTAssertNil(shortcut.pending)
        shortcut.flagsChanged(keyCode: 56, modifiers: .shift, mouseButtonDown: false)
        let hold = try XCTUnwrap(shortcut.pending)
        await delay.untilRequested(1)
        XCTAssertEqual(delay.requested, [350_000_000])
        delay.fire()
        await hold.value
        XCTAssertEqual(actions, [.start])
        shortcut.flagsChanged(keyCode: 56, modifiers: [], mouseButtonDown: false)
        shortcut.flagsChanged(keyCode: 56, modifiers: [], mouseButtonDown: false)
        XCTAssertEqual(actions, [.start, .release])
    }

    func testQuickTapAndTypingDoNotOpenTheMicrophone() async throws {
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut { actions.append($0) }
        let monitor = HotkeyMonitor(combo: .default, voiceNoteShortcut: shortcut) { _ in XCTFail("Unexpected dictation") }
        let letter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .shift,
            timestamp: 0, windowNumber: 0, context: nil, characters: "A", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0))
        for input in 0..<3 {
            shortcut.flagsChanged(keyCode: 56, modifiers: .shift, mouseButtonDown: false)
            let hold = try XCTUnwrap(shortcut.pending)
            if input == 1 { monitor.handleKey(letter, source: "local") }
            if input == 2 { shortcut.flagsChanged(keyCode: 55, modifiers: [.shift, .command], mouseButtonDown: false) }
            if input != 0 { XCTAssertNil(shortcut.pending) }
            shortcut.flagsChanged(keyCode: 56, modifiers: [], mouseButtonDown: false)
            await hold.value
        }
        XCTAssertEqual(actions, [])
    }

    func testChordSelectionAndShortcutRecorderDiscardEvenAfterRecordingStarts() async throws {
        var actions: [VoiceNoteShortcut.Action] = []
        let shortcut = VoiceNoteShortcut(sleep: { _ in }) { actions.append($0) }
        let monitor = HotkeyMonitor(combo: .default, voiceNoteShortcut: shortcut) { _ in XCTFail("Unexpected dictation") }
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: .shift,
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        for input in 0..<3 {
            actions.removeAll()
            shortcut.flagsChanged(keyCode: 56, modifiers: .shift, mouseButtonDown: false)
            let hold = try XCTUnwrap(shortcut.pending)
            await hold.value
            switch input {
            case 0: monitor.handleKey(click, source: "global")
            case 1: shortcut.flagsChanged(keyCode: 60, modifiers: .shift, mouseButtonDown: false)
            default: monitor.setSuspended(true)
            }
            shortcut.flagsChanged(keyCode: 56, modifiers: [], mouseButtonDown: false)
            XCTAssertEqual(actions, [.start, .discard])
        }
    }
}
