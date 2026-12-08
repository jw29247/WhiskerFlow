import FluidAudio
import WhiskerFlowCore
import XCTest
@testable import WhiskerFlow

final class CohereTranscribeEngineTests: XCTestCase {
    func testStoredLanguageCodesMapToCohereLanguages() throws {
        XCTAssertNil(try CohereTranscribeEngine.cohereLanguage(for: nil))
        XCTAssertNil(try CohereTranscribeEngine.cohereLanguage(for: "auto"))
        XCTAssertEqual(try CohereTranscribeEngine.cohereLanguage(for: "en"), .english)
        XCTAssertEqual(try CohereTranscribeEngine.cohereLanguage(for: "pt-BR"), .portuguese)
        XCTAssertEqual(try CohereTranscribeEngine.cohereLanguage(for: "zh-CN"), .chinese)
        XCTAssertEqual(try CohereTranscribeEngine.cohereLanguage(for: "ja-JP"), .japanese)
    }

    /// A language the model doesn't know fails instead of being decoded as
    /// confident text in the wrong language.
    func testLanguageCohereDoesNotSpeakFails() {
        XCTAssertThrowsError(try CohereTranscribeEngine.cohereLanguage(for: "sv")) { error in
            XCTAssertEqual(error as? TranscriptionError, .underlying("Cohere Transcribe 2.0 doesn't recognise Swedish."))
        }
    }

    /// The first-run download is about 4.3 GB. A dictation during it fails at
    /// once (so Apple Speech can take over) instead of waiting minutes, and it
    /// starts the download if nothing has yet.
    func testDictationDuringTheFirstDownloadFailsAtOnceAndStartsTheDownload() async throws {
        let loads = LoadCounter()
        let engine = CohereTranscribeEngine(
            loadModels: {
                await loads.increment()
                throw CancellationError()
            },
            modelIsDownloaded: { false }
        )
        let request = TranscriptionRequest(audioURL: URL(fileURLWithPath: "/nonexistent.wav"), language: "en")
        do {
            _ = try await engine.transcribe(request)
            XCTFail("A dictation must not wait for the download")
        } catch {
            XCTAssertEqual(error as? TranscriptionError, .modelUnavailable("Cohere Transcribe 2.0"))
        }
        // The download starts in the background; give it up to 10 s.
        var waited = 0
        while await loads.count == 0, waited < 1_000 {
            try await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        let count = await loads.count
        XCTAssertEqual(count, 1)
    }
}

private actor LoadCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
