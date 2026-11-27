import CryptoKit
import Foundation

/// Persists one metadata document per book under the application support
/// directory. Chapter bodies stay in `ChapterContentCache`; this store only
/// owns queue state, so a corrupt or half-written document can never corrupt
/// downloaded text.
public struct OfflineDownloadStore: Sendable {
    public static let maximumDocumentBytes = 16 * 1_024 * 1_024
    private static let currentVersion = 1

    private struct Document: Codable {
        var version: Int
        var task: OfflineDownloadTask
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public static func live() -> OfflineDownloadStore {
        OfflineDownloadStore(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado/OfflineDownloads", isDirectory: true))
    }

    /// Documents that cannot be decoded are skipped instead of aborting the
    /// whole restore path; the chapter cache remains the source of truth for
    /// already-downloaded bodies.
    public func loadAll() -> [OfflineDownloadTask] {
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path),
              let urls = try? files.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else { return [] }
        let decoder = JSONDecoder()
        var restored: [OfflineDownloadTask] = []
        for url in urls where url.pathExtension == "json" {
            guard let attributes = try? url.resourceValues(forKeys: [.fileSizeKey]),
                  (attributes.fileSize ?? 0) <= Self.maximumDocumentBytes,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            let task = (try? decoder.decode(Document.self, from: data))?.task
                ?? (try? decoder.decode(OfflineDownloadTask.self, from: data))
            guard let task, !task.book.bookUrl.isEmpty, !task.chapters.isEmpty else { continue }
            restored.append(task)
        }
        return restored.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    public func save(_ task: OfflineDownloadTask) throws {
        guard !task.book.bookUrl.isEmpty else { throw CocoaError(.fileWriteInvalidFileName) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Document(version: Self.currentVersion, task: task))
        guard data.count <= Self.maximumDocumentBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: fileURL(task.book.bookUrl), options: .atomic)
    }

    public func remove(bookURL: String) throws {
        let url = fileURL(bookURL)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public func fileURL(_ bookURL: String) -> URL {
        directory.appendingPathComponent("\(digest(bookURL)).json")
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
