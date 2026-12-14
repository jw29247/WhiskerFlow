import AppKit
import AVFoundation
import XCTest
import WhiskerFlowAppSupport
import WhiskerFlowCore
@testable import WhiskerFlow

@MainActor
private struct DeniedMicrophone: MicrophoneAuthorizationProviding {
    let authorizationState = MicrophoneAuthorizationState.denied
    func requestAccess() async { XCTFail("No microphone prompt expected") }
}

@MainActor
final class VoiceNoteDeliveryTests: XCTestCase {
    private let suiteName = "WhiskerFlow.voice-note-tests.\(UUID().uuidString)"
    private let board = NSPasteboard.withUniqueName()
    private var files: VoiceNoteFiles {
        VoiceNoteFiles(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true))
    }

    override func tearDown() async throws {
        board.releaseGlobally()
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: files.directory)
        try await super.tearDown()
    }

    private func makeState() throws -> AppState {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings(defaults: defaults, meetingTokenStore: MeetingCaptureTokenStore.inMemory(service: suiteName))
        settings.playSounds = false
        settings.recordingMode = .toggle
        let store = TranscriptStore(fileURL: files.directory.appendingPathComponent("transcripts.json"))
        return AppState(settings: settings, store: store,
                        microphonePermission: MicrophonePermissionController(provider: DeniedMicrophone()),
                        voiceNotePasteService: PasteService(pasteboard: board),
                        transcription: TranscriptionService(recognizerOverride: { _, _ in
                            XCTFail("A voice note must never reach recognition")
                            return TranscriptionResult(text: "")
                        }))
    }

    private func fileOnClipboard() throws -> URL {
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertNil(board.string(forType: .string))
        XCTAssertNotNil(board.data(forType: PasteService.transientType))
        return try XCTUnwrap(files?.first)
    }

    func testCopyDeliversTheCompleteWAVBeyondTheResidentTailWithoutHistory() async throws {
        let state = try makeState()
        state.assistant.capturePurpose = .quickCapture
        let url = try files.makeURL()
        var spool: OrdinaryAudioSpool? = try OrdinaryAudioSpool(url: url)
        let samples = (0..<16_000).map { 0.25 * sin(Float($0) * 0.05) }
        for _ in 0..<32 { XCTAssertTrue(spool!.append(samples)) }
        let audio = CapturedAudio(samples: spool!.residentSamples, stopReason: .userReleased,
                                  audioURL: url, totalSampleCount: spool!.totalSampleCount)
        XCTAssertLessThan(audio.samples.count, audio.totalSampleCount)
        spool = nil
        let outcome = await state.deliverVoiceNote(audio, into: nil)
        XCTAssertEqual(outcome, .success("Voice note copied. Use ⌘V to paste."))
        let copied = try fileOnClipboard()
        XCTAssertEqual(copied, url)
        let file = try AVAudioFile(forReading: copied)
        XCTAssertEqual(file.length, 32 * 16_000)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertTrue(state.records.isEmpty)
        XCTAssertEqual(state.assistant.capturePurpose, .quickCapture)
        XCTAssertEqual(state.lastVoiceNote, url)
        board.clearContents()
        await state.copyVoiceNote(url)
        XCTAssertEqual(try fileOnClipboard(), url)
    }

    func testAutomaticPasteOffersAFileAndRestoresTheOriginalClipboard() async throws {
        let url = try files.makeURL()
        try AudioFileWriter.writeWAV(samples: [0, 0.5, 0], to: url)
        board.setString("Previous clipboard", forType: .string)
        let delay = ManualDeadline()
        let restorer = ClipboardRestorer(sleep: delay.sleep)
        var posted = 0
        let result = PasteService.putVoiceNote(url, on: board, restorer: restorer) {
            posted += 1
            XCTAssertEqual(try? self.fileOnClipboard(), url)
            return true
        }
        XCTAssertEqual(result, .posted)
        XCTAssertEqual(posted, 1)
        let restore = try XCTUnwrap(restorer.pendingRestore)
        await delay.untilRequested(1)
        XCTAssertEqual(try fileOnClipboard(), url)
        delay.fire()
        await restore.value
        XCTAssertEqual(board.string(forType: .string), "Previous clipboard")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testInterruptedOrEmptyCaptureLeavesClipboardAlone() async throws {
        let state = try makeState()
        board.setString("Existing text", forType: .string)
        for reason in [CaptureStopReason.deviceDisconnected, .autoStopped(.silence), .userReleased] {
            let url = try files.makeURL()
            try AudioFileWriter.writeWAV(samples: [0.1, 0.2], to: url)
            let audio = CapturedAudio(samples: [0.1, 0.2], stopReason: reason, audioURL: url,
                                      storageFailed: reason == .userReleased)
            let outcome = await state.deliverVoiceNote(audio, into: nil)
            guard case .failure = outcome else { return XCTFail("Should flag an incomplete recording") }
            XCTAssertEqual(state.lastVoiceNote, url)
            XCTAssertEqual(board.string(forType: .string), "Existing text")
        }
        let empty = try files.makeURL()
        try Data().write(to: empty)
        let outcome = await state.deliverVoiceNote(CapturedAudio(samples: [], stopReason: .userReleased, audioURL: empty), into: nil)
        guard case .failure = outcome else { return XCTFail("An empty recording must not be copied") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
        XCTAssertEqual(board.string(forType: .string), "Existing text")
    }

    func testOnlyOldVoiceNotesArePruned() throws {
        let old = try files.makeURL()
        let recent = try files.makeURL()
        let unrelated = files.directory.appendingPathComponent("other.wav")
        let folder = try files.makeURL()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for url in [old, recent, unrelated] { try Data().write(to: url) }
        for url in [old, unrelated, folder] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90_000)], ofItemAtPath: url.path)
        }
        files.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        for url in [recent, unrelated, folder] { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testVoiceNotesRespectShortcutConflictsAndTheSavedSettings() throws {
        let state = try makeState()
        XCTAssertEqual(state.settings.voiceNoteHotkey, KeyCombo(keyCode: 60, modifiers: .shift, isModifierOnly: true))
        XCTAssertEqual(state.settings.voiceNoteHotkey.displayName, "Right ⇧")
        XCTAssertTrue(state.voiceNoteShortcutAvailable)
        XCTAssertNil(state.voiceNoteShortcutConflict)
        state.settings.customHotkey = VoiceNoteShortcut.defaultCombo
        state.settings.hotkey = .custom
        XCTAssertFalse(state.voiceNoteShortcutAvailable)
        XCTAssertEqual(state.voiceNoteShortcutConflict?.hasPrefix("Right ⇧ is already your dictation shortcut"), true)

        let leftShift = KeyCombo(keyCode: 56, modifiers: .shift, isModifierOnly: true)
        state.settings.voiceNoteHotkey = leftShift
        XCTAssertTrue(state.voiceNoteShortcutAvailable)
        state.settings.voiceNoteHotkey = AppState.meetingShortcut
        XCTAssertFalse(state.voiceNoteShortcutAvailable)
        XCTAssertEqual(state.voiceNoteShortcutConflict?.contains("meeting recording"), true)

        let optionV = KeyCombo(keyCode: 9, modifiers: .option)
        state.settings.voiceNoteHotkey = optionV
        state.settings.hotkey = .fn
        XCTAssertNil(state.voiceNoteShortcutConflict, "a combination never includes fn")
        state.settings.hotkey = .rightOption
        XCTAssertEqual(state.voiceNoteShortcutConflict?.contains("same modifier as your dictation key, Right ⌥"), true)
        state.settings.voiceNoteHotkey = KeyCombo(keyCode: 9, modifiers: .control)
        XCTAssertNil(state.voiceNoteShortcutConflict)

        let fn = try XCTUnwrap(HotkeyTrigger.fn.presetCombo)
        state.settings.hotkey = .rightCommand
        XCTAssertEqual(state.globeKeyShortcut, HotkeyTrigger.rightCommand.presetCombo)
        state.settings.voiceNoteHotkey = fn
        XCTAssertEqual(state.globeKeyShortcut, fn, "Fn for voice notes is reserved like Fn for dictation")
        state.settings.voiceNotesEnabled = false
        XCTAssertEqual(state.globeKeyShortcut, HotkeyTrigger.rightCommand.presetCombo)

        state.settings.voiceNoteHotkey = leftShift
        state.settings.hotkey = .fn
        XCTAssertEqual(state.globeKeyShortcut, fn)
        let reloaded = try makeState()
        XCTAssertFalse(reloaded.voiceNoteShortcutAvailable)
        XCTAssertEqual(reloaded.settings.voiceNoteHotkey, leftShift)
    }

    func testReleaseWhilePreparingNeverStartsDictationOrChangesTheClipboard() async throws {
        let state = try makeState()
        board.setString("Existing text", forType: .string)
        state.handleVoiceNote(.start)
        XCTAssertTrue(state.isRecordingVoiceNote)
        XCTAssertTrue(state.microphoneControlsLocked)
        state.handleVoiceNote(.release)
        let released = await yieldUntil { !state.microphoneControlsLocked }
        XCTAssertTrue(released)
        XCTAssertFalse(state.isRecordingVoiceNote)
        XCTAssertTrue(state.records.isEmpty)
        XCTAssertEqual(board.string(forType: .string), "Existing text")
    }

    func testVoiceNoteCannotEndAnOngoingDictation() throws {
        let state = try makeState()
        state.holdLiveDictationForTesting(finishing: false)
        state.handleVoiceNote(.start)
        state.handleVoiceNote(.discard)
        state.handleVoiceNote(.release)
        XCTAssertFalse(state.isRecordingVoiceNote)
        XCTAssertTrue(state.microphoneControlsLocked)
    }
}
