import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// App-wide façade over `OfflineDownloadEngine`.
///
/// Views observe one published snapshot list; every mutation goes through the
/// engine actor so queue state never depends on which screen is visible.
@MainActor
final class OfflineDownloadCenter: ObservableObject {
    static let shared = OfflineDownloadCenter()

    @Published private(set) var tasks: [OfflineDownloadTask] = []
    @Published private(set) var isReady = false
    /// `true` between `prepareForRestore()` and `finishRestore()`; the queue is
    /// frozen so a database restore never races offline writes.
    @Published private(set) var isRestoring = false

    let engine: OfflineDownloadEngine
    private var observation: Task<Void, Never>?

    /// - Parameter engine: Injected in previews/tests; defaults to the shared
    ///   on-disk engine backed by `NetworkBookService` and the live cache.
    init(engine: OfflineDownloadEngine = .live()) {
        self.engine = engine
        observation = Task { [weak self] in
            await self?.observe()
        }
    }

    private func observe() async {
        let changes = await engine.changes()
        await engine.startup()
        tasks = await engine.tasks()
        isReady = true
        for await snapshot in changes {
            tasks = snapshot
        }
    }

    func task(for bookURL: String) -> OfflineDownloadTask? {
        tasks.first { $0.id == bookURL }
    }

    func refresh() async {
        tasks = await engine.tasks()
        isReady = true
    }

    /// Starts (or extends) an offline download of one book.
    ///
    /// - Parameters:
    ///   - chapters: The book's current directory; volume entries are skipped.
    ///   - startIndex: First non-volume entry to queue.
    ///   - limit: Optional chapter cap starting at `startIndex`.
    @discardableResult
    func enqueue(
        book: Book,
        source: BookSource,
        chapters: [BookChapter],
        startIndex: Int = 0,
        limit: Int? = nil
    ) async -> OfflineDownloadTask? {
        let task = await engine.enqueue(
            book: book,
            source: source,
            chapters: chapters,
            startIndex: startIndex,
            limit: limit
        )
        tasks = await engine.tasks()
        return task
    }

    func pause(_ task: OfflineDownloadTask) async {
        await engine.pause(bookURL: task.id)
        tasks = await engine.tasks()
    }

    func resume(_ task: OfflineDownloadTask) async {
        await engine.resume(bookURL: task.id)
        tasks = await engine.tasks()
    }

    func retryFailed(_ task: OfflineDownloadTask) async {
        await engine.retryFailed(bookURL: task.id)
        tasks = await engine.tasks()
    }

    /// Drops the queue entry but keeps already-cached chapter bodies.
    func cancel(_ task: OfflineDownloadTask) async {
        await engine.cancel(bookURL: task.id)
        tasks = await engine.tasks()
    }

    /// Selective cleanup: queue entry and every cached body of this book.
    func remove(_ task: OfflineDownloadTask) async {
        await engine.remove(bookURL: task.id)
        tasks = await engine.tasks()
    }

    func pause(_ bookURL: String) async {
        await engine.pause(bookURL: bookURL)
        tasks = await engine.tasks()
    }

    func resume(_ bookURL: String) async {
        await engine.resume(bookURL: bookURL)
        tasks = await engine.tasks()
    }

    func retryFailed(_ bookURL: String) async {
        await engine.retryFailed(bookURL: bookURL)
        tasks = await engine.tasks()
    }

    func cancel(_ bookURL: String) async {
        await engine.cancel(bookURL: bookURL)
        tasks = await engine.tasks()
    }

    func remove(_ bookURL: String) async {
        await engine.remove(bookURL: bookURL)
        tasks = await engine.tasks()
    }

    func reconcileAll() async {
        await engine.reconcileAll()
        tasks = await engine.tasks()
    }

    func reconcile(bookURL: String) async {
        await engine.reconcile(bookURL: bookURL)
        tasks = await engine.tasks()
    }

    /// Called after the chapter cache was emptied so tasks do not silently
    /// re-download what the user just deleted.
    func cacheCleared() async {
        await engine.cacheWasCleared()
        tasks = await engine.tasks()
    }

    // MARK: - Backup restore

    /// Suspends the queue while a backup restore replaces the database.
    func prepareForRestore() async {
        isRestoring = true
        await engine.prepareForRestore()
        tasks = await engine.tasks()
    }

    /// Reconciles the queue with the shelf and sources reloaded from the
    /// restored database, then resumes work that was active before the restore.
    /// - Parameters:
    ///   - books: The shelf reloaded from the restored database. `nil` reads it
    ///     from the restored database directly.
    ///   - sources: The reloaded book sources, same optionality.
    func finishRestore(books: [Book]? = nil, sources: [BookSource]? = nil) async {
        var snapshot = (books: books, sources: sources)
        if books == nil || sources == nil {
            let loaded = await OfflineRestoreSnapshot.load()
            if snapshot.books == nil { snapshot.books = loaded.books }
            if snapshot.sources == nil { snapshot.sources = loaded.sources }
        }
        await engine.finishRestore(books: snapshot.books, sources: snapshot.sources)
        tasks = await engine.tasks()
        isRestoring = false
    }
}

extension OfflineDownloadTask {
    /// Short status line shared by the cache screen and the task list.
    var statusDescription: String {
        if isPaused, !isFinished {
            return "已暂停 · \(cachedCount)/\(totalCount) 章"
        }
        if failedCount > 0 {
            if remainingCount > 0 {
                return "下载中 · \(cachedCount)/\(totalCount) 章 · \(failedCount) 章失败"
            }
            return "\(cachedCount)/\(totalCount) 章 · \(failedCount) 章失败"
        }
        if isFinished {
            return "已完成 · \(totalCount) 章"
        }
        if isRunning || remainingCount > 0 {
            return "下载中 · \(cachedCount)/\(totalCount) 章"
        }
        return "\(cachedCount)/\(totalCount) 章"
    }

    var formattedBytes: String {
        ByteCountFormatter.string(fromByteCount: Int64(downloadedBytes), countStyle: .file)
    }
}

/// Reads the restored shelf and sources once, after the library models
/// reloaded. Only the read paths of `LegadoDatabase` are used: going through a
/// repository here would re-import legacy JSON and could re-add book rows the
/// user deleted in the restored backup. A failed read yields `nil` so a
/// transient database error keeps the queue instead of wiping it.
private enum OfflineRestoreSnapshot {
    static func load() async -> (books: [Book]?, sources: [BookSource]?) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        if let database = try? LegadoDatabase(url: base.appendingPathComponent("legado.sqlite3")) {
            let books = try? await database.loadBooks()
            let sources = try? await database.loadBookSources()
            return (books, sources)
        }
        let books = try? await FileBookRepository(fileURL: base.appendingPathComponent("books.json")).load()
        let sources = try? await FileBookSourceRepository(fileURL: base.appendingPathComponent("book-sources.json")).load()
        return (books, sources)
    }
}
