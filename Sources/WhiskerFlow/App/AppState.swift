import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import Logging
import Observation
import WhiskerFlowAppSupport
import WhiskerFlowCore

enum AppStatus: Equatable {
    case idle
    case preparingMic
    case recording
    case transcribing
    case delivering
    case success(String)
    case failure(String)

    var isBusy: Bool {
        switch self {
        case .preparingMic, .recording, .transcribing: return true
        case .idle, .delivering, .success, .failure: return false
        }
    }
}

extension AppStatus {
    var diagnosticName: String {
        switch self {
        case .idle: return "idle"
        case .preparingMic: return "preparing"
        case .recording: return "recording"
        case .transcribing: return "transcribing"
        case .delivering: return "delivering"
        case .success: return "success"
        case .failure: return "failure"
        }
    }

    var hudNotificationMessage: String? {
        if self == .delivering { return "Pasting…" }
        guard case .success(let message) = self else { return nil }
        return message
    }

    var hudFailureMessage: String? {
        guard case .failure(let message) = self else { return nil }
        return message
    }
}

enum ModelState: Equatable {
    case unloaded
    case preparing
    case ready
    case failed(String)
}

@MainActor
@Observable
final class AppState {
    private struct TranscriptionJobConfiguration {
        let engine: TranscriptionEngineKind
        let language: String?
        /// Which recogniser hears the chosen language, and whether it's translated.
        var languagePlan = DictationLanguagePlan(language: "en", translateToEnglish: false)
        let vocabulary: Vocabulary
        let formatting: FormattingOptions
        let allowAppleFallback: Bool
        let delivery: DeliveryMode
        let playSounds: Bool
        /// Resolved from the app at key press; a browser's tab can refine it at release.
        var writing = WritingStyleResolution(category: .other, tone: .formal, source: .fallback)
        var recognizeCorrections = false
        var cleanupModel: CleanupModel?
        var cleanupVariety: CleanupEnglishVariety = .british
        var hints: RecognizerHints = .none
        var purpose: AssistantController.CapturePurpose = .dictation
        var quickKind: AssistantRecordKind = .note
        var clientReference: String?
        var accountIdentity: String?
        /// Retries re-transcribe old audio in the background, long after its paste
        /// target is gone: they only update History and never paste or copy.
        var deliversText = true
        /// The capture never cleared the audibility floor, so a recognizer that
        /// also finds no words means nothing was said: discard it rather than
        /// file a failure that no retry can ever recover.
        var discardsWithoutSpeech = false
        /// Set when a toggle recording stopped itself: nobody may be at the
        /// keyboard, so the text goes to History and is never pasted.
        var autoStop: ToggleAutoStop?

        /// Kept on the History record, so a retry finishes an assistant capture.
        var captureIntent: TranscriptCaptureIntent? {
            switch purpose {
            case .dictation: return nil
            case .quickCapture:
                return TranscriptCaptureIntent(purpose: .quickCapture, quickKind: quickKind, clientReference: clientReference)
            case .selectionInstruction: return TranscriptCaptureIntent(purpose: .selectionInstruction)
            }
        }
    }

    /// Upper bound on how long quitting waits for a transcript to finish saving.
    /// A release-time decode can take far longer on a slow Mac; its record is
    /// already saved as transcribing, and the next launch marks it for retry.
    private static let shutdownDrainSeconds: TimeInterval = 5

    var records: [TranscriptRecord] = []
    var selectedRecordID: TranscriptRecord.ID?
    var status: AppStatus = .idle {
        didSet {
            lifecycleLogger.info("Dictation state changed", metadata: ["event": "state_changed", "state": "\(status.diagnosticName)", "session": "\(latestRecordingSessionID?.uuidString ?? "")", "recording": "\(isRecording)", "transcribing": "\(isTranscribing)"])
        }
    }
    var isRecording = false { didSet { automaticCorrections.setBusy(isRecording || isTranscribing) } }
    var isTranscribing = false { didSet { automaticCorrections.setBusy(isRecording || isTranscribing) } }
    var audioLevel: Float = 0
    /// Rolling verdict on the live input, surfaced as a HUD warning.
    var signalQuality: AudioSignalQuality = .unknown
    /// Live transcript shown in the HUD while streaming dictation is active.
    var liveText = ""
    var recordingStartedAt: Date?
    var modelState: ModelState = .unloaded
    var hasAccessibilityPermission = false
    private(set) var hasGlobeKeyConflict = false
    /// Another app's Secure Event Input is hiding the shortcut from WhiskerFlow.
    var isShortcutPausedBySecureInput = false
    private var secureInputHeldElsewhere = false
    private var secureInputMonitor: SecureInputMonitor?
    var devices: [AudioInputDescriptor] = []
    var lastError: String?
    var searchText = ""
    /// The latest automatic Dictionary addition, offered for Undo.
    var dictionaryNotice: DictionaryNotice?
    var meetingModelState: ModelState = .unloaded
    /// First-run download progress of the dictation model, for setup.
    var modelDownload = ModelDownloadStatus()
    let onboarding: OnboardingController
    /// Routes a practice dictation into setup's own text field; nil in tests
    /// that inject their own delivery service.
    let practiceDelivery: InAppPracticeDelivery?

    var settings: AppSettings

    private let logger = Logging.Logger(
        label: "agency.thatworks.WhiskerFlow.AppState"
    )
    private let lifecycleLogger = Logging.Logger(label: "agency.thatworks.WhiskerFlow.DictationLifecycle")
    private let store: TranscriptStore
    private let transcription: TranscriptionService
    private let meetingCapture: MeetingCaptureCoordinator
    private let atlasAuthSession = AtlasAuthSession()
    private let live: LiveDictationSession
    private let mediaPauser = DictationMediaPauser()
    let translator = DictationTranslator()
    /// Why the last dictation wasn't translated (a language still to download).
    var translationNotice: String?
    private var devicePrepareTask: Task<Void, Never>?
    private let recordingCoordinator = RecordingCoordinator()
    private var pasteService: any TextDeliveryService
    private let voiceNotePasteService: PasteService
    private var voiceNoteSession: UUID?
    var isRecordingVoiceNote: Bool { voiceNoteSession != nil }
    var voiceNoteShortcutAvailable: Bool {
        settings.voiceNotesEnabled && voiceNoteShortcutConflict == nil
    }
    /// Why the voice note shortcut can't be used: another WhiskerFlow
    /// shortcut already has the same key. Dictation and the fixed shortcuts win.
    var voiceNoteShortcutConflict: String? {
        let combo = settings.voiceNoteHotkey
        let dictation = settings.activeHotkeyCombo
        if combo == dictation {
            return "\(combo.displayName) is already your dictation shortcut. Choose a different key for voice notes or for dictation."
        }
        let fixed: [(KeyCombo, String)] = [
            (Self.meetingShortcut, "starts and stops meeting recording"),
            (Self.bookmarkShortcut, "bookmarks a meeting"),
            (Self.selectionShortcut, "gives the Assistant an instruction for selected text"),
            (Self.quickCaptureShortcut, "captures an Assistant draft")
        ]
        if let use = fixed.first(where: { $0.0 == combo })?.1 {
            return "\(combo.displayName) already \(use). Choose a different key for voice notes."
        }
        // Holding a modifier-only dictation key starts dictation at once, so
        // a combination that needs the same modifier can start it instead.
        if dictation.isModifierOnly, !dictation.modifiers.isEmpty, !combo.isModifierOnly,
           combo.modifiers.contains(dictation.modifiers) {
            return "\(combo.displayName) uses the same modifier as your dictation key, \(dictation.displayName), so it can start dictation instead. Choose a voice note key without that modifier, or a different dictation key."
        }
        return nil
    }
    private(set) var lastVoiceNote: URL?
    var lastPasteReceipt: PasteDeliveryReceipt?
    var assistantVoiceInstruction = ""
    var meetingAssistant: MeetingAssistantController { meetingCapture.assistant }
    private var correctionEditBaselines: [UUID: String] = [:]
    /// What the latest paste or History edit added to the Dictionary.
    private var learnedBySession: [UUID: [DictionaryChange]] = [:]
    private var assessedPairsBySession: [UUID: [DictionaryPair]] = [:]
    let automaticCorrections = AutomaticCorrectionLearner()
    let assistant: AssistantController
    let dictionary: DictionaryStore
    let insights: InsightsStore
    /// The company board in Atlas: daily counts go up, everyone's come back.
    let leaderboard: LeaderboardController
    /// Recomputed when a dictation is recorded, on reset and on a typing-speed change.
    private(set) var insightsSummary = InsightsSummary(buckets: [], recentSamples: [])
    /// The latest dictation's Insights update, readable so tests can await it.
    private(set) var insightRecording: Task<Void, Never>?
    /// With history off, the last transcript stays in memory for a few minutes
    /// so Copy keeps working. It is never written to disk.
    private(set) var ephemeralTranscript: TranscriptRecord?
    private var ephemeralTranscriptExpiry: Task<Void, Never>?
    private var retentionPruneTask: Task<Void, Never>?
    nonisolated static let ephemeralTranscriptLifetimeSeconds: UInt64 = 10 * 60
    private let correctionMonitor = PasteCorrectionMonitor()
    private let soundService = SoundService()
    let microphonePermission: MicrophonePermissionController
    let sharedVocabulary: SharedVocabularyService
    private var hotkeyMonitor: HotkeyMonitor?
    private let globeKeyShortcutOverride = GlobeKeyShortcutOverride()
    private var assistantHotkeyMonitors: [HotkeyMonitor] = []
    private var assistantShortcutActive = false
    static let selectionShortcut = KeyCombo(keyCode: 14, modifiers: [.command, .option, .shift])
    static let quickCaptureShortcut = KeyCombo(keyCode: 45, modifiers: [.command, .option, .shift])
    static let bookmarkShortcut = KeyCombo(keyCode: 11, modifiers: [.command, .option, .shift])
    /// ⌥⇧⌘R, the same as the "Toggle Meeting Capture" menu command.
    static let meetingShortcut = KeyCombo(keyCode: 15, modifiers: [.command, .option, .shift])
    private var hotKeyRegistrar: CarbonHotKeyRegistrar?
    private var registeredShortcuts: RegisteredShortcutController?
    private var meetingShortcutPresses = ShortcutPressDeduplicator()
    private var meetingCoachHUD: MeetingCoachHUDController?
    private var callPromptHUD: CallPromptHUDController?
    private var hudController: RecordingHUDController?
    private var audioDeviceMonitor: AudioDeviceChangeMonitor?
    private var deviceRefreshTask: Task<Void, Never>?
    private var warmUpTask: Task<Void, Never>?
    let cleanup = CleanupService()
    private var meetingWarmUpTask: Task<Void, Never>?
    private let pendingPersistWork = PendingWorkTracker()
    /// An injected history outside the UI preview: a test. It never touches
    /// the user's meetings, Cleanup model or Atlas.
    private let isTestFixture: Bool
    private var hasStarted = false
    private var recordingIntentActive = false
    private var pasteTargetApplication: NSRunningApplication?
    /// The browser-tab read for the current recording. Accessibility IPC can be
    /// slow, so it runs beside the recording and is applied at formatting time.
    private var websiteLookup: Task<AppContext, Never>?
    /// How the latest dictation was written, shown on the Dictate screen.
    var lastWritingStyle: DictationStyleReceipt?
    private var activeTranscriptionIDs: Set<UUID> = []
    private var latestRecordingSessionID: UUID?
    private var latestDeliveryID: UUID?
    /// The shutdown-drain token each in-flight finish holds. Non-empty while a
    /// dictation is still finishing, which keeps background retries off the status.
    private var finishWorkTokens: [UUID: UUID] = [:]
    /// Readable so tests can await a Retry All instead of polling.
    private(set) var retryAllTask: Task<Void, Never>?
    private var meetingStorageTask: Task<Void, Never>?
    /// Cached Keychain state. Views and the hotkey path read these instead of the
    /// Keychain, which can block the main thread on a slow securityd or an ACL
    /// prompt; see `refreshAtlasAccountCache()`.
    private var atlasTokenAvailable = false
    private var atlasAccountIdentity: String?
    private var activeRecordingConfiguration: TranscriptionJobConfiguration?
    /// Whether the most recent recording streamed live (vs. file-based capture).
    private var signalAssessor = AudioSignalAssessor()
    /// Toggle recordings only. The level callback just sets the flag; a
    /// once-a-second check reads it (see `startToggleLimits`).
    @ObservationIgnored private var toggleLimits: ToggleRecordingLimits?
    @ObservationIgnored private var toggleSpeechHeard = false
    @ObservationIgnored private var toggleLimitsTask: Task<Void, Never>?
    /// Why the latest toggle recording stopped by itself, for the Dictate screen.
    var autoStopNotice: AutoStopNotice?
    /// Keeps App Nap off while the hotkey is armed. A menu-bar utility with no
    /// visible window is otherwise napped: its queues are throttled and its
    /// priority lowered, which delays the first hotkey press after idle.
    private var hotkeyReadinessActivity: NSObjectProtocol?
    /// Held from hotkey press until the transcript is delivered, so timers and
    /// I/O on the capture, decode and paste path are not coalesced.
    private var dictationActivity: NSObjectProtocol?
    private var dictationWarmUpTask: Task<Void, Never>?
    /// Neural Engine state decays within seconds; re-warm during long holds.
    private static let dictationWarmUpInterval: UInt64 = 4_000_000_000
    var isSigningInToAtlas = false
    var atlasSignInError: String?
    var atlasSignInConfirmation: String?
    /// Why the last sign-out didn't happen.
    var atlasSignOutError: String?

