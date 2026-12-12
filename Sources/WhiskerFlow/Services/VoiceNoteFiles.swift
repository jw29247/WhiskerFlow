import Foundation

/// A paste transfers a file reference. Readers may open it well after Cmd+V,
/// so keep the WAV available independently of transcript history.
struct VoiceNoteFiles: Sendable {
    let directory: URL
    static let temporary = VoiceNoteFiles(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("WhiskerFlow-VoiceNotes", isDirectory: true))

    func makeURL() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return directory.appendingPathComponent("Voice Note \(UUID().uuidString).wav")
    }

    func prune(now: Date = Date()) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        for file in files where file.pathExtension == "wav" && file.lastPathComponent.hasPrefix("Voice Note ") {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let modified = values.contentModificationDate, now.timeIntervalSince(modified) >= 24 * 60 * 60 else { continue }
            try? manager.removeItem(at: file)
        }
    }
}
