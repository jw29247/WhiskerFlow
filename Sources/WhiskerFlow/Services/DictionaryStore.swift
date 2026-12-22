import Foundation
import Observation
import WhiskerFlowAppSupport
import WhiskerFlowCore

/// The personal Dictionary, persisted beside the correction log on this Mac.
///
/// On first launch the pre-Dictionary vocabulary (a UserDefaults blob) is
/// migrated into it. That blob is left in place untouched, so going back to an
/// older build still finds the user's rules.
@MainActor @Observable
final class DictionaryStore {
    private(set) var dictionary: UserDictionary
    private(set) var errorMessage: String?
    @ObservationIgnored private let fileURL: URL?
    /// An unreadable file is never overwritten: the original is kept for
    /// recovery, and the legacy vocabulary keeps dictation working meanwhile.
    @ObservationIgnored private var loadFailed = false

    @ObservationIgnored private var unlockObserver: NSObjectProtocol?

    init(fileURL: URL? = nil, legacyVocabulary: Vocabulary = Vocabulary(), now: Date = Date()) {
        self.fileURL = fileURL
        dictionary = .migrating(from: legacyVocabulary, at: now)
        guard let fileURL else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { save(dictionary); return }
        load()
        // Builds up to 2.3.0 saved this file so that macOS 27 can't open it while
        // the screen is locked. Launched then, wait for the unlock and read it.
        guard loadFailed else { return }
        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.retryLoading() }
        }
    }

    deinit {
        if let unlockObserver { DistributedNotificationCenter.default().removeObserver(unlockObserver) }
    }

    private func load() {
        guard let fileURL else { return }
        do {
            var loaded = try JSONDecoder().decode(UserDictionary.self, from: Data(contentsOf: fileURL))
            loadFailed = false
            errorMessage = nil
            // Earlier builds migrated a blank legacy rule as an empty entry.
            let count = loaded.entries.count
            loaded.entries.removeAll { $0.origin == .migrated && $0.heard.isEmpty && $0.written.isEmpty }
            dictionary = loaded
            let protection = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.protectionKey] as? FileProtectionType
            if loaded.entries.count != count || protection == .completeUnlessOpen { save(loaded) }
        } catch {
            loadFailed = true
            errorMessage = "Your corrections file could not be opened, so changes won’t be saved. The original file has been kept."
        }
    }

    /// Reads the file again after a launch that couldn't, and adds anything
    /// entered since then.
    func retryLoading() {
        guard loadFailed else { return }
        let session = dictionary.entries.filter { $0.origin != .migrated }
        load()
        guard !loadFailed, !session.isEmpty else { return }
        update { saved in
            saved.entries += session.filter { entry in !saved.entries.contains { $0.pair == entry.pair } }
        }
    }

    static func defaultStore(legacyVocabulary: Vocabulary) -> DictionaryStore {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return DictionaryStore(fileURL: root.appendingPathComponent("WhiskerFlow/Dictionary/dictionary.json"),
                               legacyVocabulary: legacyVocabulary)
    }

    var entries: [DictionaryEntry] { dictionary.entries }
    var vocabulary: Vocabulary { dictionary.vocabulary }
    /// AI-approved hints need sentence context and must not become blind
    /// replacements when Cleanup is switched off.
    var explicitVocabulary: Vocabulary { UserDictionary(entries: entries.filter { $0.origin != .learned }).vocabulary }

    func update(_ change: (inout UserDictionary) -> Void) {
        var next = dictionary
        change(&next)
        guard next != dictionary else { return }
        save(next)
    }

    func add(_ entry: DictionaryEntry) {
        update { $0.entries.append(entry) }
    }

    func replace(_ entry: DictionaryEntry) {
        update { dictionary in
            guard let index = dictionary.entries.firstIndex(where: { $0.id == entry.id }) else { return }
            dictionary.entries[index] = entry
        }
    }

    func remove(_ id: DictionaryEntry.ID) {
        update { $0.entries.removeAll { $0.id == id } }
    }

    func toggleStar(_ id: DictionaryEntry.ID) {
        update { dictionary in
            guard let index = dictionary.entries.firstIndex(where: { $0.id == id }) else { return }
            dictionary.entries[index].starred.toggle()
        }
    }

    private func save(_ next: UserDictionary) {
        guard !loadFailed else {
            // Keep working in memory for this session.
            dictionary = next
            return
        }
        do {
            if let fileURL {
                let folder = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                encoder.dateEncodingStrategy = .deferredToDate
                try encoder.encode(next).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
            dictionary = next
            errorMessage = nil
        } catch {
            dictionary = next
            errorMessage = "Could not save your corrections. Check that local storage is available."
        }
    }
}

/// What learning just added, kept until the user undoes or dismisses it.
struct DictionaryNotice: Identifiable, Equatable {
    let id = UUID()
    let changes: [DictionaryChange]
    let isSaved: Bool

    init(changes: [DictionaryChange], isSaved: Bool = true) {
        self.changes = changes
        self.isSaved = isSaved
    }

    var message: String {
        guard isSaved else {
            return "Your correction is active for this session, but could not be saved. Open Corrections for details."
        }
        guard changes.count == 1, let change = changes.first else {
            return "Added \(changes.count) corrections to Corrections."
        }
        if change.rewritesHeard {
            return "Remembered “\(change.pair.heard)” as “\(change.after.written)” for Cleanup."
        }
        return "Added “\(change.after.written)” to Corrections."
    }

    var hudMessage: String {
        guard isSaved else { return "Correction could not be saved" }
        guard changes.count == 1, let change = changes.first else { return "Saved \(changes.count) corrections" }
        if change.rewritesHeard {
            return "“\(change.pair.heard)” → “\(change.after.written)” saved"
        }
        return "Added “\(change.after.written)” to Corrections"
    }
}