    init(
        settings: AppSettings? = nil,
        store: TranscriptStore? = nil,
        dictionaryStore: DictionaryStore? = nil,
        insightsStore: InsightsStore? = nil,
        microphonePermission: MicrophonePermissionController? = nil,
        pasteService: (any TextDeliveryService)? = nil,
        voiceNotePasteService: PasteService? = nil,
        onboardingStore: (any OnboardingProgressStoring)? = nil,
        transcription: TranscriptionService? = nil,
        correctionAssessor: ((CorrectionEdit) async throws -> [VocabularyCorrection])? = nil
    ) {
        let resolvedSettings = settings ?? AppSettings()
        let resolvedMicrophonePermission = microphonePermission ?? MicrophonePermissionController(
            provider: AVCaptureMicrophoneAuthorizationProvider()
        )
        let transcription = transcription ?? TranscriptionService()
        self.settings = resolvedSettings
        self.store = store ?? .defaultStore()
        self.assistant = store == nil && !UIPreview.isEnabled ? .defaultStore() : AssistantController()
        self.dictionary = dictionaryStore ?? (store == nil
            ? .defaultStore(legacyVocabulary: resolvedSettings.vocabulary)
            : DictionaryStore(legacyVocabulary: resolvedSettings.vocabulary))
        // An injected history (tests, UI preview) never writes the real Insights.
        self.insights = insightsStore ?? (store == nil && !UIPreview.isEnabled ? .defaultStore() : .temporaryStore())
        self.microphonePermission = resolvedMicrophonePermission
        self.transcription = transcription
        let atlasTokenStore = resolvedSettings.atlasTokenStore
        isTestFixture = store != nil && !UIPreview.isEnabled
        // Tests keep meeting recordings in a temporary folder and never reach Atlas.
        let meetingTestRoot = isTestFixture
            ? FileManager.default.temporaryDirectory.appendingPathComponent("WhiskerFlowMeetings-\(UUID().uuidString)")
            : nil
        self.meetingCapture = MeetingCaptureCoordinator(
            settings: resolvedSettings,
            microphonePermission: resolvedMicrophonePermission,
            transcription: transcription,
            store: meetingTestRoot.map {
                EncryptedMeetingChunkStore(rootURL: $0.appendingPathComponent("MeetingRecordings", isDirectory: true),
                                           keyProvider: FixedMeetingChunkKeyProvider(key: SymmetricKey(size: .bits256)))
            },
            clientProvider: meetingTestRoot.map { _ in { nil } },
            // Tests and the UI preview must never read or write the user's meetings.
            library: store == nil && !UIPreview.isEnabled ? .production() : .ephemeral(),
            assistant: store == nil && !UIPreview.isEnabled ? nil : MeetingAssistantController(
                rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("WhiskerFlowAssistant-\(UUID().uuidString)")),
            // The same Keychain item as the settings, so a sign-out reaches both.
            tokenReader: { atlasTokenStore.read() },
            diskStateReader: meetingTestRoot.map { root in { MeetingCaptureCoordinator.readLocalDiskState(root: root) } }
                ?? { MeetingCaptureCoordinator.readLocalDiskState() }
        )
        let insights = self.insights
        // Tests and the UI preview never report to Atlas.
        let reportsUsage = store == nil && !UIPreview.isEnabled
        self.leaderboard = LeaderboardController(
            client: { [resolvedSettings] in
                guard reportsUsage, !resolvedSettings.atlasDeviceToken.isEmpty,
                      let url = URL(string: resolvedSettings.atlasBaseURL), url.scheme == "https" else { return nil }
                return LeaderboardAtlasClient(baseURL: url, token: resolvedSettings.atlasDeviceToken)
            },
            usageDays: { tally in LeaderboardReport.days(buckets: insights.buckets, meetings: tally) },
            defaults: resolvedSettings.userDefaults
        )
        self.sharedVocabulary = SharedVocabularyService(client: { [resolvedSettings] in
            guard reportsUsage, !resolvedSettings.atlasDeviceToken.isEmpty,
                  let url = URL(string: resolvedSettings.atlasBaseURL), url.scheme == "https" else { return nil }
            return GlossaryAtlasClient(baseURL: url, token: resolvedSettings.atlasDeviceToken)
        }, cacheURL: reportsUsage ? SharedVocabularyService.defaultCacheURL
            // Sign-out deletes this file: tests and the preview keep their own.
            : FileManager.default.temporaryDirectory.appendingPathComponent("WhiskerFlowGlossary-\(UUID().uuidString).json"))
        self.live = LiveDictationSession(transcription: transcription)
        enforcesAtlasSignIn = reportsUsage
        var defaultPasteService = PasteService()
        defaultPasteService.correctionMonitor = correctionMonitor
        self.voiceNotePasteService = voiceNotePasteService ?? defaultPasteService
        if let pasteService {
            self.pasteService = pasteService
            practiceDelivery = nil
        } else {
            let router = InAppPracticeDelivery(base: defaultPasteService)
            self.pasteService = router
            practiceDelivery = router
        }
        // The settings' defaults: `.standard` in the app, a test's own suite in tests.
        onboarding = OnboardingController(store: onboardingStore ?? UserDefaultsOnboardingStore(defaults: resolvedSettings.userDefaults))
        if (store == nil && !UIPreview.isEnabled) || UIPreview.mode == "coach" {
            meetingCoachHUD = MeetingCoachHUDController(controller: meetingCapture.assistant, appState: self)
        }
        if (store == nil && !UIPreview.isEnabled) || UIPreview.mode == "call-prompt" || UIPreview.mode.hasPrefix("recording-notice") {
            callPromptHUD = CallPromptHUDController(appState: self)
        }
        applyCoachSettings()
        // Until the Keychain proves otherwise, the account is the one the
        // assistant state was last saved for.
        atlasAccountIdentity = assistant.saved.accountIdentity
        refreshAtlasAccountCache()
        assistant.accountIdentityProvider = { [weak self] in self?.atlasAccountIdentity }
        meetingCapture.assistant.accountIdentityProvider = assistant.accountIdentityProvider
        // After an explicit sign-out only: a token that merely can't be read
        // (locked Keychain, busy securityd) must not cost the user a meeting.
        meetingCapture.requiresSignIn = { [weak self] in self?.settings.signedOutOfAtlas ?? false }
        meetingCapture.library.onRecordingFinished = { [weak self] startedAt, durationMs in
            self?.leaderboard.recordMeeting(startedAt: startedAt, durationMs: durationMs)
        }
        if store == nil && !UIPreview.isEnabled { assistant.synchronizeAccount() }
        assistant.requestTransport = { [weak self] in
            guard let self, !UIPreview.isEnabled, !self.isTestFixture, !self.settings.atlasDeviceToken.isEmpty,
                  let url = URL(string: self.settings.atlasBaseURL) else { throw AssistantError.message("Connect Atlas in Meeting setup first.") }
            return AssistantAtlasClient(baseURL: url, token: self.settings.atlasDeviceToken)
        }
        meetingCapture.assistant.bookmarkSync = { [weak self] request in
            guard let self else { throw AssistantError.message("Assistant is unavailable.") }
            guard !self.earlierSignInMeetings.contains(request.localSessionID) else {
                throw AssistantError.message("Recorded under an earlier Atlas sign-in, so this stays on this Mac.")
            }
            var args: [String: Any] = ["requestId": request.requestID.uuidString, "meetingReference": request.meetingReference,
                                       "offsetMs": request.elapsedMilliseconds]
            if let label = request.label { args["label"] = label }
            let row = try await self.assistant.call("addBookmark", args)
            guard let reference = row["bookmarkReference"] as? String else { throw AssistantError.message("Atlas returned an invalid bookmark receipt.") }
            return reference
        }
        // Atlas has no note tool: typed notes travel as labelled bookmarks.
        meetingCapture.library.noteSync = meetingCapture.assistant.bookmarkSync
        meetingCapture.library.retention = { [weak resolvedSettings] in
            resolvedSettings?.meetingTranscriptRetention ?? .defaultValue
        }
        correctionMonitor.isEnabled = { [weak self] in
            guard let self else { return false }
            return self.settings.cleanupEnabled && self.settings.rememberCorrections && !UIPreview.isEnabled
        }
        correctionMonitor.onEdit = { [weak self] original, edited, sessionID, application in
            self?.automaticCorrections.enqueue(original: original, edited: edited, sessionID: sessionID, application: application)
        }
        automaticCorrections.assess = correctionAssessor ?? { [weak self] edit in
            guard let self else { throw CancellationError() }
            return try await self.cleanup.assess(edit)
        }
        automaticCorrections.onValidated = { [weak self] edit, approved in self?.applyValidatedCorrections(edit, approved: approved) }
        automaticCorrections.configure(enabled: self.settings.cleanupEnabled && self.settings.rememberCorrections)
        live.onLevel = { [weak self] level, peak in
            guard let self else { return }
            audioLevel = level
            guard isRecording else { return }
            signalAssessor.ingest(level: level, peak: peak)
            if toggleLimits != nil, level >= ToggleRecordingLimits.speechLevel { toggleSpeechHeard = true }
            // Per-buffer writes would re-run the HUD's show/layout on every buffer.
            if signalQuality != signalAssessor.quality { signalQuality = signalAssessor.quality }
        }
        live.onPartial = { [weak self] text in self?.liveText = text }
        if store == nil && !UIPreview.isEnabled {
            for (engine, relay) in [(TranscriptionEngineKind.parakeetTDTv3, ParakeetTDTv3Engine.downloadProgress),
                                    (.cohereTranscribe2, CohereTranscribeEngine.downloadProgress)] {
                relay.setHandler { [weak self] fraction, startsNew, compiling in
                    Task { @MainActor [weak self] in
                        // Only the dictation model's load drives the setup screen;
                        // Parakeet also loads for meetings.
                        guard let self, self.modelDownload.tracker != nil, self.modelDownload.engine == engine else { return }
                        self.modelDownload.tracker?.ingest(fraction: fraction, startsNewOperation: startsNew)
                        if self.modelDownload.isCompiling != compiling { self.modelDownload.isCompiling = compiling }
                    }
                }
            }
        }
        live.onConfigurationChange = { [weak self] in self?.handleAudioConfigurationChange() }
    }

    // MARK: - Derived state

    var statusMessage: String {
        switch status {
        case .idle:
            switch modelState {
            case .preparing: return "Preparing \(settings.engine.displayName.lowercased())…"
            case .failed(let message): return message
            default: return "Hold \(settings.hotkeyDisplayName) to dictate"
            }
        case .preparingMic: return "Preparing microphone…"
        case .recording: return isRecordingVoiceNote ? "Recording voice note…" : "Recording…"
        case .transcribing: return "Transcribing…"
        case .delivering: return "Pasting…"
        case .success(let message): return message
        case .failure(let message): return message
        }
    }

    var hudPresentation: FloatingHUDPresentation {
        FloatingHUDPresentation.current(
            isRecording: isRecording,
            isTranscribing: isTranscribing,
            successMessage: status.hudNotificationMessage,
            failureMessage: status.hudFailureMessage
        )
    }

    var retryQueue: [TranscriptRecord] {
        records.filter { $0.status.isFailed }
    }

    var filteredRecords: [TranscriptRecord] {
        records.matching(searchText)
    }

    var selectedRecord: TranscriptRecord? {
        guard let selectedRecordID else { return records.first }
        return records.first { $0.id == selectedRecordID }
    }

    var latestTranscript: TranscriptRecord? {
        records.first { $0.status == .transcribed } ?? ephemeralTranscript
    }

    /// The newest successful transcripts, or the in-memory one with history off.
    func recentTranscripts(limit: Int) -> [TranscriptRecord] {
        let saved = Array(records.lazy.filter { $0.status == .transcribed }.prefix(limit))
        if saved.isEmpty, let ephemeralTranscript { return [ephemeralTranscript] }
        return saved
    }

    var recordingElapsed: TimeInterval {
        guard let recordingStartedAt else { return 0 }
        return Date().timeIntervalSince(recordingStartedAt)
    }

    var microphoneControlsLocked: Bool {
        recordingCoordinator.phase.controlsAreLocked
    }

    var hasMicrophonePermission: Bool {
        microphonePermission.isGranted
    }

    var microphonePermissionDetail: String {
        microphonePermission.detail
    }

  var meetingStatus: MeetingMenuBarStatus { UIPreview.isEnabled ? (UIPreview.isRecordingMeeting ? .recording : .covered) : meetingCapture.status }
  var latestAtlasMeetingURL: URL? {
    guard !UIPreview.isEnabled, let id = meetingCapture.lastAtlasMeetingID,
          let base = URL(string: settings.atlasBaseURL) else { return nil }
    return base.appendingPathComponent("meetings").appendingPathComponent(id)
  }

  var meetingLibrary: MeetingLibraryController { meetingCapture.library }
  var activeMeetingSessionID: UUID? {
    UIPreview.isEnabled ? (UIPreview.isRecordingMeeting ? UIPreview.recordingSessionID : nil) : meetingCapture.activeCaptureSessionID
  }
  var activeMeetingElapsedMs: Int64? { UIPreview.isEnabled ? 7 * 60_000 : meetingCapture.activeCaptureElapsedMs }

  func atlasMeetingURL(for entry: MeetingLibraryEntry) -> URL? {
    guard let id = entry.atlasMeetingID, let base = URL(string: settings.atlasBaseURL) else { return nil }
    return base.appendingPathComponent("meetings").appendingPathComponent(id)
  }

  func addMeetingNote(_ text: String) throws -> MeetingLibraryNote {
    try meetingCapture.addNote(text)
  }

  // MARK: Detected calls and coaching

  var callPrompt: DetectedCallPrompt? { meetingCapture.callPrompt }

  #if DEBUG
  func showCallPromptForPreview() {
    let call = DetectedCall(platform: .googleMeet, appBundleID: "com.google.Chrome", isBrowser: true, meetingCode: "abc-defg-hij")
    let now = Int64(Date().timeIntervalSince1970 * 1_000)
    let intent = AtlasCaptureScheduleIntent(eventID: "preview", title: "Weekly design sync", startMs: now - 60_000,
                                            endMs: now + 1_800_000, meetingURL: "https://meet.google.com/abc-defg-hij",
                                            location: nil, existingMeetingID: nil, overlapsPrevious: false)
    meetingCapture.showCallPromptForPreview(DetectedCallPrompt(call: call, intent: intent))
  }
  #endif

  func acceptCallPrompt() {
    guard !UIPreview.isEnabled else { meetingCapture.declineCallPrompt(); return }
    meetingCapture.acceptCallPrompt()
  }

  func declineCallPrompt() { meetingCapture.declineCallPrompt() }

  // MARK: Telling the others they are being recorded

  var recordingReminder: MeetingRecordingReminder { meetingCapture.recordingReminder }
  var isRecordingReminderVisible: Bool { recordingReminder.isVisible(during: activeMeetingSessionID) }
  var meetingRecordingNoticeText: String { MeetingRecordingNotice.text(custom: settings.meetingRecordingNotice) }

  /// Puts the notice on the clipboard only when the user clicks Copy.
  func copyMeetingRecordingNotice() {
    recordingReminder.copy(meetingRecordingNoticeText, using: copy)
  }

  func dismissRecordingReminder() { recordingReminder.dismiss() }

  func setAskToRecordCalls(_ enabled: Bool) {
    settings.askToRecordCalls = enabled
    meetingCapture.refreshConfiguration()
  }

  var isOnDeviceCoachModelAvailable: Bool { OnDeviceCoachModel.isAvailable }
  var onDeviceCoachModelUnavailableReason: String { OnDeviceCoachModel.unavailableReason }

  func setCoachLiveAnalysis(_ enabled: Bool) {
    settings.coachLiveAnalysis = enabled
    applyCoachSettings()
  }

  func setCoachAISuggestions(_ enabled: Bool) {
    settings.coachAISuggestions = enabled
    applyCoachSettings()
  }

  private func applyCoachSettings() {
    let assistant = meetingCapture.assistant
    assistant.isCoachEnabled = settings.coachEnabled
    assistant.onCoachEnabledChange = { [weak self] enabled in
      guard let self, self.settings.coachEnabled != enabled else { return }
      self.settings.coachEnabled = enabled
    }
    assistant.isLiveAnalysisEnabled = settings.coachLiveAnalysis
    let suggestions = settings.coachAISuggestions && OnDeviceCoachModel.isAvailable
    if suggestions, assistant.suggester == nil { assistant.suggester = OnDeviceCoachModel.makeSuggester() }
    assistant.isAISuggestionsEnabled = suggestions
  }

  var meetingCoachTrends: MeetingCoachTrends { meetingCapture.library.coachTrends }

  func meetingLibraryExportFailed() {
    status = .failure("The meeting couldn’t be exported. Choose another folder and try again.")
  }

  func retryMeeting(_ sessionID: UUID) {
    guard !UIPreview.isEnabled else { return }
    meetingCapture.retryRecording(sessionID: sessionID)
  }

  func setMeetingTranscriptRetention(_ retention: MeetingTranscriptRetention) {
    settings.meetingTranscriptRetention = retention
    meetingCapture.library.applyRetention()
  }

  func refreshAtlasInsights(_ sessionID: UUID) async -> Bool {
    await meetingCapture.refreshAtlasInsights(sessionID: sessionID)
  }

  func retryMeetingDelivery() {
    guard !UIPreview.isEnabled else { return }
    meetingCapture.retryPendingRecordings()
  }

  var meetingStatusDetail: String { UIPreview.isEnabled ? "Visual preview. No audio is being captured or uploaded." : meetingCapture.statusDetail }
  var meetingSpeakerDetectionDetail: String { meetingCapture.speakerDetectionDetail }
  var activeMeetingTitle: String? { UIPreview.isEnabled ? (UIPreview.isRecordingMeeting ? "Product review" : nil) : meetingCapture.activeMeetingTitle }
  var isMeetingCapturing: Bool { UIPreview.isEnabled ? UIPreview.isRecordingMeeting : meetingCapture.isCapturing }
  var isMeetingCaptureTransitioning: Bool { meetingCapture.isCaptureTransitioning }
  var upcomingMeetings: [AtlasCaptureScheduleIntent] { UIPreview.isEnabled ? UIPreview.meetings.filter { $0.existingMeetingID == nil } : meetingCapture.upcomingMeetingIntents }
  var previousMeetings: [AtlasCaptureScheduleIntent] { UIPreview.isEnabled ? UIPreview.meetings.filter { $0.existingMeetingID != nil } : meetingCapture.previousMeetingIntents }

    /// Production builds need an Atlas sign-in before anything else works.
    /// Tests and the UI preview don't, unless a test turns it on.
    @ObservationIgnored var enforcesAtlasSignIn = false
    /// Bumped when a dictation press needs sign-in, to bring the window up.
    private(set) var atlasSignInRequests = 0

    var requiresAtlasSignIn: Bool {
        if UIPreview.isEnabled { return UIPreview.mode == "sign-in" }
        #if DEBUG
        if ProcessInfo.processInfo.environment["WHISKERFLOW_SKIP_ATLAS_SIGN_IN"] == "1" { return false }
        #endif
        return enforcesAtlasSignIn && !isAtlasPaired
    }

    var isAtlasPaired: Bool {
        if UIPreview.isEnabled { return UIPreview.isPaired }
        guard URL(string: settings.atlasBaseURL)?.scheme == "https" else { return false }
        return atlasTokenAvailable
    }

