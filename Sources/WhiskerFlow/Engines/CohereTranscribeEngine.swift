import CoreML
import FluidAudio
import Foundation
import WhiskerFlowAppSupport
import WhiskerFlowCore

/// On-device recognition with Cohere Transcribe 2.0 (2B parameters, FP16)
/// through FluidAudio's Core ML port.
///
/// Built like `ParakeetTDTv3Engine`: one shared model load, decodes that are
/// time-boxed and admitted one at a time, and a warm-up decode while the user
/// is still speaking. The encoder always runs a full 35 s window, so a short
/// dictation costs about as much as a 30-second one.
actor CohereTranscribeEngine {
    static let model: CohereAsrConfig.Model = .transcribe2
    /// Clean drops fillers, false starts and stutters, which suits dictation;
    /// verbatim keeps them.
    static let transcriptMode: CohereAsrConfig.TranscriptMode = .clean

    private let pipeline = CoherePipeline()
    private var models: CoherePipeline.LoadedModels?
    private var preparation: (id: UUID, task: Task<CoherePipeline.LoadedModels, Error>)?
    /// The warm-up decode in flight. Never runs alongside a real decode.
    private var backgroundInference: (id: UUID, task: Task<Void, Never>)?
    private var activeDecodes = 0
    /// One second of silence: the encoder still runs its full window.
    private static let warmUpSamples = [Float](repeating: 0, count: CohereAsrConfig.sampleRate)
    /// A wedged Core ML prediction never returns; see `ParakeetTDTv3Engine.decodeGate`.
    private let decodeGate = ModelDecodeGate()
    private let preparationWait: TimeInterval
    private let preparationSleep: DeadlineSleep
    private let loadModels: @Sendable () async throws -> CoherePipeline.LoadedModels
    private let modelIsDownloaded: @Sendable () -> Bool

    /// Download and compile progress for the setup screen. Observation only.
    static let downloadProgress = ModelProgressRelay()

    /// Where FluidAudio keeps the model: Application Support/FluidAudio/Models/
    /// cohere-transcribe-2.0/f16, beside Parakeet's.
    static var modelDirectory: URL { MLModelConfigurationUtils.defaultModelsDirectory(for: model.repo) }

    /// Whether the first-run download has already finished on this Mac. An
    /// interrupted download leaves `*.partial` files behind, which doesn't count.
    static var isModelDownloaded: Bool {
        let fileManager = FileManager.default
        let directory = modelDirectory
        let required = ModelNames.CohereTranscribe.requiredModels
        guard required.allSatisfy({ fileManager.fileExists(atPath: directory.appendingPathComponent($0).path) }),
              let contents = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil) else { return false }
        for case let url as URL in contents where url.pathExtension == "partial" { return false }
        return true
    }

    init(
        preparationWait: TimeInterval = DecodeTimeoutPolicy.modelPreparationWait,
        preparationSleep: @escaping DeadlineSleep = systemDeadlineSleep,
        loadModels: @escaping @Sendable () async throws -> CoherePipeline.LoadedModels = {
            try await CohereTranscribeEngine.downloadAndLoad()
        },
        modelIsDownloaded: @escaping @Sendable () -> Bool = { CohereTranscribeEngine.isModelDownloaded }
    ) {
        self.preparationWait = preparationWait
        self.preparationSleep = preparationSleep
        self.loadModels = loadModels
        self.modelIsDownloaded = modelIsDownloaded
    }

    /// Downloads the model once, then loads it on the CPU and Neural Engine
    /// (FluidAudio's default: on the GPU the encoder costs about 10 GB more).
    static func downloadAndLoad() async throws -> CoherePipeline.LoadedModels {
        let directory = modelDirectory
        if !isModelDownloaded {
            // FluidAudio reports a repo download as 0–0.5 (it reserves the rest
            // for compiling, which `loadModels` below does without reporting).
            try await ModelHub.download(model.repo, to: MLModelConfigurationUtils.defaultModelsDirectory()) { progress in
                downloadProgress.report(DownloadProgress(
                    fractionCompleted: min(1, progress.fractionCompleted * 2), phase: progress.phase))
            }
        }
        // The first load compiles the models for this Mac's Neural Engine.
        downloadProgress.report(DownloadProgress(fractionCompleted: 0, phase: .compiling(modelName: "cohere-transcribe-2.0")))
        return try await CoherePipeline.loadModels(
            encoderDir: directory, decoderDir: directory, vocabDir: directory, model: model)
    }

    /// Loads the model, sharing a load already in flight: a first dictation can
    /// arrive while the launch warm-up is still loading.
    @discardableResult
    func prepare() async throws -> CoherePipeline.LoadedModels {
        if let models { return models }
        let task: Task<CoherePipeline.LoadedModels, Error>
        let preparationID: UUID
        if let preparation {
            task = preparation.task
            preparationID = preparation.id
        } else {
            preparationID = UUID()
            let loader = loadModels
            task = Task { try await loader() }
            preparation = (preparationID, task)
        }

        do {
            let loaded = try await task.value
            // After `unload()` this load is used once and not kept.
            if preparation?.id == preparationID {
                preparation = nil
                models = loaded
            }
            return loaded
        } catch {
            if preparation?.id == preparationID { preparation = nil }
            throw TranscriptionError.modelUnavailable(TranscriptionEngineKind.cohereTranscribe2.modelName)
        }
    }

    /// Releases the model (about 4 GB resident) when another engine is chosen.
    /// A decode in progress keeps its own reference and finishes.
    func unload() {
        models = nil
        preparation = nil
    }

    /// Wakes the Neural Engine at key press so the release-time decode doesn't
    /// pay a cold start. No-op until the model is loaded.
    func warmUpInference() {
        guard let models, backgroundInference == nil, activeDecodes == 0 else { return }
        let id = UUID()
        let gate = decodeGate
        let pipeline = pipeline
        let task = Task { [weak self] in
            _ = try? await gate.run(seconds: DecodeTimeoutPolicy.timeout(forAudioSeconds: Double(CohereAsrConfig.maxAudioSeconds))) {
                try await pipeline.transcribe(audio: Self.warmUpSamples, models: models, language: .english,
                                              transcriptMode: Self.transcriptMode)
            }
            await self?.finishBackgroundInference(id)
        }
        backgroundInference = (id, task)
    }

    private func finishBackgroundInference(_ id: UUID) {
        if backgroundInference?.id == id { backgroundInference = nil }
    }

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        let language = try Self.cohereLanguage(for: request.language)
        let models = try await preparedModels()
        await backgroundInference?.task.value
        activeDecodes += 1
        defer { activeDecodes -= 1 }
        do {
            try Task.checkCancellation()
            let samples = try AudioConverter().resampleAudioFile(request.audioURL)
            let seconds = Double(samples.count) / Double(CohereAsrConfig.sampleRate)
            let pipeline = pipeline
            let decoded = try await decode(seconds: DecodeTimeoutPolicy.longFormTimeout(forAudioSeconds: seconds)) {
                try await pipeline.transcribeLong(audio: samples, models: models, language: language,
                                                  transcriptMode: Self.transcriptMode)
            }
            try Task.checkCancellation()
            let text = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw TranscriptionError.emptyTranscript }
            // FluidAudio 0.18.6 has no word timings for Cohere; dictation doesn't need them.
            return TranscriptionResult(text: text.plainTranscriptText, language: request.language, duration: seconds)
        } catch let error as TranscriptionError {
            throw error
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        } catch {
            throw TranscriptionError.underlying(error.localizedDescription)
        }
    }

    /// The model's language for a stored code ("en", "pt-BR", "zh-CN"), or nil
    /// to let it detect. A language it doesn't know fails rather than come back
    /// as confident text in the wrong language.
    static func cohereLanguage(for code: String?) throws -> CohereAsrConfig.Language? {
        guard let code, code.lowercased() != "auto" else { return nil }
        let base = String(code.lowercased().prefix { $0 != "-" && $0 != "_" })
        guard let language = CohereAsrConfig.Language(rawValue: base) else {
            let name = Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
            throw TranscriptionError.underlying("Cohere Transcribe 2.0 doesn't recognise \(name).")
        }
        return language
    }

    /// Bounded wait for the model to load. While the first-run download (about
    /// 4.3 GB) is still going, fails at once so the caller falls back instead of
    /// waiting minutes for each dictation; the download keeps going.
    private func preparedModels() async throws -> CoherePipeline.LoadedModels {
        if let models { return models }
        guard modelIsDownloaded() else {
            if preparation == nil { Task { try? await self.prepare() } }
            throw TranscriptionError.modelUnavailable(TranscriptionEngineKind.cohereTranscribe2.modelName)
        }
        do {
            return try await withAbandoningDeadline(seconds: preparationWait, sleep: preparationSleep) {
                try await self.prepare()
            }
        } catch AsyncTimeoutError.timedOut {
            throw TranscriptionError.timedOut(seconds: Int(preparationWait))
        } catch is CancellationError {
            throw TranscriptionError.cancelled
        }
    }

    private func decode<T: Sendable>(
        seconds: Double,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        do {
            return try await decodeGate.run(
                seconds: seconds, waitingUpTo: DecodeTimeoutPolicy.gateQueueWait, operation: operation)
        } catch AsyncTimeoutError.timedOut {
            throw TranscriptionError.timedOut(seconds: Int(seconds))
        } catch ModelDecodeGateError.occupied {
            throw TranscriptionError.underlying(
                "The previous local transcription is still finishing. The recording is saved and will retry."
            )
        }
    }
}
