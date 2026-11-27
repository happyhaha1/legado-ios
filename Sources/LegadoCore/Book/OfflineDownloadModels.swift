import Foundation

/// One chapter's position in an offline download task.
public enum OfflineDownloadChapterState: String, Codable, CaseIterable, Sendable {
    case queued
    case downloading
    case cached
    case failed
}

public struct OfflineDownloadChapter: Codable, Equatable, Sendable, Identifiable {
    /// The full chapter record is kept so a restarted download resolves relative
    /// URLs and chapter variables exactly like the reader does.
    public var chapter: BookChapter
    public var nextChapterURL: String?
    public var state: OfflineDownloadChapterState
    public var bytes: Int
    public var errorMessage: String?
    public var updatedAt: Int64

    public var id: String { chapter.url }

    public init(
        chapter: BookChapter,
        nextChapterURL: String? = nil,
        state: OfflineDownloadChapterState = .queued,
        bytes: Int = 0,
        errorMessage: String? = nil,
        updatedAt: Int64 = 0
    ) {
        self.chapter = chapter
        self.nextChapterURL = nextChapterURL
        self.state = state
        self.bytes = bytes
        self.errorMessage = errorMessage
        self.updatedAt = updatedAt
    }
}

/// A per-book queue of chapter bodies kept in the shared chapter cache.
///
/// The task stores its own book and source snapshots: interrupted downloads must
/// resume after a relaunch without the shelf or the source list being loaded
/// first, and a source that was later removed must not strand queued chapters.
public struct OfflineDownloadTask: Codable, Equatable, Sendable, Identifiable {
    public var book: Book
    public var source: BookSource
    public var chapters: [OfflineDownloadChapter]
    public var isPaused: Bool
    public var createdAt: Int64
    public var updatedAt: Int64

    /// Bumped when outstanding work is abandoned. A result that arrives after
    /// the bump belongs to a cancelled run and must be discarded.
    public var generation: Int

    public var id: String { book.bookUrl }
    public var bookName: String { book.name }
    public var author: String { book.author }

    public init(
        book: Book,
        source: BookSource,
        chapters: [OfflineDownloadChapter],
        isPaused: Bool = false,
        createdAt: Int64 = 0,
        updatedAt: Int64 = 0,
        generation: Int = 0
    ) {
        self.book = book
        self.source = source
        self.chapters = chapters
        self.isPaused = isPaused
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.generation = generation
    }
}

public extension OfflineDownloadTask {
    var cachedCount: Int { chapters.reduce(0) { $0 + ($1.state == .cached ? 1 : 0) } }
    var failedCount: Int { chapters.reduce(0) { $0 + ($1.state == .failed ? 1 : 0) } }
    var queuedCount: Int { chapters.reduce(0) { $0 + ($1.state == .queued ? 1 : 0) } }
    var downloadingCount: Int { chapters.reduce(0) { $0 + ($1.state == .downloading ? 1 : 0) } }
    var totalCount: Int { chapters.count }
    var remainingCount: Int { queuedCount + downloadingCount }
    var downloadedBytes: Int { chapters.reduce(0) { $0 + max($1.bytes, 0) } }
    var isFinished: Bool { !chapters.isEmpty && cachedCount == chapters.count }
    var progress: Double { chapters.isEmpty ? 0 : Double(cachedCount) / Double(chapters.count) }
    var isRunning: Bool { !isPaused && remainingCount > 0 && !isFinished }

    var firstFailureMessage: String? {
        chapters.first(where: { $0.state == .failed && $0.errorMessage != nil })?.errorMessage
    }
}