    nonisolated static func accountIdentity(forToken token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Reads the Keychain once — at launch, on activation and after sign-in —
    /// never on the render or hotkey paths.
    private func refreshAtlasAccountCache() {
        guard !UIPreview.isEnabled else { return }
        let token = settings.atlasDeviceToken
        if atlasTokenAvailable != !token.isEmpty { atlasTokenAvailable = !token.isEmpty }
        // A sign-in or reconnect fetches the glossary now; a sign-out stops using the old token.
        sharedVocabulary.credentialsChanged()
        // A failed Keychain read (locked keychain, re-signed build, busy securityd)
        // looks exactly like "no token". Keep the last known account so a transient
        // failure cannot wipe the assistant's per-account state. Only an explicit
        // sign-out (`signOutOfAtlas()`) clears it, and a real account change always
        // arrives with a new token.
        guard !token.isEmpty else { return }
        // A token is a sign-in, however it got here.
        if settings.signedOutOfAtlas { settings.signedOutOfAtlas = false }
        let identity = Self.accountIdentity(forToken: token)
        if atlasAccountIdentity != identity { atlasAccountIdentity = identity }
    }

    var hasScreenRecordingPermission = false

    /// Cached, because the capacity query can synchronously wait on CacheDelete
    /// XPC; it is re-measured off the main thread by
    /// `refreshMeetingStorageAvailability()` at launch, on activation and
    /// every 30 s while the Meetings screen (its only reader) is showing. The
    /// coordinator re-checks before any capture starts, so the optimistic
    /// launch value never records on a full disk.
    private(set) var isMeetingStorageAvailable = true

    func refreshMeetingStorageAvailability() {
        guard !UIPreview.isEnabled, meetingStorageTask == nil else { return }
        let meetingCapture = meetingCapture
        meetingStorageTask = Task { @MainActor [weak self] in
            // The coordinator's reader, which runs off the main actor.
            let state = await meetingCapture.localDiskState()
            guard let self else { return }
            self.meetingStorageTask = nil
            let available = state == "ready"
            if self.isMeetingStorageAvailable != available { self.isMeetingStorageAvailable = available }
        }
    }

    // MARK: - Lifecycle

    func start() {
        guard !UIPreview.isEnabled else { return }
        guard !hasStarted else { return }
        hasStarted = true

        // History is the only fallible step, and it must not take the rest of the
        // bootstrap down with it: an unreadable transcripts.json would otherwise
        // leave the app running with no hotkey monitor and no HUD — no way to
        // dictate at all — and `hasStarted` blocks any retry.
        store.retention = settings.historyRetention
        store.audioRetention = audioRetention
        do {
            try store.load()
            normalizeInterruptedRecords()
        } catch {
            lastError = error.localizedDescription
            status = .failure("Could not load transcript history")
            DiagnosticsService.capture(
                error: error,
                category: "storage",
                code: String((error as NSError).code)
            )
        }

        records = store.records
        selectedRecordID = records.first?.id
        loadInsights()
        startRetentionPruning()
        refreshAccessibilityPermission()
        refreshMicrophonePermission()
        refreshScreenRecordingPermission()
        // SwiftUI's settings Form is backed by NSTableView. Publishing the initial
        // catalog synchronously while scene restoration is laying it out can
        // re-enter its delegate and crash AppKit; defer one actor turn.
        refreshDevices()
        sharedVocabulary.start()
        sharedVocabulary.startPeriodicRefresh()
        startAudioDeviceMonitor()
        hotkeyReadinessActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Respond immediately to the dictation hotkey"
        )
        startHotkeyMonitor()
        startSecureInputMonitor()
        prepareNextCapture()
        refreshMeetingStorageAvailability()
        meetingCapture.start()
        hudController = RecordingHUDController(appState: self)
        warmUpEngine()
        configureCleanup()
        warmUpMeetingEngine()
        startLeaderboardReporting()
        // Whisper was removed; free the space its downloaded models took.
        Task.detached(priority: .background) { ModelStoragePaths.removeWhisperModels() }
    }

    /// The first report counts the meetings already in the library, so it
    /// waits for the library to load.
    private func startLeaderboardReporting() {
        Task { @MainActor [weak self] in
            for _ in 0..<120 where self?.meetingLibrary.isLoaded == false {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let self else { return }
            if self.meetingLibrary.isLoaded {
                self.leaderboard.seedMeetingsIfNeeded(self.meetingLibrary.entries.map { ($0.startedAt, $0.durationMs ?? 0) })
            }
            self.leaderboard.startPeriodicReporting()
        }
    }

    func applyActivationPolicy() {
        NSApp.setActivationPolicy(settings.showDockIcon ? .regular : .accessory)
    }

    /// Whether quitting now would drop a recording or an unsaved transcript.
    var hasPendingWork: Bool {
        isRecording || recordingCoordinator.phase != .idle || meetingCapture.isBusy || !pendingPersistWork.isIdle
    }

    func stopMonitors() {
        if let hotkeyReadinessActivity {
            ProcessInfo.processInfo.endActivity(hotkeyReadinessActivity)
            self.hotkeyReadinessActivity = nil
        }
        correctionMonitor.stop()
        stopRegisteredShortcuts()
        hotkeyMonitor?.stop()
        assistantHotkeyMonitors.forEach { $0.stop() }
        assistantHotkeyMonitors = []
        hotkeyMonitor = nil
        secureInputMonitor?.stop()
        secureInputMonitor = nil
        if !globeKeyShortcutOverride.restore() {
            logger.error("Could not restore the macOS Globe-key action")
        }
        audioDeviceMonitor?.stop()
        audioDeviceMonitor = nil
        meetingCapture.stopMonitoring()
    }

    /// Wind down for termination. Monitors go first so no new session can start,
    /// then everything still in flight shares one `shutdownDrainSeconds` budget —
    /// a wedged decode must not keep the process alive past it.
    func shutdown() async {
        stopMonitors()
        automaticCorrections.stop()
        await cleanup.shutdown()
        warmUpTask?.cancel()
        warmUpTask = nil
        meetingWarmUpTask?.cancel()
        meetingWarmUpTask = nil
        deviceRefreshTask?.cancel()
        deviceRefreshTask = nil
        await meetingCapture.shutdown()

        switch recordingCoordinator.phase {
        case .preparing:
            live.cancel()
            mediaPauser.dictationEnded()
            _ = recordingCoordinator.forceIdle()
            isRecording = false
        case .recording:
            // The token bridges the hop until `finishRecording` registers its own.
            let token = pendingPersistWork.begin()
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.finishRecording()
                self.pendingPersistWork.end(token)
            }
        case .finishing, .idle:
            break
        }

        _ = await pendingPersistWork.waitUntilIdle(timeout: Self.shutdownDrainSeconds)
    }

