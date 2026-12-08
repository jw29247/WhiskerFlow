import XCTest
@testable import WhiskerFlowCore

final class TranscriptionEngineTests: XCTestCase {
    func testCohereTranscribe2IsTheDefaultEngine() {
        XCTAssertEqual(TranscriptionEngineKind.defaultEngine, .cohereTranscribe2)
    }

    func testCohereParakeetAndAppleSpeechAreOfferedInSettings() {
        XCTAssertEqual(TranscriptionEngineKind.selectableCases, [.cohereTranscribe2, .parakeetTDTv3, .appleSpeech])
        XCTAssertEqual(TranscriptionEngineKind.engineForStoredPreferences(rawValue: "appleDictation"), .appleDictation)
    }

    func testStoredWhisperChoicesMoveToTheDefault() {
        for stored in ["whisperKit", "whisperCLI", "something-new", nil] as [String?] {
            XCTAssertEqual(TranscriptionEngineKind.engineForStoredPreferences(rawValue: stored), .cohereTranscribe2)
        }
    }

    func testStoredRemainingEnginesArePreserved() {
        XCTAssertEqual(TranscriptionEngineKind.engineForStoredPreferences(rawValue: "appleSpeech"), .appleSpeech)
        XCTAssertEqual(TranscriptionEngineKind.engineForStoredPreferences(rawValue: "parakeetTDTv3"), .parakeetTDTv3)
        XCTAssertEqual(TranscriptionEngineKind.engineForStoredPreferences(rawValue: "cohereTranscribe2"), .cohereTranscribe2)
    }

    func testOnlyCohereAndParakeetDownloadAModel() {
        XCTAssertEqual(TranscriptionEngineKind.allCases.filter(\.usesDownloadedModel), [.cohereTranscribe2, .parakeetTDTv3])
        XCTAssertEqual(TranscriptionEngineKind.cohereTranscribe2.modelIdentifier, "cohere-transcribe-2.0")
    }

    func testHistoryRecordedWithARemovedEngineStillHasALabel() {
        XCTAssertEqual(TranscriptionEngineKind.displayName(forStored: "whisperKit"), "WhisperKit (removed)")
        XCTAssertEqual(TranscriptionEngineKind.displayName(forStored: "whisperCLI"), "Whisper CLI (removed)")
        XCTAssertEqual(TranscriptionEngineKind.displayName(forStored: "appleSpeech"), "Apple Speech (built-in)")
    }

    func testOnDeviceRefusalExplainsWhyAppleSpeechWasNotUsed() {
        XCTAssertEqual(
            TranscriptionError.onDeviceRecognitionUnavailable.localizedDescription,
            "Apple Speech can't recognise this language on this Mac without sending audio to Apple, "
                + "so WhiskerFlow didn't use it."
        )
    }

    func testRecognizerHintsHaveNoWhisperSwitch() {
        let hints = RecognizerHints(terms: ["Atlas"], appleSpeech: true, parakeet: false)
        XCTAssertEqual(hints.terms(for: .appleSpeech), ["Atlas"])
        XCTAssertEqual(hints.terms(for: .parakeetTDTv3), [])
    }

    func testCohereGetsNoRecognizerHints() {
        let hints = RecognizerHints(terms: ["Atlas"], appleSpeech: true, parakeet: true)
        XCTAssertEqual(hints.terms(for: .cohereTranscribe2), [])
    }
}