    func warmUpEngine() {
        guard !UIPreview.isEnabled else { return }
        prepareDictationLanguage()
        warmUpTask?.cancel()
        let engine = dictationModelEngine
        let language = settings.resolvedLanguage
        let allowFallback = settings.allowAppleFallback
        if engine != .cohereTranscribe2 {
            let transcription = transcription
            Task { await transcription.unloadCohere() }
        }
        guard engine.usesDownloadedModel else {
            modelState = .ready
            return
        }
        modelState = .preparing
        let needsDownload = engine == .cohereTranscribe2
            ? !CohereTranscribeEngine.isModelDownloaded : !ParakeetTDTv3Engine.isModelDownloaded
        let tracker: StagedDownloadProgress = switch (engine, needsDownload) {
        case (.cohereTranscribe2, true): .cohere2FirstDownload
        case (.cohereTranscribe2, false): .cohere2CachedLoad
        case (_, true): .parakeetFirstDownload
        case (_, false): .parakeetCachedLoad
        }
        modelDownload = ModelDownloadStatus(engine: engine, tracker: tracker, needsDownload: needsDownload)
        warmUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let ready = await transcription.prepare(kind: engine, language: language)
            if ready { self.modelDownload.tracker?.finish() }
            await transcription.prepareHints(self.recognizerHints, kind: engine)
            guard !Task.isCancelled,
                  self.dictationModelEngine == engine,
                  self.settings.resolvedLanguage == language else { return }
            if ready {
                DiagnosticsService.breadcrumb(category: "model", metadata: ["model": engine.modelIdentifier])
                self.modelState = .ready
            } else if allowFallback {
                self.modelState = .failed("Could not load \(engine.modelName). Apple Speech will be used.")
            } else {
                self.modelState = .failed("Could not load \(engine.modelName). Apple Speech fallback is off.")
            }
        }
    }

    /// The downloaded model dictation in the chosen language uses: the engine
    /// chosen in Settings, or Parakeet for a language Cohere doesn't speak.
    var dictationModelEngine: TranscriptionEngineKind {
        settings.languagePlan.modelEngine(selected: settings.engine)
    }

    func reloadHotkey() {
        guard !UIPreview.isEnabled, let hotkeyMonitor else { return }
        configureGlobeKeyShortcut()
        if let notes = hotkeyMonitor.voiceNoteShortcut {
            notes.combo = settings.voiceNoteHotkey
            notes.isEnabled = voiceNoteShortcutAvailable
        }
        hotkeyMonitor.update(combo: settings.activeHotkeyCombo)
        registeredShortcuts?.setDictationCombo(settings.activeHotkeyCombo)
        registeredShortcuts?.setVoiceNoteCombo(voiceNoteShortcutAvailable ? settings.voiceNoteHotkey : nil)
    }

    func warmUpMeetingEngine() {
        guard !UIPreview.isEnabled else { return }
        meetingWarmUpTask?.cancel()
        // Not gated on automatic recording: "Record" and "Record this
        // meeting?" work with it off, and share the dictation model.
        guard isAtlasPaired else {
            meetingModelState = .unloaded
            return
        }
        let language = settings.resolvedLanguage
        meetingModelState = .preparing
        meetingWarmUpTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let ready = await transcription.prepareMeeting(language: language)
            guard !Task.isCancelled else { return }
            guard self.settings.resolvedLanguage == language else {
                // The language changed mid-warm-up and nothing else restarts it;
                // returning here would leave the state at `.preparing` for good.
                self.warmUpMeetingEngine()
                return
            }
            meetingModelState = ready
                ? .ready
                : .failed("Could not load the local meeting model. Encrypted audio will be retained for repair.")
        }
    }

    /// Suspend the live hotkey while the user is recording a new shortcut, so the
    /// keys they press to record don't start a real dictation session.
    func setHotkeyCaptureActive(_ active: Bool) {
        hotkeyMonitor?.setSuspended(active)
        assistantHotkeyMonitors.forEach { $0.setSuspended(active) }
        registeredShortcuts?.setSuspended(active)
    }

    /// The team glossary plus the user's personal rules, applied to every
    /// transcript. Personal rules override shared ones on conflict.
    var effectiveVocabulary: Vocabulary {
        dictationVocabulary(usesCleanup: settings.cleanupEnabled, includesClient: true)
    }

    func dictationVocabulary(usesCleanup: Bool, includesClient: Bool) -> Vocabulary {
        let shared = includesClient ? Vocabulary.effective(shared: sharedVocabulary.vocabulary, personal: assistant.vocabulary) : sharedVocabulary.vocabulary
        return Vocabulary.effective(shared: shared, personal: usesCleanup ? dictionary.vocabulary : dictionary.explicitVocabulary)
    }

    // MARK: - Dictionary

    /// The selected client's name, for labelling its read-only entries.
    var selectedClientName: String? {
        guard let reference = assistant.saved.selectedClient else { return nil }
        return assistant.saved.clients.first { $0.reference == reference }?.name ?? reference
    }

    /// Shared and client rules in the order they apply, for lint and display.
    var readOnlyDictionaryRules: [DictionaryRule] {
        let shared = sharedVocabulary.rules.map { DictionaryRule(rule: $0, source: .shared) }
        let client = selectedClientName.map { name in
            assistant.vocabulary.rules.map { DictionaryRule(rule: $0, source: .client(name)) }
        } ?? []
        return shared + client
    }

    /// Hints for the recognisers, from the Dictionary and the read-only libraries.
    var recognizerHints: RecognizerHints {
        RecognizerHints(
            terms: DictionaryBiasing.terms(personal: dictionary.entries, readOnly: readOnlyDictionaryRules.map(\.rule)),
            appleSpeech: settings.biasAppleSpeech && !settings.cleanupEnabled,
            parakeet: settings.biasParakeet && !settings.cleanupEnabled
        )
    }

    private func applyValidatedCorrections(_ edit: AutomaticCorrectionLearner.Pending, approved: [VocabularyCorrection]) {
        guard settings.cleanupEnabled, settings.rememberCorrections else { return }
        let pairs = approved.map { DictionaryPair(heard: $0.find, written: $0.replaceWith) }
        let earlier = learnedBySession[edit.sessionID] ?? []
        let superseded = earlier.filter { !pairs.contains($0.pair) }
        assessedPairsBySession[edit.sessionID] = pairs
        let confirmedElsewhere = Set(assessedPairsBySession.filter { $0.key != edit.sessionID }.flatMap(\.value))
        var learned: [DictionaryChange] = []
        dictionary.update { dictionary in
            for change in superseded.reversed() where !confirmedElsewhere.contains(change.pair)
                && dictionary.entries.contains(where: { $0.id == change.after.id && $0.origin == .learned && $0.pair == change.pair }) {
                DictionaryLearning.revert(change, in: &dictionary)
            }
            learned = DictionaryLearning.learnAssessed(pairs, in: &dictionary)
        }
        if learnedBySession.count >= 100 {
            learnedBySession.removeAll()
            assessedPairsBySession = [edit.sessionID: pairs]
        }
        learnedBySession[edit.sessionID] = earlier.filter { pairs.contains($0.pair) } + learned
        if let notice = dictionaryNotice, !superseded.isEmpty {
            let kept = notice.changes.filter { change in !superseded.contains { $0.after.id == change.after.id } }
            dictionaryNotice = kept.isEmpty ? nil : DictionaryNotice(changes: kept, isSaved: dictionary.errorMessage == nil)
        }
        lifecycleLogger.info("Corrections learned", metadata: ["event": "dictionary_learned", "corrections": "\(pairs.count)", "learned": "\(learned.count)"])
        if !learned.isEmpty { dictionaryNotice = DictionaryNotice(changes: learned, isSaved: dictionary.errorMessage == nil) }
    }

    func removeCorrection(_ entry: DictionaryEntry) {
        dictionary.update { dictionary in
            dictionary.entries.removeAll { $0.id == entry.id }
            for rule in entry.rules { dictionary.reject(DictionaryPair(heard: rule.find, written: rule.replaceWith)) }
        }
    }

    func undoDictionaryNotice() {
        guard let notice = dictionaryNotice else { return }
        dictionary.update { dictionary in
            for change in notice.changes.reversed() { DictionaryLearning.undo(change, in: &dictionary) }
        }
        dictionaryNotice = nil
    }

    /// Counts which entries shaped a delivered transcript, then retires
    /// auto-added entries that have gone unused.
    /// Counting compiles a regex per entry, so it runs off the main actor and
    /// never delays the paste that follows the history save.
    private func recordDictionaryUsage(raw: String, final: String, configuration: TranscriptionJobConfiguration) {
        guard !raw.isEmpty else { return }
        let entries = dictionary.entries
        let readOnlyRules = readOnlyDictionaryRules.map(\.rule)
        Task.detached(priority: .utility) { [weak self] in
            let counts = DictionaryUsage.counts(for: entries, raw: raw, final: final)
            let readOnly = DictionaryUsage.counts(forReadOnly: readOnlyRules, raw: raw)
            await self?.applyDictionaryUsage(counts, readOnly: readOnly)
        }
    }

    private func applyDictionaryUsage(_ counts: [UUID: Int], readOnly: [String: Int]) {
        let now = Date()
        dictionary.update { dictionary in
            DictionaryUsage.record(counts, readOnly: readOnly, in: &dictionary, at: now)
        }
    }

    func refreshSharedVocabulary() {
        guard !UIPreview.isEnabled else { return }
        sharedVocabulary.refresh()
    }

    func refreshDevices() {
        guard !UIPreview.isEnabled else { return }
        deviceRefreshTask?.cancel()
        deviceRefreshTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            guard let refreshed = try? await CoreAudioDeviceCatalog.availableInputsInBackground(),
                  !Task.isCancelled else { return }
            // Runs on every hotkey press; an unchanged list must not invalidate
            // the settings views observing it.
            if self.devices != refreshed { self.devices = refreshed }

            // Picker option and selection changes must not occur in the same
            // NSTableView delegate stack. Publish the selection one turn later.
            await Task.yield()
            guard !Task.isCancelled else { return }
            if let legacyID = self.settings.legacySelectedDeviceID {
                self.settings.finishLegacyMicrophoneMigration(
                    MicrophoneSelection.migrate(legacyDeviceID: legacyID, devices: refreshed)
                )
            }
            // Keep the preferred UID while disconnected; captureCandidates supplies
            // the temporary system-default fallback when recording starts.
        }
    }

    /// Keeps an engine ready for the preferred microphone. A press that ends up
    /// on a fallback device simply builds its engine on demand.
    private func prepareNextCapture() {
        guard !UIPreview.isEnabled, settings.legacySelectedDeviceID == nil,
              microphonePermission.authorizationState == .authorized,
              recordingCoordinator.phase == .idle else { return }
        live.prepareCapture(selection: settings.selectedInput)
    }

    private func startAudioDeviceMonitor() {
        let monitor = AudioDeviceChangeMonitor { [weak self] in
            guard let self else { return }
            self.refreshDevices()
            self.live.invalidatePreparedCapture()
            // A headset connecting posts a burst of changes over a few seconds;
            // building during it wedged engines on 2 October. Prepare once the
            // devices have been quiet for a moment.
            self.devicePrepareTask?.cancel()
            self.devicePrepareTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { return }
                self?.prepareNextCapture()
            }
        }
        monitor.start()
        audioDeviceMonitor = monitor
    }

    // MARK: - Permissions

    func refreshAccessibilityPermission() {
        guard !UIPreview.isEnabled else { return }
        hasAccessibilityPermission = pasteService.hasAccessibilityPermission
    }

    func requestAccessibilityPermission() {
        guard !UIPreview.isEnabled else { return }
        pasteService.requestAccessibilityPermission()
        refreshAccessibilityPermission()
    }

    func refreshMicrophonePermission() {
        let previous = microphonePermission.authorizationState
        microphonePermission.refresh()
        handleMicrophoneAuthorizationTransition(from: previous)
    }

    func refreshPermissionsAfterActivation() {
        guard !UIPreview.isEnabled else { return }
        if hotkeyMonitor != nil { configureGlobeKeyShortcut() }
        refreshAccessibilityPermission()
        refreshMicrophonePermission()
        refreshScreenRecordingPermission()
        refreshAtlasAccountCache()
        refreshMeetingStorageAvailability()
        meetingCapture.refreshConfiguration()
    }

    func requestMicrophonePermission() async {
        let previous = microphonePermission.authorizationState
        _ = await microphonePermission.requestIfNeeded()
        handleMicrophoneAuthorizationTransition(from: previous)
    }

    func refreshScreenRecordingPermission() {
        guard !UIPreview.isEnabled else { return }
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    }

    func requestScreenRecordingPermission() {
        guard !UIPreview.isEnabled else { return }
        _ = CGRequestScreenCaptureAccess()
        refreshScreenRecordingPermission()
    }

    func toggleMeetingCapture() {
        guard !UIPreview.isEnabled else { return }
        meetingCapture.toggleManualCapture()
    }

    /// The "Toggle Meeting Capture" menu command. Chosen from the menu with
    /// the mouse it always toggles; by its key equivalent it toggles unless the
    /// registered ⌥⇧⌘R already did for that same key press.
    func toggleMeetingCaptureFromMenu() {
        let event = NSApp.currentEvent
        toggleMeetingCapture(keyPressedAt: event?.type == .keyDown ? event?.timestamp : nil)
    }

    private func toggleMeetingCapture(keyPressedAt eventTime: TimeInterval?) {
        guard meetingShortcutPresses.shouldAct(eventTime: eventTime) else { return }
        toggleMeetingCapture()
    }

  func refreshMeetingConfiguration() {
        guard !UIPreview.isEnabled else { return }
        refreshAtlasAccountCache()
        refreshMeetingStorageAvailability()
        warmUpMeetingEngine()
        meetingCapture.refreshConfiguration()
  }

  /// The answer to the one-time automatic recording notice in the main window.
  func answerAutomaticRecordingNotice(turnOn: Bool) {
        settings.answerMeetingModeChoice(enabled: turnOn)
        if turnOn { refreshMeetingConfiguration() }
  }

  func refreshMeetingSchedule() {
        guard !UIPreview.isEnabled else { return }
    meetingCapture.refreshSchedule()
  }

  /// For the Meetings screen as it opens: fetches only if the list is over a
  /// minute old.
  func refreshMeetingScheduleIfStale() {
        guard !UIPreview.isEnabled else { return }
    meetingCapture.refreshScheduleIfStale()
  }

  func recordScheduledMeeting(_ intent: AtlasCaptureScheduleIntent) {
        guard !UIPreview.isEnabled else { return }
    meetingCapture.startScheduledCapture(intent)
  }

  func signInToAtlas() {
        guard !UIPreview.isEnabled else { return }
    guard !isSigningInToAtlas else { return }
    isSigningInToAtlas = true
    atlasSignInError = nil
    atlasSignInConfirmation = nil
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { isSigningInToAtlas = false }
      do {
        let token = try await atlasAuthSession.connect()
        completeAtlasSignIn(token: token)
        Task { await self.leaderboard.refresh() }
      } catch {
        atlasSignInError = error.localizedDescription
      }
    }
  }

    /// Stores a token Atlas returned and starts what needs it.
    func completeAtlasSignIn(token: String) {
        settings.atlasDeviceToken = token
        settings.signedOutOfAtlas = false
        refreshMeetingConfiguration()
        resumeAtlasWork()
        atlasSignOutError = nil
        atlasSignInConfirmation = "Connected to Atlas. Meeting Mode is ready."
        if case .failure = status { status = .idle }
    }

    /// Restarts the account-bound work `signOutOfAtlas()` stopped. Before
    /// `start()` there is nothing to restart: it starts everything itself.
    private func resumeAtlasWork() {
        guard hasStarted, isAtlasPaired else { return }
        sharedVocabulary.startPeriodicRefresh()
        leaderboard.startPeriodicReporting()
        meetingCapture.resumeAfterSignIn()
    }

    // MARK: - Atlas sign-out

    private var earlierSignInMeetings: AtlasEarlierSignInMeetings {
        AtlasEarlierSignInMeetings(defaults: settings.userDefaults)
    }

    /// Whether meeting recording is unavailable because of an explicit sign-out.
    var meetingRecordingRequiresSignIn: Bool { meetingCapture.requiresSignIn() }

    /// Why signing out has to wait, or nil when it can go ahead.
    var atlasSignOutBlocker: String? {
        if UIPreview.isEnabled {
            switch UIPreview.mode {
            case "sign-out-blocked": return AtlasSignOut.blocker(recording: false, unsentRecordings: 2)
            case "sign-out-checking": return AtlasSignOut.blocker(recording: false, unsentRecordings: 0, recordingCheck: .checking)
            case "sign-out-check-failed": return AtlasSignOut.blocker(recording: false, unsentRecordings: 0, recordingCheck: .failed)
            default: return nil
            }
        }
        return meetingCapture.signOutBlocker
    }

    /// Meeting notes and bookmarks saved on this Mac that Atlas doesn't have.
    var unsyncedMeetingItemCount: Int {
        meetingLibrary.entries.reduce(0) { $0 + $1.notes.filter { $0.syncState != .synced }.count }
            + meetingAssistant.bookmarks.filter { $0.syncState != .synced }.count
    }

    var atlasSignOutConfirmation: String {
        AtlasSignOut.confirmation(unsyncedMeetingItems: unsyncedMeetingItemCount)
    }

    /// Signs out of Atlas after the user confirmed. Removes the device token
    /// and everything on this Mac that came from the account, stops the work
    /// that used it and returns to the sign-in window. Local work (history,
    /// dictionary, Insights, settings, meeting transcripts and notes, drafts)
    /// stays. Atlas has no tool to revoke a device token, so the token stays
    /// valid in Atlas until it is removed there.
    @discardableResult
    func signOutOfAtlas() -> Bool {
        guard !UIPreview.isEnabled, !isSigningInToAtlas else { return false }
        if let blocker = atlasSignOutBlocker {
            atlasSignOutError = blocker
            return false
        }
        // Every meeting on this Mac so far belongs to this connection.
        let meetings = meetingLibrary.entries.map(\.sessionID) + meetingAssistant.bookmarks.map(\.sessionID)
        do {
            try settings.removeAtlasDeviceToken()
        } catch {
            logger.error("Atlas sign-out could not delete the token", metadata: ["error": "\(error)"])
            atlasSignOutError = "WhiskerFlow couldn’t remove the Atlas connection from the Keychain, so you’re still signed in. Try again."
            return false
        }
        earlierSignInMeetings.add(meetings)
        settings.signedOutOfAtlas = true
        atlasTokenAvailable = false
        atlasAccountIdentity = nil
        atlasSignOutError = nil
        atlasSignInError = nil
        atlasSignInConfirmation = nil
        settings.removeCachedMeetingSchedule()
        sharedVocabulary.signOut()
        leaderboard.signOut()
        meetingCapture.signOut()
        meetingLibrary.removeAtlasInsights()
        assistant.signOut()
        lifecycleLogger.notice("Signed out of Atlas", metadata: ["event": "atlas_signed_out"])
        return true
    }

    func requestSpeechPermission() async -> Bool {
        guard !UIPreview.isEnabled else { return false }
        return await transcription.requestAppleSpeechAuthorization()
    }

    // MARK: - Manual actions

    func copy(_ text: String) {
        guard !text.isEmpty else { return }
        pasteService.copy(text)
        status = .success("Copied to clipboard")
    }

    func exportHistory(as format: TranscriptExportFormat) throws -> Data {
        try TranscriptExporter.export(records, as: format)
    }

    func updateText(_ record: TranscriptRecord, to text: String) {
        do {
            try store.setText(id: record.id, text: text)
            records = store.records
            if settings.rememberCorrections {
                let baseline = correctionEditBaselines[record.id] ?? record.text
                correctionEditBaselines[record.id] = baseline
                automaticCorrections.enqueue(original: baseline, edited: text, sessionID: record.id, application: "WhiskerFlow")
            }
        } catch {
            handleStorageError(error, message: "Could not save transcript changes")
        }
    }

    /// Saves an edit even if retention removed its source while the editor was open.
    /// Recovered text is a new record; a pruned audio path must never be resurrected.
    func saveEditedTranscript(_ record: TranscriptRecord, text: String) -> TranscriptRecord? {
        if records.contains(where: { $0.id == record.id }) {
            updateText(record, to: text)
            return records.first { $0.id == record.id && $0.text == text }
        }
        let recovered = TranscriptRecord(text: text, audioFilePath: "", status: .transcribed)
        do {
            try store.add(recovered)
            records = store.records
            return recovered
        } catch {
            handleStorageError(error, message: "Could not save the recovered transcript")
            return nil
        }
    }

    /// Editor Copy is literal, including intentional empty text and whitespace.
    func copyEditorText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        status = .success("Copied to clipboard")
    }

    func delete(_ record: TranscriptRecord) {
        do {
            try store.delete(id: record.id)
        } catch {
            handleStorageError(error, message: "Could not delete transcript")
            return
        }
        records = store.records
        if selectedRecordID == record.id {
            selectedRecordID = records.first?.id
        }
    }

    // MARK: - History retention and Insights

    /// How many saved transcripts a switch to `retention` would delete now.
    func historyRemovalCount(for retention: HistoryRetention) -> Int {
        store.removalCount(for: retention)
    }

    func setHistoryRetention(_ retention: HistoryRetention) {
        settings.historyRetention = retention
        do {
            try store.applyRetention(retention)
        } catch {
            handleStorageError(error, message: "Could not apply the history setting")
        }
        records = store.records
        if let selectedRecordID, !records.contains(where: { $0.id == selectedRecordID }) {
            self.selectedRecordID = records.first?.id
        }
        if retention.savesTranscripts { clearEphemeralTranscript() }
    }

    private var audioRetention: TranscriptAudioRetention {
        settings.keepRecentRecordings ? .fourteenDays : .standard
    }

    func setKeepRecentRecordings(_ keep: Bool) {
        settings.keepRecentRecordings = keep
        do {
            try store.applyRetention(settings.historyRetention, audio: audioRetention)
        } catch {
            handleStorageError(error, message: "Could not apply the recordings setting")
        }
        records = store.records
    }

    /// Whether a saved transcript still has its recording on disk.
    func hasRecording(_ record: TranscriptRecord) -> Bool {
        !record.audioFilePath.isEmpty && FileManager.default.fileExists(atPath: record.audioFilePath)
    }

    /// Re-transcribes a saved recording with `engine` and replaces the transcript
    /// only if that succeeds; a failure leaves the existing text untouched. Never
    /// pastes, and is not a new dictation, so Insights don't count it.
    @discardableResult
    func retranscribe(_ record: TranscriptRecord, with engine: TranscriptionEngineKind) -> Task<Void, Never>? {
        guard !UIPreview.isEnabled, record.status == .transcribed, hasRecording(record), !isRecording,
              !activeTranscriptionIDs.contains(record.id) else { return nil }
        let configuration = makeTranscriptionConfiguration()
        let audioURL = URL(fileURLWithPath: record.audioFilePath)
        activeTranscriptionIDs.insert(record.id)
        isTranscribing = true
        // Not a dictation: a live one's status always wins.
        if canUpdateLifecycleUI(for: nil) { status = .transcribing }
        return Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.activeTranscriptionIDs.remove(record.id)
                self.isTranscribing = !self.activeTranscriptionIDs.isEmpty
            }
            let transcription = self.transcription
            let backstop = Self.recognitionBackstopSeconds(forAudioSeconds: record.durationSeconds, engine: engine,
                                                           allowAppleFallback: false)
            do {
                let outcome = try await withAbandoningDeadline(seconds: backstop) {
                    try await transcription.transcribe(audioURL: audioURL, kind: engine,
                                                       language: configuration.language,
                                                       allowAppleFallback: false)
                }
                let english = await self.englishText(for: outcome.result.text, configuration: configuration)
                let cleaned = await self.cleanupText(english.text, configuration: configuration)
                let text = await Task.detached(priority: .userInitiated) {
                    AssistantTextProcessing.finish(cleaned.text, usesCleanup: configuration.cleanupModel != nil, tone: configuration.writing.tone,
                                                    vocabulary: configuration.vocabulary, formatting: configuration.formatting,
                                                    recognizeCorrections: configuration.recognizeCorrections)
                }.value
                try self.store.markTranscribed(id: record.id, text: text, durationSeconds: outcome.result.duration,
                                               model: outcome.engine.modelIdentifier, engine: outcome.engine.rawValue,
                                               language: outcome.result.language, rawRecognition: outcome.result.text)
                self.records = self.store.records
                if self.canUpdateLifecycleUI(for: nil) {
                    self.status = .success("Transcribed again with \(engine.displayName)")
                }
            } catch {
                self.logger.warning("Re-transcription failed", metadata: [
                    "error.code": "\((error as NSError).code)", "transcription.engine": "\(engine.rawValue)"
                ])
                if self.canUpdateLifecycleUI(for: nil) {
                    self.status = .failure("\(engine.displayName) couldn’t transcribe this recording. Your transcript is unchanged.")
                }
            }
        }
    }

    func setTypingSpeed(_ wordsPerMinute: Int) {
        settings.typingWordsPerMinute = min(max(wordsPerMinute, InsightsSummary.typingWordsPerMinuteRange.lowerBound),
                                            InsightsSummary.typingWordsPerMinuteRange.upperBound)
        refreshInsightsSummary()
    }

    func resetInsights() {
        do {
            try insights.reset()
        } catch {
            handleStorageError(error, message: "Could not reset Insights")
        }
        refreshInsightsSummary()
    }

    func refreshInsightsSummary() {
        insightsSummary = insights.summary(typingWordsPerMinute: settings.typingWordsPerMinute)
    }

    /// Loads the aggregates and, on the first launch with Insights, seeds them
    /// from the history the user already has.
    private func loadInsights() {
        do {
            try insights.load()
            if try insights.backfillIfNeeded(from: store.records) {
                logger.info("Insights backfilled from history", metadata: ["records": "\(store.records.count)"])
            }
        } catch {
            logger.error("Insights unavailable", metadata: ["error.code": "\((error as NSError).code)"])
            DiagnosticsService.capture(error: error, category: "storage", code: String((error as NSError).code))
        }
        refreshInsightsSummary()
    }

    /// "24 hours" has to expire records even when nothing new is dictated.
    private func startRetentionPruning() {
        retentionPruneTask?.cancel()
        retentionPruneTask = Task { @MainActor [weak self] in
            VoiceNoteFiles.temporary.prune()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                guard !self.isRecording, !self.isTranscribing else { continue }
                VoiceNoteFiles.temporary.prune()
                if let url = self.lastVoiceNote, !FileManager.default.fileExists(atPath: url.path) { self.lastVoiceNote = nil }
                let before = self.store.records.count
                do { try self.store.applyRetention(self.settings.historyRetention) } catch { continue }
                if self.store.records.count != before || self.store.records != self.records { self.records = self.store.records }
            }
        }
    }

    /// Every successful dictation is counted in Insights whatever the history
    /// setting. Only counts leave this method: the words are counted here and
    /// the correction passes run off the main actor.
    private func recordSuccessfulDictation(
        text: String,
        rawText: String,
        speakingSeconds: Double?,
        engine: String,
        appBundleID: String?,
        configuration: TranscriptionJobConfiguration
    ) {
        guard configuration.purpose == .dictation, !UIPreview.isEnabled else { return }
        let date = Date()
        if !settings.historyRetention.savesTranscripts {
            showEphemeralTranscript(TranscriptRecord(text: text, audioFilePath: "", createdAt: date, status: .transcribed,
                                                     durationSeconds: speakingSeconds, engine: engine))
        }
        let words = text.transcriptWordCount
        let tone = configuration.writing.tone
        let vocabulary = configuration.vocabulary
        let recognizeCorrections = configuration.recognizeCorrections
        insightRecording = Task { @MainActor [weak self] in
            let counts = await Task.detached(priority: .utility) {
                AssistantTextProcessing.correctionCounts(rawText, tone: tone, vocabulary: vocabulary,
                                                         recognizeCorrections: recognizeCorrections)
            }.value
            guard let self else { return }
            do {
                try self.insights.record(DictationInsight(
                    date: date, words: words, speakingSeconds: speakingSeconds ?? 0, appBundleID: appBundleID,
                    engine: engine, vocabularyReplacements: counts.vocabularyReplacements,
                    selfCorrections: counts.selfCorrections
                ))
            } catch {
                self.logger.error("Insights update failed", metadata: ["error.code": "\((error as NSError).code)"])
            }
            self.refreshInsightsSummary()
        }
    }

    private func showEphemeralTranscript(_ record: TranscriptRecord) {
        ephemeralTranscript = record
        ephemeralTranscriptExpiry?.cancel()
        ephemeralTranscriptExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.ephemeralTranscriptLifetimeSeconds * 1_000_000_000)
            guard !Task.isCancelled, self?.ephemeralTranscript?.id == record.id else { return }
            self?.clearEphemeralTranscript()
        }
    }

    private func clearEphemeralTranscript() {
        ephemeralTranscriptExpiry?.cancel()
        ephemeralTranscriptExpiry = nil
        ephemeralTranscript = nil
    }

    /// Returns the retry, so tests can await it; the app does not.
    @discardableResult
    func retry(_ record: TranscriptRecord) -> Task<Void, Never>? {
        guard !UIPreview.isEnabled else { return nil }
        guard !activeTranscriptionIDs.contains(record.id) else { return nil }
        return Task { await retryRecording(record) }
    }

    /// One record at a time: each retry is a full-file decode, and several at once
    /// would contend for the Neural Engine and memory on an 8 GB Mac.
    func retryAllFailed() {
        guard !UIPreview.isEnabled, retryAllTask == nil else { return }
        let queued = retryQueue.map(\.id)
        retryAllTask = Task { @MainActor [weak self] in
            for id in queued {
                guard let self, !Task.isCancelled else { break }
                // A record may have been retried, edited or deleted while earlier
                // ones decoded.
                guard let record = self.records.first(where: { $0.id == id }), record.status.isFailed,
                      !self.activeTranscriptionIDs.contains(id) else { continue }
                await self.retryRecording(record)
            }
            self?.retryAllTask = nil
        }
    }

    /// Re-transcribes into History only. A retry runs long after its dictation,
    /// so pasting at the cursor would drop an old transcript into whatever app is
    /// frontmost when the decode happens to finish.
    private func retryRecording(_ record: TranscriptRecord) async {
        var configuration = makeTranscriptionConfiguration()
        configuration.deliversText = false
        configuration.purpose = .dictation
        // An assistant capture finishes the job it was recorded for, and never
        // counts as dictation. A quick capture becomes its draft, which pastes
        // nothing; an instruction's selection is long gone, so it stays in History.
        switch record.captureIntent?.purpose {
        case .quickCapture?:
            configuration.purpose = .quickCapture
            configuration.quickKind = record.captureIntent?.quickKind ?? .note
            if configuration.accountIdentity != nil {
                configuration.clientReference = record.captureIntent?.clientReference
            }
            configuration.deliversText = true
        case .selectionInstruction?:
            configuration.purpose = .selectionInstruction
        case nil:
            break
        }
        // The app is long gone: write the retry for the category it was dictated
        // into, or — for a recording from before categories — as it was then.
        configuration.writing = record.appCategory.map(assistant.writingStyles.resolve(category:))
            ?? WritingStyleResolution(category: .other, tone: .legacyStandard, source: .fallback)
        await transcribeRecording(
            record,
            pasteTarget: nil,
            configuration: configuration,
            sessionID: nil
        )
    }

    // MARK: - Recording

    func handleVoiceNote(_ action: VoiceNoteShortcut.Action) {
        switch action {
        case .start:
            guard voiceNoteShortcutAvailable, recordingCoordinator.phase == .idle,
                  !isTranscribing, !assistant.busy else { return }
            beginRecording(voiceNote: true)
        case .release:
            guard let sessionID = voiceNoteSession else { return }
            if recordingCoordinator.phase == .preparing(sessionID) {
                discardDictation()
            } else if recordingCoordinator.requestFinish(sessionID) {
                Task { await finishRecording(sessionID: sessionID, reason: .userReleased) }
            }
        case .discard:
            if isRecordingVoiceNote { discardDictation() }
        }
    }

    private func handleDictationKey(_ pressed: Bool) {
        guard !isRecordingVoiceNote else { return }
        switch settings.recordingMode {
        case .holdToTalk:
            if pressed {
                recordingIntentActive = true
                capturePasteTarget()
                if assistant.capturePurpose == .selectionInstruction, !assistant.captureSelection() {
                    recordingIntentActive = false
                    status = .failure(assistant.message ?? "Capture a selection first")
                    return
                }
                beginRecording()
            } else {
                recordingIntentActive = false
                Task { await finishRecording() }
            }
        case .toggle:
            guard pressed else { return }
            if isRecording {
                Task { await finishRecording() }
            } else {
                recordingIntentActive = true
                capturePasteTarget()
                if assistant.capturePurpose == .selectionInstruction, !assistant.captureSelection() {
                    recordingIntentActive = false
                    status = .failure(assistant.message ?? "Capture a selection first")
                    return
                }
                beginRecording()
            }
        }
    }

    /// Esc while a dictation is being prepared or recorded throws it away:
    /// nothing is transcribed, pasted or stored, the microphone is released and
    /// paused media resumes. Meeting recordings are separate and never touched.
    /// Returns whether a dictation was discarded.
    @discardableResult
    func discardDictation() -> Bool {
        guard let discard = recordingCoordinator.requestDiscard() else { return false }
        voiceNoteSession = nil
        recordingIntentActive = false
        assistantShortcutActive = false
        dictationWarmUpTask?.cancel()
        dictationWarmUpTask = nil
        // A discard skips `finishRecording`, which normally ends the toggle limits.
        toggleLimitsTask?.cancel()
        toggleLimitsTask = nil
        toggleLimits = nil
        websiteLookup?.cancel()
        websiteLookup = nil
        pasteTargetApplication = nil
        liveText = ""
        if case .recording(let sessionID) = discard {
            // While the microphone was still opening, the start in flight sees
            // its session ended, closes the capture, resumes media and then
            // releases the session.
            let captured = live.finish(reason: .cancelled)
            discardCapturedAudio(captured.audioURL)
            activeRecordingConfiguration = nil
            isRecording = false
            recordingStartedAt = nil
            meetingCapture.dictationEnded()
            mediaPauser.dictationEnded()
            _ = recordingCoordinator.didFinish(sessionID)
            if settings.playSounds { soundService.play(.recordingStopped) }
        }
        lifecycleLogger.info("Capture discarded by the user", metadata: [
            "event": "capture_discarded", "reason": "user_cancelled"
        ])
        updateDictationActivity()
        status = .success("Recording discarded")
        return true
    }

    /// Remembers where the dictation goes and asks it for its text fields now,
    /// so an Electron destination has built them by the time the text lands.
    private func capturePasteTarget() {
        pasteTargetApplication = NSWorkspace.shared.frontmostApplication
        guard let pid = pasteTargetApplication?.processIdentifier, !UIPreview.isEnabled else { return }
        DispatchQueue.global(qos: .userInitiated).async { TextFieldSnapshot.exposeAccessibilityTree(pid) }
    }

    private func startHotkeyMonitor() {
        #if DEBUG
        if DebugDictationTrigger.isEnabled {
            DebugDictationTrigger.install { [weak self] pressed in self?.handleDictationKey(pressed) }
            return
        }
        #endif
        configureGlobeKeyShortcut()
        let notes = VoiceNoteShortcut(combo: settings.voiceNoteHotkey) { [weak self] action in
            guard let self else { return }
            // The system can hide a release while the hold timer is pending.
            if action == .start, !self.voiceNoteKeyMightBeHeld() { return }
            self.handleVoiceNote(action)
        }
        notes.isEnabled = voiceNoteShortcutAvailable
        let monitor = HotkeyMonitor(combo: settings.activeHotkeyCombo, voiceNoteShortcut: notes) { [weak self] pressed in
            self?.handleDictationKey(pressed)
        }
        monitor.onDiscardKey = { [weak self] in self?.discardDictation() }
        monitor.start()
        hotkeyMonitor = monitor
        startRegisteredShortcuts()
        for (combo, purpose) in [(Self.selectionShortcut, AssistantController.CapturePurpose.selectionInstruction),
                                 (Self.quickCaptureShortcut, AssistantController.CapturePurpose.quickCapture)] {
            let shortcut = HotkeyMonitor(combo: combo) { [weak self] pressed in
                guard let self, self.settings.activeHotkeyCombo != combo else { return }
                if pressed {
                    // Signed out, the press only opens the sign-in window; the
                    // Assistant must not adopt a missing account.
                    guard !self.requiresAtlasSignIn else { self.beginRecording(); return }
                    guard !self.isRecording, !self.isTranscribing, !self.assistant.busy,
                          !self.isMeetingCapturing, self.recordingCoordinator.phase == .idle,
                          self.assistant.synchronizeAccount() else { return }
                    if purpose == .selectionInstruction, !self.assistant.captureSelection() { return }
                    self.assistant.capturePurpose = purpose
                    self.assistantShortcutActive = true
                    self.recordingIntentActive = true
                    self.capturePasteTarget()
                    self.beginRecording()
                } else if self.assistantShortcutActive {
                    self.assistantShortcutActive = false
                    self.recordingIntentActive = false
                    Task { await self.finishRecording() }
                }
            }
            shortcut.start(); assistantHotkeyMonitors.append(shortcut)
        }
        let bookmark = HotkeyMonitor(combo: Self.bookmarkShortcut) { [weak self] pressed in
            guard let self, pressed, self.settings.activeHotkeyCombo != Self.bookmarkShortcut else { return }
            self.bookmarkMeeting()
        }
        bookmark.start(); assistantHotkeyMonitors.append(bookmark)
    }

    /// Registers the dictation shortcut (when it is a key or combination),
    /// ⌥⇧⌘R, and Esc while a dictation can be discarded, so the system
    /// consumes them; see `RegisteredShortcutController`. Whatever is not
    /// registered keeps the observing monitors above.
    private func startRegisteredShortcuts() {
        let registrar = CarbonHotKeyRegistrar()
        let shortcuts = RegisteredShortcutController(
            registrar: registrar, dictationCombo: settings.activeHotkeyCombo, meetingCombo: Self.meetingShortcut,
            voiceNoteCombo: voiceNoteShortcutAvailable ? settings.voiceNoteHotkey : nil
        )
        registrar.onEvent = { [weak self] shortcut, pressed, eventTime in
            guard let self, let action = self.registeredShortcuts?.handle(shortcut, pressed: pressed) else { return }
            switch action {
            case .dictation(let pressed): self.hotkeyMonitor?.handleRegisteredHotKey(pressed: pressed, eventTime: eventTime)
            case .toggleMeeting: self.toggleMeetingCapture(keyPressedAt: eventTime)
            case .discard: self.discardDictation()
            case .voiceNote(let pressed): self.hotkeyMonitor?.voiceNoteShortcut?.registeredHotKey(pressed: pressed)
            }
        }
        shortcuts.onChange = { [weak self, weak shortcuts] in
            self?.hotkeyMonitor?.setRegistered(shortcuts?.isRegistered(.dictation) ?? false)
            self?.hotkeyMonitor?.voiceNoteShortcut?.isRegistered = shortcuts?.isRegistered(.voiceNote) ?? false
            self?.updateSecureInputNotice()
        }
        recordingCoordinator.onPhaseChange = { [weak self] _ in
            // Registering or removing Esc waits one main-queue turn, so the
            // system call never sits between a key event and the microphone
            // opening or the text being pasted. The phase is read again by
            // then. An Esc pressed in that one turn after a dictation ends is
            // swallowed and discards nothing.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.registeredShortcuts?.setDiscardWindowOpen(self.recordingCoordinator.phase.isDiscardable)
                }
            }
        }
        hotKeyRegistrar = registrar
        registeredShortcuts = shortcuts
        shortcuts.start()
    }

    private func stopRegisteredShortcuts() {
        recordingCoordinator.onPhaseChange = nil
        registeredShortcuts?.stop()
        registeredShortcuts = nil
        hotKeyRegistrar?.invalidate()
        hotKeyRegistrar = nil
        hotkeyMonitor?.setRegistered(false)
        hotkeyMonitor?.voiceNoteShortcut?.isRegistered = false
    }

    private func startSecureInputMonitor() {
        let monitor = SecureInputMonitor { [weak self] held in
            // Secure Input hides an observed key's events, its release included.
            if held, let notes = self?.hotkeyMonitor?.voiceNoteShortcut, !notes.isRegistered { notes.cancel() }
            self?.secureInputHeldElsewhere = held
            self?.updateSecureInputNotice()
        }
        monitor.start()
        secureInputMonitor = monitor
    }

    /// Secure Input hides key events from other apps' monitors, so it pauses a
    /// shortcut WhiskerFlow only observes (fn/Globe, or one the system would
    /// not register). A registered hot key is matched by the system itself and
    /// keeps working, so the notice would be wrong for it.
    private func updateSecureInputNotice() {
        let paused = secureInputHeldElsewhere && !(registeredShortcuts?.isRegistered(.dictation) ?? false)
        if isShortcutPausedBySecureInput != paused { isShortcutPausedBySecureInput = paused }
    }

    /// Re-reads Secure Input when a view that shows its notice appears.
    func refreshSecureInputNotice() {
        secureInputMonitor?.refresh()
    }

    /// The shortcut that decides whether Fn/Globe is reserved: the voice note
    /// key when it is Fn and in use, otherwise the dictation shortcut.
    var globeKeyShortcut: KeyCombo {
        let fn = HotkeyTrigger.fn.presetCombo
        return voiceNoteShortcutAvailable && settings.voiceNoteHotkey == fn ? settings.voiceNoteHotkey : settings.activeHotkeyCombo
    }

    private func configureGlobeKeyShortcut() {
        let shortcut = globeKeyShortcut
        let ready = globeKeyShortcutOverride.update(shortcut: shortcut)
        hasGlobeKeyConflict = !ready && shortcut == HotkeyTrigger.fn.presetCombo
        if !ready { logger.error("Could not update the macOS Globe-key action for the Fn shortcut") }
    }

    func bookmarkMeeting() {
        guard isMeetingCapturing else { return }
        do {
            let bookmark = try meetingAssistant.addBookmark(label: nil)
            assistant.message = "Bookmarked at \(CountPhrase.of(Int(bookmark.elapsedMilliseconds / 1000), "second"))."
        } catch { assistant.message = "The bookmark could not be saved on this Mac." }
    }

    private func beginRecording(voiceNote: Bool = false) {
        if requiresAtlasSignIn {
            lifecycleLogger.notice("Recording request needs Atlas sign-in", metadata: ["event": "recording_rejected"])
            status = .failure(voiceNote ? "Sign in with Atlas to record a voice note." : "Sign in with Atlas to start dictating.")
            atlasSignInRequests &+= 1
            return
        }
        lifecycleLogger.info("Recording requested", metadata: ["event": "recording_requested"])
        guard let sessionID = recordingCoordinator.requestStart() else {
            lifecycleLogger.notice("Recording request blocked by active capture", metadata: ["event": "recording_rejected"])
            return
        }
        // Reserve the microphone before yielding, so a release or another
        // shortcut in the same turn cannot start or finish the wrong capture.
        if voiceNote {
            voiceNoteSession = sessionID
            pasteTargetApplication = settings.delivery == .pasteAtCursor ? NSWorkspace.shared.frontmostApplication : nil
        }
        Task { await beginRecording(sessionID: sessionID) }
    }

    /// Begins or ends `dictationActivity` to match whether any dictation is in flight.
    private func updateDictationActivity() {
        let active = recordingCoordinator.phase != .idle || isTranscribing
        if active, dictationActivity == nil {
            dictationActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical],
                reason: "Dictation in progress"
            )
            LocalDiagnostics.setDictationActive(true)
        } else if !active, let activity = dictationActivity {
            ProcessInfo.processInfo.endActivity(activity)
            dictationActivity = nil
            LocalDiagnostics.setDictationActive(false)
        }
    }

    /// Keeps the dictation model warm from key press until release, so the
    /// release-time decode never pays a cold Neural Engine start.
    private func startDictationWarmUp(sessionID: UUID) {
        dictationWarmUpTask?.cancel()
        let engine = dictationModelEngine
        guard engine.usesDownloadedModel else { return }
        let transcription = transcription
        // Live preview decodes keep Parakeet warm on their own while held.
        // Cohere's warm-up runs a full 35 s encoder window, so it runs once: a
        // repeat could still be running at release and delay the real decode.
        let warmsOnce = engine == .cohereTranscribe2 || settings.liveTranscription
        dictationWarmUpTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await transcription.warmUpDictationInference(kind: engine)
                guard !warmsOnce else { return }
                try? await Task.sleep(nanoseconds: Self.dictationWarmUpInterval)
                guard !Task.isCancelled, let self,
                      self.recordingCoordinator.phase == .preparing(sessionID)
                        || self.recordingCoordinator.phase == .recording(sessionID) else { return }
            }
        }
    }

    private func beginRecording(sessionID: UUID) async {
        // Esc while the microphone opened holds the session until this start
        // has cleaned up, so its cleanup can never touch a newer dictation.
        // Declared first, so it runs after the activity update below, which
        // still saw the session finishing: update it again once it is released,
        // or the latency-critical activity would be held with nothing recording.
        defer {
            if recordingCoordinator.completeDiscard(sessionID) { updateDictationActivity() }
            if voiceNoteSession == sessionID, recordingCoordinator.phase != .recording(sessionID) {
                voiceNoteSession = nil
                pasteTargetApplication = nil
            }
        }
        guard recordingCoordinator.phase == .preparing(sessionID) else { return }
        let voiceNote = voiceNoteSession == sessionID
        if !voiceNote {
            startDictationWarmUp(sessionID: sessionID)
            startWebsiteLookup()
        }
        updateDictationActivity()
        defer { updateDictationActivity() }

        latestRecordingSessionID = sessionID
        latestDeliveryID = nil
        lifecycleLogger.info("Recording session started", metadata: ["event": "recording_started", "session": "\(sessionID)"])
        status = .preparingMic
        logger.info("Recording preparing")
        DiagnosticsService.breadcrumb(category: "recording", metadata: ["phase": "preparing"])

        // Re-querying TCC costs 20–60 ms on the main actor per press. Trust a
        // granted state here; it is re-checked after every dictation.
        let microphoneAuthorization = microphonePermission.authorizationState == .authorized
            ? .authorized
            : await microphonePermission.requestIfNeeded()
        guard recordingCoordinator.phase == .preparing(sessionID) else {
            return
        }
        guard microphoneAuthorization == .authorized else {
            _ = recordingCoordinator.fail(sessionID)
            DiagnosticsService.breadcrumb(
                category: "audio",
                metadata: ["phase": "permission_\(microphoneAuthorization.rawValue)"]
            )
            if let message = microphonePermission.captureFailureMessage {
                lastError = message
                status = .failure(message)
            }
            return
        }

        do {
            let currentDevices = try await CoreAudioDeviceCatalog.availableInputsInBackground()
            let preferredInputSelection: AudioInputSelection
            if let legacyID = settings.legacySelectedDeviceID {
                preferredInputSelection = MicrophoneSelection.migrate(
                    legacyDeviceID: legacyID,
                    devices: currentDevices
                )
            } else {
                preferredInputSelection = settings.selectedInput
            }
            refreshDevices()
            guard recordingCoordinator.phase == .preparing(sessionID) else {
                return
            }
            liveText = ""
            signalAssessor.reset()
            signalQuality = .unknown
            let configuration = voiceNote ? nil : makeTranscriptionConfiguration()
            activeRecordingConfiguration = configuration
            if let configuration {
                if let model = configuration.cleanupModel { cleanup.prewarm(model, foreground: true) }
                assistant.capturePurpose = .dictation
                if let code = translationWarmUpLanguage {
                    let translator = translator
                    Task.detached(priority: .userInitiated) { await translator.warmUp(from: code) }
                }
            }
            if settings.pauseMediaWhileDictating {
                mediaPauser.dictationStarted(inCall: meetingCapture.isCapturing || !meetingCapture.callDetector.activeCalls.isEmpty)
            }
            // The engine decodes the captured samples on release, with audio
            // persistence following delivery.
            var inputSelection: AudioInputSelection?
            var lastStartError: Error?
            lifecycleLogger.info("Opening microphone", metadata: [
                "event": "capture_opening", "session": "\(sessionID)"
            ])
            for candidate in MicrophoneSelection.captureCandidates(
                for: preferredInputSelection,
                devices: currentDevices
            ) {
                do {
                    if let configuration {
                        try await live.start(
                            selection: candidate,
                            language: configuration.language,
                            vocabulary: configuration.vocabulary,
                            formatting: configuration.formatting,
                            tone: configuration.writing.tone,
                            recognizeCorrections: configuration.recognizeCorrections,
                            previewEngine: settings.liveTranscription ? configuration.engine : nil
                        )
                    } else {
                        try await live.startCapture(selection: candidate, to: VoiceNoteFiles.temporary.makeURL())
                    }
                    inputSelection = candidate
                    break
                } catch {
                    live.cancel()
                    lastStartError = error
                    // Stopped while it started, or CoreAudio is stuck: another
                    // device won't help.
                    if error is CancellationError { break }
                    if case AudioCaptureServiceError.engineTimedOut = error { break }
                }
            }
            guard let inputSelection else {
                throw lastStartError ?? AudioCaptureServiceError.deviceUnavailable
            }
            guard recordingCoordinator.didStart(sessionID) else {
                live.cancel()
                mediaPauser.dictationEnded()
                activeRecordingConfiguration = nil
                return
            }
            isRecording = true
            DiagnosticsService.breadcrumb(
                category: "recording",
                metadata: [
                    "phase": "recording",
                    "engine": settings.engine.rawValue,
                    "input_kind": inputSelection == .systemDefault ? "default" : "specific"
                ]
            )
            recordingStartedAt = Date()
            lastError = nil
            autoStopNotice = nil
            status = .recording
            meetingCapture.dictationStarted()
            if settings.playSounds { soundService.play(.recordingStarted) }

            if voiceNote {
                // A lost Shift release must never leave the microphone running.
                startToggleLimits(sessionID: sessionID)
            } else if settings.recordingMode == .holdToTalk, !recordingIntentActive {
                await finishRecording()
            } else if ToggleRecordingLimits.apply(to: settings.recordingMode, assistantShortcut: assistantShortcutActive) {
                startToggleLimits(sessionID: sessionID)
            }
        } catch {
            _ = recordingCoordinator.fail(sessionID)
            isRecording = false
            mediaPauser.dictationEnded()
            activeRecordingConfiguration = nil
            let message = CaptureErrorPresentation.message(for: error)
            lastError = message
            logger.error(
                "Recording start failed",
                metadata: ["error.code": "\((error as NSError).code)"]
            )
            DiagnosticsService.capture(
                error: error,
                category: "audio",
                code: String((error as NSError).code)
            )
            status = .failure(message)
        }
    }

    private func finishRecording(reason: CaptureStopReason = .userReleased) async {
        // Voice notes handle their own release, including while the mic opens.
        if isRecordingVoiceNote, reason == .userReleased { return }
        if case .preparing = recordingCoordinator.phase {
            status = .preparingMic
            return
        }
        guard case .recording(let sessionID) = recordingCoordinator.phase,
              recordingCoordinator.requestFinish(sessionID, reason: reason) else { return }
        await finishRecording(sessionID: sessionID, reason: reason)
    }

    private func finishRecording(sessionID: UUID, reason: CaptureStopReason) async {
        defer {
            updateDictationActivity()
            scheduleAfterDictationUpkeep()
        }
        dictationWarmUpTask?.cancel()
        dictationWarmUpTask = nil
        toggleLimitsTask?.cancel()
        toggleLimitsTask = nil
        toggleLimits = nil
        let finishStarted = ProcessInfo.processInfo.systemUptime
        lifecycleLogger.info("Finishing recording", metadata: ["event": "finish_started", "session": "\(sessionID)"])
        defer { lifecycleLogger.info("Recording finish returned", metadata: ["event": "finish_returned", "session": "\(sessionID)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - finishStarted) * 1000)"]) }

        // Registered for the whole finish, so a quit landing mid-finish waits for
        // the transcript instead of racing the store write.
        let workToken = pendingPersistWork.begin()
        finishWorkTokens[sessionID] = workToken
        defer {
            finishWorkTokens[sessionID] = nil
            pendingPersistWork.end(workToken)
        }

        isRecording = false
        recordingStartedAt = nil
        meetingCapture.dictationEnded()
        mediaPauser.dictationEnded()
        DiagnosticsService.breadcrumb(
            category: "recording",
            metadata: ["phase": "finishing", "stop_reason": reason.diagnosticName]
        )

        let pasteTarget = pasteTargetApplication
        if voiceNoteSession == sessionID {
            pasteTargetApplication = nil
            voiceNoteSession = nil
            let audio = live.finish(reason: reason)
            _ = recordingCoordinator.didFinish(sessionID)
            if settings.playSounds { soundService.play(.recordingStopped) }
            status = .delivering
            let outcome = await deliverVoiceNote(audio, into: pasteTarget)
            if canUpdateLifecycleUI(for: sessionID) { status = outcome }
            return
        }

        status = .transcribing
        var configuration = activeRecordingConfiguration ?? makeTranscriptionConfiguration()
        activeRecordingConfiguration = nil
        pasteTargetApplication = nil
        if let lookup = websiteLookup {
            // Normally finished long ago; bounded by the reader's own budget.
            websiteLookup = nil
            configuration.writing = await assistant.resolveWritingStyle(lookup.value)
            live.setTone(configuration.writing.tone)
        }
        if configuration.purpose == .dictation {
            lastWritingStyle = DictationStyleReceipt(resolution: configuration.writing, appName: pasteTarget?.localizedName)
        }
        let result = live.finish(reason: reason)
        lifecycleLogger.info("Capture stopped", metadata: ["event": "decode_returned", "session": "\(sessionID)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - finishStarted) * 1000)", "samples": "\(result.totalSampleCount)"])
        _ = recordingCoordinator.didFinish(sessionID)

        if configuration.playSounds { soundService.play(.recordingStopped) }
        liveText = ""

        // Transcribe the captured samples (includes the Apple Speech fallback).
        if canUpdateLifecycleUI(for: sessionID) { status = .transcribing }
        await transcribeCapturedSamples(
            result.samples,
            conversionFailures: result.conversionFailureCount,
            capturedAudioURL: result.audioURL,
            totalSampleCount: result.totalSampleCount,
            stopReason: reason,
            pasteTarget: pasteTarget,
            configuration: configuration,
            sessionID: sessionID
        )

        if reason == .deviceDisconnected, canUpdateLifecycleUI(for: sessionID) {
            if CapturedAudioValidation.shouldDismissEmptyDeviceInterruption(
                stopReason: reason,
                totalSampleCount: result.totalSampleCount
            ) {
                // A device change can end the capture before its first
                // usable buffer. It is a discarded capture, not a failed
                // transcription; leave the next hotkey press immediately
                // available and keep the interruption visible in diagnostics.
                lifecycleLogger.info(
                    "Capture discarded after microphone route interruption",
                    metadata: [
                        "event": "capture_discarded",
                        "reason": "device_interruption",
                        "conversion_failures": "\(result.conversionFailureCount)"
                    ]
                )
                DiagnosticsService.breadcrumb(
                    category: "recording",
                    metadata: [
                        "phase": "capture_discarded",
                        "reason": "device_interruption"
                    ]
                )
                status = .idle
            } else if case .failure = status {
                // Preserve the actionable transcription/storage failure.
            } else {
                status = .success("Microphone changed; partial transcript saved")
            }
        }

        if result.storageFailed, canUpdateLifecycleUI(for: sessionID) {
            // The spool stopped taking audio mid-recording (usually a full disk):
            // whatever was delivered covers only the audio before that point, and
            // an empty capture is a storage problem, not a microphone one.
            status = .failure(result.totalSampleCount == 0
                ? "Couldn't save the recording — free up disk space and try again"
                : "Disk full: the recording stopped early and later speech is missing")
        }
    }

    /// Whether the voice note key could still be down. Secure Input hides an
    /// observed key's release, so the key counts as up while it is on.
    private func voiceNoteKeyMightBeHeld() -> Bool {
        guard !voiceNoteKeyHiddenBySecureInput() else { return false }
        let flags = KeyModifiers(rawValue: UInt(NSEvent.modifierFlags.rawValue))
        return VoiceNoteShortcut.mightBeHeld(hotkeyMonitor?.voiceNoteShortcut?.combo ?? settings.voiceNoteHotkey, flags: flags)
    }

    /// A registered hot key keeps working under Secure Input; an observed key does not.
    private func voiceNoteKeyHiddenBySecureInput() -> Bool {
        !(hotkeyMonitor?.voiceNoteShortcut?.isRegistered ?? false) && SecureInputMonitor.isHeldByAnotherProcess()
    }

    func copyVoiceNote(_ url: URL) async {
        let result = await voiceNotePasteService.deliverVoiceNote(url, into: nil)
        guard canUpdateLifecycleUI(for: nil) else { return }
        if result == .copied {
            status = .success("Voice note copied")
        } else {
            if !FileManager.default.fileExists(atPath: url.path) { lastVoiceNote = nil }
            status = .failure("Couldn’t copy the voice note. Check that the file is still available.")
        }
    }

    func deliverVoiceNote(_ audio: CapturedAudio, into target: NSRunningApplication?) async -> AppStatus {
        guard let url = audio.audioURL, audio.totalSampleCount > 0 else {
            discardCapturedAudio(audio.audioURL)
            return .failure(audio.storageFailed
                ? "Couldn’t save the voice note. Check disk space."
                : "No audio recorded. Hold \(settings.voiceNoteHotkey.displayName) and try again.")
        }
        lastVoiceNote = url
        if audio.storageFailed { return .failure("Disk full. Open Dictate to recover the partial voice note.") }
        guard audio.stopReason == .userReleased else {
            return .failure("Recording stopped early. Open Dictate to recover the voice note.")
        }
        switch await voiceNotePasteService.deliverVoiceNote(url, into: target) {
        case .posted: return .success("Voice note ready")
        case .copied: return .success("Voice note copied. Use ⌘V to paste.")
        case .failed: return .failure("Couldn’t copy the voice note. Open Dictate to find the file.")
        }
    }

    /// Checks toggle limits once a second. For a voice note, also check for
    /// a missing Shift release. Give an event already in the queue time to run.
    private func startToggleLimits(sessionID: UUID) {
        toggleLimitsTask?.cancel()
        toggleSpeechHeard = false
        toggleLimits = ToggleRecordingLimits(startedAt: ProcessInfo.processInfo.systemUptime)
        toggleLimitsTask = Task { @MainActor [weak self] in
            var missedRelease = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.recordingCoordinator.phase == .recording(sessionID),
                      var limits = self.toggleLimits else { return }
                if self.voiceNoteSession == sessionID {
                    let released = !self.voiceNoteKeyMightBeHeld()
                    if (missedRelease && released) || self.voiceNoteKeyHiddenBySecureInput() {
                        self.discardDictation()
                        return
                    }
                    missedRelease = released
                }
                let now = ProcessInfo.processInfo.systemUptime
                if self.toggleSpeechHeard {
                    limits.noteSpeech(at: now)
                    self.toggleSpeechHeard = false
                    self.toggleLimits = limits
                }
                guard let limit = limits.autoStop(at: now) else { continue }
                self.lifecycleLogger.notice("Toggle recording stopped automatically", metadata: [
                    "event": "recording_auto_stopped", "session": "\(sessionID)", "auto_stop": "\(limit.rawValue)",
                    "elapsed_ms": "\((now - limits.startedAt) * 1000)"
                ])
                // Its own task: the finish cancels this one.
                Task { await self.finishRecording(reason: .autoStopped(limit)) }
                return
            }
        }
    }

    #if DEBUG
    /// Tests only: runs a stopped capture through transcription and delivery the
    /// way `finishRecording` does, without a microphone.
    func completeCaptureForTesting(samples: [Float], totalSampleCount: Int? = nil, audioURL: URL,
                                   stopReason: CaptureStopReason) async {
        let sessionID = UUID()
        latestRecordingSessionID = sessionID
        await transcribeCapturedSamples(
            samples, conversionFailures: 0, capturedAudioURL: audioURL,
            totalSampleCount: totalSampleCount ?? samples.count, stopReason: stopReason,
            pasteTarget: nil, configuration: makeTranscriptionConfiguration(), sessionID: sessionID
        )
    }
    #endif

    /// Off the release-to-paste path: confirm the microphone grant the press
    /// trusted, then ready the engine for the next press.
    private func scheduleAfterDictationUpkeep() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard let self, self.recordingCoordinator.phase == .idle else { return }
            self.refreshMicrophonePermission()
            self.prepareNextCapture()
        }
    }

    private func handleAudioConfigurationChange() {
        guard case .recording = recordingCoordinator.phase else { return }
        logger.error("Active microphone configuration changed")
        DiagnosticsService.breadcrumb(
            category: "audio",
            metadata: ["phase": "recording", "stop_reason": "device_disconnected"]
        )
        Task { await finishRecording(reason: .deviceDisconnected) }
    }

    private func handleMicrophoneAuthorizationTransition(
        from previous: MicrophoneAuthorizationState
    ) {
        let current = microphonePermission.authorizationState
        guard current != previous else { return }
        logger.info(
            "Microphone authorization changed",
            metadata: ["authorization.state": "\(current.rawValue)"]
        )
        if current == .authorized {
            refreshDevices()
            prepareNextCapture()
        }
    }

    /// Persist captured audio for interrupted-decode recovery, then transcribe
    /// the saved file.
    private func transcribeCapturedSamples(
        _ samples: [Float],
        conversionFailures: Int,
        capturedAudioURL: URL?,
        totalSampleCount: Int,
        stopReason: CaptureStopReason,
        pasteTarget: NSRunningApplication?,
        configuration: TranscriptionJobConfiguration,
        sessionID: UUID
    ) async {
        guard totalSampleCount > 0 else {
            let isDeviceInterruption = stopReason == .deviceDisconnected
            // Buffers that all failed to convert look identical to silence at this
            // point, so the failure count is the only way to tell the user why.
            if conversionFailures > 0, !isDeviceInterruption {
                logger.error(
                    "Capture yielded no usable audio",
                    metadata: ["audio.conversion.failures": "\(conversionFailures)"]
                )
                DiagnosticsService.capture(
                    error: AudioCaptureServiceError.conversionFailed("all buffers"),
                    category: "audio",
                    code: String(conversionFailures)
                )
            } else {
                discardCapturedAudio(capturedAudioURL)
            }
            if canUpdateLifecycleUI(for: sessionID) {
                if conversionFailures > 0, !isDeviceInterruption {
                    status = .failure("Microphone audio could not be converted — try another microphone")
                } else {
                    status = .idle
                }
            }
            return
        }

        if conversionFailures == 0,
           let discardReason = CapturedAudioValidation.discardReason(
               totalSampleCount: totalSampleCount,
               residentSamples: samples
           ) {
            lifecycleLogger.info(
                "Capture discarded before transcription",
                metadata: [
                    "event": "capture_discarded",
                    "reason": "\(discardReason.rawValue)",
                    "samples": "\(totalSampleCount)"
                ]
            )
            DiagnosticsService.breadcrumb(
                category: "recording",
                metadata: [
                    "phase": "capture_discarded",
                    "reason": discardReason.rawValue
                ]
            )
            discardCapturedAudio(capturedAudioURL)
            if canUpdateLifecycleUI(for: sessionID) {
                // A short, silent capture: say so, or the hotkey looks ignored.
                status = discardReason == .silent ? .failure("No speech detected") : .idle
            }
            return
        }
        guard let url = capturedAudioURL else {
            handleStorageError(CocoaError(.fileNoSuchFile), message: "Recording failed")
            return
        }
        var configuration = configuration
        configuration.discardsWithoutSpeech = conversionFailures == 0
            && totalSampleCount == samples.count
            && !BoundedDecodeWindowPolicy.containsAudibleActivity(samples)
        if case .autoStopped(let limit) = stopReason {
            configuration.autoStop = limit
            // Nothing reached the speech line: if the recognizer agrees, it is an
            // ordinary empty recording, not a failure to retry.
            if limit == .noSpeech { configuration.discardsWithoutSpeech = true }
        }
        let record = TranscriptRecord(
            text: "",
            audioFilePath: url.path,
            createdAt: Date(),
            status: .transcribing,
            durationSeconds: Double(totalSampleCount) / 16_000,
            model: configuration.engine.modelIdentifier,
            engine: configuration.engine.rawValue,
            language: configuration.language,
            appCategory: configuration.writing.category,
            captureIntent: configuration.captureIntent
        )
        // History is best-effort here: the audio is on disk and the recognizer
        // does not need the record, so a full disk or an unwritable history must
        // not stop the transcript from being delivered.
        do {
            try store.add(record)
        } catch {
            noteHistoryFailure(error)
        }
        records = store.records
        if canUpdateLifecycleUI(for: sessionID) {
            selectedRecordID = record.id
        }
        await transcribeRecording(
            record,
            pasteTarget: pasteTarget,
            configuration: configuration,
            sessionID: sessionID
        )
    }

    private func discardCapturedAudio(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func transcribeRecording(
        _ record: TranscriptRecord,
        pasteTarget: NSRunningApplication?,
        configuration: TranscriptionJobConfiguration,
        sessionID: UUID?
    ) async {
        guard !activeTranscriptionIDs.contains(record.id) else { return }
        let isRetry = sessionID == nil

        activeTranscriptionIDs.insert(record.id)
        isTranscribing = true
        do {
            try store.markTranscribing(id: record.id)
        } catch {
            // Best-effort, like every history write on this path: the decode only
            // needs the audio file.
            noteHistoryFailure(error, updatesUI: canUpdateLifecycleUI(for: sessionID))
        }
        records = store.records
        if canUpdateLifecycleUI(for: sessionID) {
            status = .transcribing
        }

        defer {
            activeTranscriptionIDs.remove(record.id)
            isTranscribing = !activeTranscriptionIDs.isEmpty
        }

        do {
            let recognitionStarted = ProcessInfo.processInfo.systemUptime
            lifecycleLogger.info("Dictation stage started", metadata: ["event": "stage_started", "stage": "recognition", "session": "\(sessionID ?? record.id)"])
            let audioURL = URL(fileURLWithPath: record.audioFilePath)
            let backstop = Self.recognitionBackstopSeconds(
                forAudioSeconds: record.durationSeconds ?? Self.estimatedAudioSeconds(of: audioURL),
                engine: configuration.engine,
                allowAppleFallback: configuration.allowAppleFallback
            )
            let transcription = transcription
            let outcome: TranscriptionOutcome
            do {
                // The engines carry their own decode deadlines; this backstop sits
                // well above them so that nothing on the path — model preparation,
                // a decode that never returns, the Apple Speech fallback — can hold
                // `isTranscribing` and the HUD forever. A timed-out record fails
                // and stays retryable.
                outcome = try await withAbandoningDeadline(seconds: backstop) {
                    try await transcription.transcribe(
                        audioURL: audioURL,
                        kind: configuration.engine,
                        language: configuration.language,
                        allowAppleFallback: configuration.allowAppleFallback,
                        hints: configuration.hints
                    )
                }
            } catch AsyncTimeoutError.timedOut {
                lifecycleLogger.warning("Recognition backstop fired", metadata: ["event": "recognition_timeout", "session": "\(sessionID ?? record.id)", "timeout.seconds": "\(Int(backstop))"])
                throw TranscriptionError.timedOut(seconds: Int(backstop))
            }
            lifecycleLogger.info("Dictation stage finished", metadata: ["event": "stage_finished", "stage": "recognition", "session": "\(sessionID ?? record.id)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - recognitionStarted) * 1000)"])
            let translationStarted = ProcessInfo.processInfo.systemUptime
            let english = await englishText(for: outcome.result.text, configuration: configuration)
            if english.translated || english.notice != nil {
                lifecycleLogger.info("Dictation stage finished", metadata: ["event": "stage_finished", "stage": "translation", "session": "\(sessionID ?? record.id)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - translationStarted) * 1000)", "outcome": english.translated ? "translated" : "kept"])
            }
            let cleaned = await cleanupText(english.text, configuration: configuration)
            let text_processingStarted = ProcessInfo.processInfo.systemUptime
            lifecycleLogger.info("Dictation stage started", metadata: ["event": "stage_started", "stage": "text_processing", "session": "\(sessionID ?? record.id)"])
            let processed = await Task.detached(priority: .userInitiated) {
                let started = ProcessInfo.processInfo.systemUptime
                let text = AssistantTextProcessing.finish(cleaned.text, usesCleanup: configuration.cleanupModel != nil, tone: configuration.writing.tone,
                    vocabulary: configuration.vocabulary, formatting: configuration.formatting,
                    recognizeCorrections: configuration.recognizeCorrections)
                let completed = ProcessInfo.processInfo.systemUptime
                return (text: text, workSeconds: completed - started, completed: completed)
            }.value
            let resumed = ProcessInfo.processInfo.systemUptime
            let finalText = processed.text
            lifecycleLogger.info("Dictation stage finished", metadata: ["event": "stage_finished", "stage": "text_processing", "session": "\(sessionID ?? record.id)", "elapsed_ms": "\((resumed - text_processingStarted) * 1000)", "worker_elapsed_ms": "\(processed.workSeconds * 1000)", "resume_delay_ms": "\(max(0, resumed - processed.completed) * 1000)"])
            let history_saveStarted = ProcessInfo.processInfo.systemUptime
            lifecycleLogger.info("Dictation stage started", metadata: ["event": "stage_started", "stage": "history_save", "session": "\(sessionID ?? record.id)"])
            // A quick capture's draft is its delivery. Save it before History
            // marks the record done (and "Don't save history" drops its audio),
            // so a draft that can't be saved leaves a failed, retryable record.
            if configuration.deliversText, configuration.purpose == .quickCapture {
                guard assistant.saveLocalDraft(finalText, kind: configuration.quickKind,
                                               clientReference: configuration.clientReference,
                                               accountIdentity: configuration.accountIdentity) != nil else {
                    throw QuickCaptureDraftError(reason: assistant.message)
                }
            }
            var historySaved = true
            do {
                try store.markTranscribed(
                    id: record.id,
                    text: finalText,
                    durationSeconds: outcome.result.duration,
                    model: outcome.engine.modelIdentifier,
                    engine: outcome.engine.rawValue,
                    language: outcome.result.language,
                    rawRecognition: outcome.result.text,
                    appCategory: configuration.writing.category
                )
                recordDictionaryUsage(raw: outcome.result.text, final: finalText, configuration: configuration)
            } catch {
                // A recognized transcript is still delivered; only History missed it.
                historySaved = false
                noteHistoryFailure(error, updatesUI: canUpdateLifecycleUI(for: sessionID))
            }
            lifecycleLogger.info("Dictation stage finished", metadata: ["event": "stage_finished", "stage": "history_save", "session": "\(sessionID ?? record.id)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - history_saveStarted) * 1000)"])
            let ui_updateStarted = ProcessInfo.processInfo.systemUptime
            lifecycleLogger.info("Dictation stage started", metadata: ["event": "stage_started", "stage": "ui_update", "session": "\(sessionID ?? record.id)"])
            records = store.records
            let mayUpdateUI = canUpdateLifecycleUI(for: sessionID)
            if mayUpdateUI {
                selectedRecordID = record.id
            }
            lifecycleLogger.info("Dictation stage finished", metadata: ["event": "stage_finished", "stage": "ui_update", "session": "\(sessionID ?? record.id)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - ui_updateStarted) * 1000)"])
            if configuration.playSounds, mayUpdateUI {
            let completion_soundStarted = ProcessInfo.processInfo.systemUptime
            lifecycleLogger.info("Dictation stage started", metadata: ["event": "stage_started", "stage": "completion_sound", "session": "\(sessionID ?? record.id)"])

                soundService.play(.transcriptionSucceeded)
            lifecycleLogger.info("Dictation stage finished", metadata: ["event": "stage_finished", "stage": "completion_sound", "session": "\(sessionID ?? record.id)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - completion_soundStarted) * 1000)"])
            }
            logger.info(
                "Transcription completed",
                metadata: [
                    "transcription.engine": "\(outcome.engine.rawValue)",
                    "transcription.retry": "\(isRetry)"
                ]
            )
            activeTranscriptionIDs.remove(record.id)
            isTranscribing = !activeTranscriptionIDs.isEmpty
            recordSuccessfulDictation(text: finalText, rawText: outcome.result.text,
                                      speakingSeconds: outcome.result.duration ?? record.durationSeconds,
                                      engine: outcome.engine.rawValue, appBundleID: pasteTarget?.bundleIdentifier,
                                      configuration: configuration)
            guard configuration.deliversText else {
                if mayUpdateUI {
                    status = historySaved ? .success("Retry saved to History") : .failure("Could not save transcript")
                }
                return
            }
            if let autoStop = configuration.autoStop, configuration.purpose == .dictation {
                deliverAutoStopped(finalText, autoStop: autoStop, configuration: configuration,
                                   recordID: historySaved ? record.id : nil, mayUpdateUI: mayUpdateUI)
                return
            }
            await deliver(
                finalText,
                pasteTarget: pasteTarget,
                delivery: configuration.delivery,
                mayUpdateStatus: mayUpdateUI,
                purpose: configuration.purpose,
                quickKind: configuration.quickKind,
                clientReference: configuration.clientReference,
                accountIdentity: configuration.accountIdentity,
                sessionID: sessionID
            )
        } catch let error where configuration.discardsWithoutSpeech && Self.isNoSpeechError(error) {
            // A quiet capture the recognizer also found empty (a held hotkey with
            // nothing said, a muted mic): nothing to recover, so no retry entry and
            // no failure sound — the same outcome as the pre-recognition discard.
            lifecycleLogger.info("Capture discarded after recognition", metadata: ["event": "capture_discarded", "reason": "silent", "session": "\(sessionID ?? record.id)"])
            do {
                try store.delete(id: record.id)
            } catch {
                noteHistoryFailure(error, updatesUI: canUpdateLifecycleUI(for: sessionID))
            }
            // The record may never have reached History; the audio still goes.
            discardCapturedAudio(URL(fileURLWithPath: record.audioFilePath))
            records = store.records
            if selectedRecordID == record.id {
                selectedRecordID = records.first?.id
            }
            if canUpdateLifecycleUI(for: sessionID) {
                if let autoStop = configuration.autoStop {
                    status = .success(autoStop.nothingSaidMessage)
                    autoStopNotice = AutoStopNotice(message: autoStop.nothingSaidMessage, recordID: nil)
                } else {
                    status = .failure("No speech detected")
                }
            }
        } catch {
            do {
                try store.markFailed(id: record.id, message: error.localizedDescription)
            } catch {
                handleStorageError(error, message: "Could not update failed transcript",
                                   updatesUI: canUpdateLifecycleUI(for: sessionID))
            }
            records = store.records
            let mayUpdateUI = canUpdateLifecycleUI(for: sessionID)
            if mayUpdateUI {
                selectedRecordID = record.id
                lastError = error.localizedDescription
            }
            logger.warning(
                "Transcription failed; queued for retry",
                metadata: [
                    "error.code": "\((error as NSError).code)",
                    "transcription.engine": "\(configuration.engine.rawValue)",
                    "transcription.retry": "\(isRetry)"
                ]
            )
            DiagnosticsService.capture(
                error: error,
                category: "recording",
                code: String((error as NSError).code)
            )
            if mayUpdateUI {
                status = .failure(error is QuickCaptureDraftError
                    ? "Draft not saved; queued for retry" : "Transcription failed; queued for retry")
                if configuration.playSounds { soundService.play(.transcriptionFailed) }
            }
        }
    }

    #if DEBUG
    /// Invoked only by the opt-in verification command; exercises the real paste path.
    func verifyCorrectionPaste() {
        guard let target = (NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "agency.thatworks.WhiskerFlow.AcceptanceEditor" }) ?? NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.TextEdit" })) else { return }
        guard let url = target.bundleURL else { return }
        Task { @MainActor in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            guard let opened = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration) else { return }
            await deliver("Please send the report to Mark before Friday.", pasteTarget: opened,
                    delivery: .pasteAtCursor, mayUpdateStatus: true)
        }
    }
    func verifySelectionPreview() {
        guard let target = (NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "agency.thatworks.WhiskerFlow.AcceptanceEditor" }) ?? NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.TextEdit" })),
              let url = target.bundleURL else { return }
        Task { @MainActor in
            let configuration = NSWorkspace.OpenConfiguration(); configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            guard assistant.captureSelection(), assistant.rewriteInput == "Please send the report to Mark before Friday." else {
                assistant.clearSelection(); assistant.message = "Select the complete synthetic verification sentence in TextEdit."; return
            }
            assistant.rewritePreview = "Please send the summary to Marc before Thursday."
            assistant.message = "Synthetic preview for local replacement verification; no AI request was sent."
        }
    }
    #endif

    func deliver(
        _ text: String,
        pasteTarget: NSRunningApplication?,
        delivery: DeliveryMode,
        mayUpdateStatus: Bool,
        purpose: AssistantController.CapturePurpose = .dictation,
        quickKind: AssistantRecordKind = .note,
        clientReference: String? = nil,
        accountIdentity: String? = nil,
        sessionID: UUID? = nil
    ) async {
        let deliveryStarted = ProcessInfo.processInfo.systemUptime
        let deliveryID = UUID()
        var deliveryOutcome = "failed"
        var deliveryDetail = PasteDeliveryReceipt.Detail.none
        // Recognition has completed. Destination verification is separate work
        // and must not keep dictation controls in their transcription state.
        if mayUpdateStatus && canUpdateLifecycleUI(for: sessionID) {
            latestDeliveryID = deliveryID
            isTranscribing = false
            status = .delivering
        }
        lifecycleLogger.info("Text delivery started", metadata: ["event": "paste_started", "session": "\(sessionID?.uuidString ?? "")"])
        defer { lifecycleLogger.info("Text delivery returned", metadata: ["event": "paste_returned", "session": "\(sessionID?.uuidString ?? "")", "outcome": "\(deliveryOutcome)", "paste_detail": "\(deliveryDetail.rawValue)", "elapsed_ms": "\((ProcessInfo.processInfo.systemUptime - deliveryStarted) * 1000)"]) }
        if purpose != .dictation {
            switch purpose {
            case .quickCapture:
                // Saved before History marked the transcript done; see transcribeRecording.
                break
            case .selectionInstruction:
                guard mayUpdateStatus else { return }
                // Spoken instructions are captured locally; the user explicitly requests the preview.
                assistantVoiceInstruction = String(text.prefix(500))
                assistant.message = "Instruction captured. Review it in Assistant, then generate a preview."
            case .dictation: break
            }
            deliveryOutcome = "success"
            if mayUpdateStatus && latestDeliveryID == deliveryID && canUpdateLifecycleUI(for: sessionID) { status = .success(assistant.message ?? "Ready in Assistant") }
            return
        }
        switch delivery {
        case .copyOnly:
            pasteService.copy(text)
            deliveryOutcome = "copied"
            if mayUpdateStatus && latestDeliveryID == deliveryID && canUpdateLifecycleUI(for: sessionID) { status = .success("Copied to clipboard") }
        case .pasteAtCursor:
            // The text lands as soon as the keystroke is posted; insertion
            // verification (and clipboard restoration) can take up to a second
            // more, so report the paste then rather than holding "Pasting…".
            let receipt = await pasteService.paste(text, into: pasteTarget, replacing: nil) { [weak self] in
                guard let self, mayUpdateStatus, self.latestDeliveryID == deliveryID,
                      self.canUpdateLifecycleUI(for: sessionID) else { return }
                self.status = .success("Pasted")
            }
            deliveryOutcome = receipt.state.rawValue
            deliveryDetail = receipt.detail
            hasAccessibilityPermission = pasteService.hasAccessibilityPermission
            if mayUpdateStatus && latestDeliveryID == deliveryID && canUpdateLifecycleUI(for: sessionID) {
                lastPasteReceipt = receipt
                let final: AppStatus = receipt.state == .failed ? .failure(receipt.message) : .success(receipt.message)
                // Reassigning an equal status would re-arm the HUD's hide timer.
                if status != final { status = final }
            }
        }
    }

    /// A toggle recording that stopped itself: never pasted, since nobody may be
    /// at the keyboard. "Copy only" still copies, as it always does. When History
    /// did not keep the text ("Don't save history", or the save failed), the
    /// clipboard is the only way back to it, so it is copied there instead of
    /// being lost.
    private func deliverAutoStopped(_ text: String, autoStop: ToggleAutoStop, configuration: TranscriptionJobConfiguration,
                                    recordID: UUID?, mayUpdateUI: Bool) {
        let savedID = recordID.flatMap { id in records.contains { $0.id == id } ? id : nil }
        let copies = configuration.delivery == .copyOnly || savedID == nil
        if copies { pasteService.copy(text) }
        guard mayUpdateUI else { return }
        let message = autoStop.savedMessage(inHistory: savedID != nil, copiedToClipboard: copies)
        status = .success(message)
        autoStopNotice = AutoStopNotice(message: message, recordID: savedID)
    }

    func retryFailedPaste() async {
        guard !isRecording, !isTranscribing, !assistant.busy, let receipt = lastPasteReceipt,
              receipt.state == .failed, let selection = receipt.retrySelection else { return }
        assistant.busy = true
        let next = await pasteService.paste(receipt.text, into: selection.application, replacing: selection)
        assistant.busy = false
        if !isRecording && !isTranscribing { lastPasteReceipt = next }
    }

    func replaceAssistantSelection() async {
        guard !assistant.busy, !isRecording, !isTranscribing,
              let selection = assistant.selection, !assistant.rewritePreview.isEmpty else { return }
        assistant.busy = true
        let receipt = await pasteService.paste(assistant.rewritePreview, into: selection.application, replacing: selection)
        assistant.busy = false
        assistant.message = receipt.message
        lastPasteReceipt = receipt
        if receipt.state == .verified { assistant.clearSelection() }
    }

    /// Starts reading the target browser's tab without delaying the microphone.
    private func startWebsiteLookup() {
        websiteLookup?.cancel()
        websiteLookup = nil
        guard let target = pasteTargetApplication,
              assistant.writingStyles.needsWebsiteLookup(bundleIdentifier: target.bundleIdentifier) else { return }
        let bundleIdentifier = target.bundleIdentifier
        let pid = target.processIdentifier
        websiteLookup = Task.detached(priority: .userInitiated) {
            AppContextReader.readBrowser(bundleIdentifier: bundleIdentifier, pid: pid)
        }
    }

    private func makeTranscriptionConfiguration() -> TranscriptionJobConfiguration {
        let accountReady = assistant.synchronizeAccount()
        let plan = settings.languagePlan
        var engine = dictationModelEngine
        var language = settings.resolvedLanguage
        var allowAppleFallback = settings.allowAppleFallback
        // Before macOS 26 Apple's dictation model is missing, and the record
        // fails as retryable: Parakeet would return confident nonsense for a
        // language outside its catalog rather than throw.
        if case .appleDictation(let locale) = plan.route {
            engine = .appleDictation
            language = locale
            // The older Apple recogniser sends most languages to Apple's
            // servers; nothing leaves the Mac, so there is no fallback here.
            allowAppleFallback = false
        }
        var formatting = settings.formatting
        formatting.language = plan.outputLanguage
        let writing = assistant.resolveWritingStyle(AppContext(bundleIdentifier: pasteTargetApplication?.bundleIdentifier))
        let usesCleanup = settings.cleanupEnabled && assistant.capturePurpose != .selectionInstruction && writing.tone != .literal
        return TranscriptionJobConfiguration(
            engine: engine,
            language: language,
            languagePlan: plan,
            vocabulary: dictationVocabulary(usesCleanup: usesCleanup, includesClient: accountReady),
            formatting: formatting,
            allowAppleFallback: allowAppleFallback,
            delivery: settings.delivery,
            playSounds: settings.playSounds,
            writing: writing,
            recognizeCorrections: assistant.saved.recognizeCorrections,
            cleanupModel: usesCleanup ? .gemma4E2B : nil,
            cleanupVariety: settings.cleanupVariety,
            hints: recognizerHints,
            purpose: assistant.capturePurpose,
            quickKind: assistant.quickCaptureKind,
            clientReference: accountReady ? assistant.saved.selectedClient : nil,
            accountIdentity: accountReady ? assistant.saved.accountIdentity : nil
        )
    }

    func configureCleanup() {
        cleanup.configure(model: .gemma4E2B, enabled: settings.cleanupEnabled)
        automaticCorrections.configure(enabled: settings.cleanupEnabled && settings.rememberCorrections)
        if settings.cleanupEnabled && !UIPreview.isEnabled && !isTestFixture { cleanup.prewarm(.gemma4E2B) }
    }

    private func cleanupText(_ text: String, configuration: TranscriptionJobConfiguration) async -> CleanupResult {
        guard let model = configuration.cleanupModel, configuration.writing.tone != .literal,
              configuration.purpose != .selectionInstruction else { return CleanupResult(text: text, outcome: "skipped") }
        return await cleanup.clean(text, model: model, vocabulary: configuration.vocabulary, variety: configuration.cleanupVariety)
    }

    /// Apple's speech model for the chosen language, if it isn't Parakeet's.
    private(set) var languageModelState: LanguageModelState = .notNeeded

    enum LanguageModelState: Equatable { case notNeeded, downloading, ready, unavailable }

    /// Readies the chosen language: downloads Apple's speech model for it when
    /// Parakeet doesn't speak it, and loads its translation model.
    func prepareDictationLanguage() {
        guard !UIPreview.isEnabled else { return }
        if case .appleDictation(let locale) = settings.languagePlan.route {
            languageModelState = .downloading
            let transcription = transcription
            Task { @MainActor [weak self] in
                let ready = await transcription.prepare(kind: .appleDictation, language: locale)
                guard let self, self.settings.languagePlan.route == .appleDictation(locale: locale) else { return }
                self.languageModelState = ready ? .ready : .unavailable
            }
        } else {
            languageModelState = .notNeeded
        }
        if let code = translationWarmUpLanguage {
            let translator = translator
            Task.detached(priority: .utility) { await translator.warmUp(from: code) }
        }
    }

    /// The language to warm the translator for, when one is chosen.
    private var translationWarmUpLanguage: String? {
        if case .language(let code) = settings.languagePlan.translationSource { return code }
        return nil
    }

    /// The transcript in English when the dictation language asks for it.
    /// Text that already reads as English is left alone (bilingual people
    /// switch). A failed translation keeps the words as heard, with a notice.
    private func englishText(for text: String, configuration: TranscriptionJobConfiguration) async
        -> (text: String, translated: Bool, notice: String?) {
        guard let source = configuration.languagePlan.translationSource else { return (text, false, nil) }
        let detected = DictationTextLanguage.detect(text)
        if detected == "en" { return (text, false, nil) }
        let code: String
        switch source {
        case .language(let chosen): code = chosen
        case .detected:
            guard let detected else { return (text, false, nil) }
            code = detected
        }
        let name = Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
        do {
            let english = try await translator.translate(text, from: code, displayName: name,
                                                         keep: configuration.hints.terms)
            return (english, true, nil)
        } catch {
            logger.warning("Translation failed", metadata: ["error.code": "\((error as NSError).code)"])
            let notice = (error as? LocalizedError)?.errorDescription ?? "Couldn't translate into English; pasted as heard."
            translationNotice = notice
            return (text, false, notice)
        }
    }

    private func canUpdateLifecycleUI(for sessionID: UUID?) -> Bool {
        guard recordingCoordinator.phase == .idle else { return false }
        // A background retry (no session) must not take the status over from a
        // dictation that is still transcribing or pasting after its release.
        guard let sessionID else { return finishWorkTokens.isEmpty }
        return latestRecordingSessionID == sessionID
    }

    #if DEBUG
    /// Tests only: stands in for a live dictation without a microphone. It is
    /// recording, or (`finishing`) released and still transcribing or pasting.
    func holdLiveDictationForTesting(finishing: Bool) {
        if finishing {
            let sessionID = UUID()
            latestRecordingSessionID = sessionID
            finishWorkTokens[sessionID] = UUID()
        } else if let sessionID = recordingCoordinator.requestStart() {
            latestRecordingSessionID = sessionID
            _ = recordingCoordinator.didStart(sessionID)
        }
    }
    #endif

    /// Budget for one whole recognition call: the sum of every deadline the path
    /// can legitimately spend — a cold model load, the engine's own decode budget,
    /// and the Apple Speech fallback — so the backstop only ever catches a wait no
    /// engine bounds. Every term is hardware-scaled and none is clamped, since the
    /// long-form, windowed and CLI budgets grow with the recording.
    nonisolated static func recognitionBackstopSeconds(
        forAudioSeconds duration: Double?,
        engine: TranscriptionEngineKind = .parakeetTDTv3,
        allowAppleFallback: Bool = true
    ) -> Double {
        // Unknown length: size the budgets like the engines' own unknown-length
        // ceiling rather than for a short clip.
        let seconds = max(0, duration ?? DecodeTimeoutPolicy.baseMaximumTimeout)
        let queuedDecode = DecodeTimeoutPolicy.gateQueueWait
        let engineBudget: Double
        switch engine {
        case .cohereTranscribe2:
            engineBudget = DecodeTimeoutPolicy.modelPreparationWait
                + queuedDecode + DecodeTimeoutPolicy.longFormTimeout(forAudioSeconds: seconds)
        case .parakeetTDTv3:
            // Sized for two decodes, from when a captured-samples decode could
            // fail over to the file decode; kept so the backstop is unchanged.
            engineBudget = DecodeTimeoutPolicy.modelPreparationWait
                + 2 * (queuedDecode + DecodeTimeoutPolicy.longFormTimeout(forAudioSeconds: seconds))
        case .appleSpeech:
            engineBudget = DecodeTimeoutPolicy.appleSpeechTimeout(forAudioSeconds: seconds)
        case .appleDictation:
            // A first use downloads the language's model.
            engineBudget = DecodeTimeoutPolicy.modelPreparationWait
                + DecodeTimeoutPolicy.appleSpeechTimeout(forAudioSeconds: seconds)
        }
        let fallbackBudget = allowAppleFallback && engine != .appleSpeech
            ? DecodeTimeoutPolicy.appleSpeechTimeout(forAudioSeconds: seconds) : 0
        let margin = 60 * DecodeTimeoutPolicy.hardwareScale
        return engineBudget + fallbackBudget + margin
    }

    /// The recognizer ran and found no words — as opposed to failing to run.
    nonisolated static func isNoSpeechError(_ error: any Error) -> Bool {
        switch error {
        case TranscriptionError.emptyTranscript:
            return true
        default:
            return false
        }
    }

    /// Recordings are 16 kHz mono 16-bit WAV, so the size gives the duration
    /// without opening the file.
    nonisolated static func estimatedAudioSeconds(of url: URL) -> Double? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
            return nil
        }
        return max(0, size.doubleValue - 44) / 32_000
    }

    private func normalizeInterruptedRecords() {
        for record in store.records where record.status.isInProgress {
            do {
                try store.markFailed(
                    id: record.id,
                    message: "Interrupted before transcription finished. Retry this recording."
                )
            } catch {
                handleStorageError(error, message: "Could not recover interrupted transcript")
            }
        }
    }

    /// Reports a history write that failed on the dictation path without failing
    /// the dictation itself: the transcript is still delivered.
    /// `updatesUI: false` logs without touching a live dictation's error.
    private func noteHistoryFailure(_ error: Error, updatesUI: Bool = true) {
        logger.error(
            "History write failed",
            metadata: ["error.code": "\((error as NSError).code)"]
        )
        DiagnosticsService.capture(
            error: error,
            category: "storage",
            code: String((error as NSError).code)
        )
        if updatesUI { lastError = error.localizedDescription }
    }

    private func handleStorageError(_ error: Error, message: String, updatesUI: Bool = true) {
        logger.error(
            "Storage failure",
            metadata: ["error.code": "\((error as NSError).code)"]
        )
        DiagnosticsService.capture(
            error: error,
            category: "storage",
            code: String((error as NSError).code)
        )
        guard updatesUI else { return }
        lastError = error.localizedDescription
        status = .failure(message)
    }
}

extension InsightsStore {
    static func defaultStore() -> InsightsStore {
        InsightsStore(databaseURL: StorageLocations.applicationSupportRootOrTemporary().appendingPathComponent("insights.sqlite"))
    }

    static func temporaryStore() -> InsightsStore {
        InsightsStore(databaseURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("WhiskerFlow-insights-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("insights.sqlite"))
    }
}

extension TranscriptStore {
    static func defaultStore() -> TranscriptStore {
        let root = StorageLocations.applicationSupportRootOrTemporary()
        return TranscriptStore(
            fileURL: root.appendingPathComponent("transcripts.json"),
            recordingsDirectory: AudioFileWriter.recordingsDirectoryURL()
        )
    }
}

/// How one dictation was written, for the Dictate screen.
struct DictationStyleReceipt: Equatable {
    var resolution: WritingStyleResolution
    var appName: String?
}

extension DictationStyleReceipt {
    var description: String {
        let style = "\(resolution.category.displayName) · \(resolution.tone.displayName)"
        guard let appName else { return "Written as \(style)" }
        switch resolution.source {
        case .website: return "Written as \(style) for a website in \(appName)"
        case .appOverride: return "Written as \(style) · your setting for \(appName)"
        case .builtInApp, .fallback: return "Written as \(style) for \(appName)"
        }
    }
}

/// A quick capture was transcribed but its draft couldn't be saved, so the
/// History record fails and stays retryable instead of reporting success.
struct QuickCaptureDraftError: LocalizedError {
    var reason: String?
    var errorDescription: String? { "The draft wasn't saved. \(reason ?? "")".trimmingCharacters(in: .whitespaces) }
}
