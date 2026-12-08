import XCTest
import LegadoCore
@testable import LegadoAppModels

/// Lifecycle contract of the backup/restore hooks on the store-backed models.
///
/// These tests flip the process-wide `BackupRuntimeState` state (its `generation`
/// counter is global, so a bump correctly aborts any request that captured an
/// older epoch). They are XCTest cases on purpose: SwiftPM runs the XCTest phase
/// sequentially (no parallel XCTest execution by default) and separately from the
/// swift-testing phase, so these global bumps can never race another suite's
/// in-flight request. Every test that flips the flag brackets it with `defer`, and
/// the stretches where `isRestoring` is true contain no suspension points (the
/// awaited calls return synchronously at their guard or have no pending work).
@MainActor
final class BackupRestoreLifecycleTests: XCTestCase {
    // MARK: - 1. Reload after restore empties already-populated models

    func testReloadAfterRestoreEmptiesEveryModelWhenStoreWasCleared() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Source library (JSON file repository).
        let sourceRepository = FileBookSourceRepository(fileURL: directory.appendingPathComponent("book-sources.json"))
        try await sourceRepository.save([BookSource(bookSourceUrl: "https://old-source.test", bookSourceName: "旧书源")])
        let sourceModel = SourceLibraryModel(repository: sourceRepository)
        await sourceModel.load()
        XCTAssertEqual(sourceModel.sources.map(\.bookSourceUrl), ["https://old-source.test"])
        try await sourceRepository.save([])
        await sourceModel.reloadAfterRestore()
        XCTAssertTrue(sourceModel.sources.isEmpty)

        // Replace rule library (JSON file repository).
        let ruleRepository = FileReplaceRuleRepository(fileURL: directory.appendingPathComponent("replace-rules.json"))
        try await ruleRepository.save([ReplaceRule(id: 1, name: "旧规则", pattern: "广告")])
        let ruleModel = ReplaceRuleLibraryModel(repository: ruleRepository)
        await ruleModel.load()
        XCTAssertEqual(ruleModel.rules.map(\.name), ["旧规则"])
        try await ruleRepository.save([])
        await ruleModel.reloadAfterRestore()
        XCTAssertTrue(ruleModel.rules.isEmpty)

        // Rule subscriptions (SQLite repository).
        let subscriptionRepository = SQLiteConfigurationRepository(
            database: try LegadoDatabase(url: directory.appendingPathComponent("subscriptions.sqlite3"))
        )
        try await subscriptionRepository.saveRuleSubs([RuleSub(id: 1, name: "旧订阅", url: "https://old.test/list.json")])
        let subscriptionModel = RuleSubscriptionModel(repository: subscriptionRepository)
        await subscriptionModel.load()
        XCTAssertEqual(subscriptionModel.values.map(\.name), ["旧订阅"])
        try await subscriptionRepository.saveRuleSubs([])
        await subscriptionModel.reloadAfterRestore()
        XCTAssertTrue(subscriptionModel.values.isEmpty)

        // Reading activity (JSON file repository).
        let activityRepository = FileReadingActivityRepository(
            bookmarksURL: directory.appendingPathComponent("bookmarks.json"),
            recordsURL: directory.appendingPathComponent("read-records.json")
        )
        try await activityRepository.saveBookmarks([Bookmark(time: 1_000, bookName: "旧书")])
        try await activityRepository.saveReadRecords([ReadRecord(deviceId: "test", bookName: "旧书", readTime: 1_000)])
        let activityModel = ReadingActivityModel(repository: activityRepository, deviceID: "test")
        await activityModel.load()
        XCTAssertEqual(activityModel.bookmarks.map(\.bookName), ["旧书"])
        XCTAssertEqual(activityModel.readRecords.map(\.bookName), ["旧书"])
        try await activityRepository.saveBookmarks([])
        try await activityRepository.saveReadRecords([])
        await activityModel.reloadAfterRestore()
        XCTAssertTrue(activityModel.bookmarks.isEmpty)
        XCTAssertTrue(activityModel.readRecords.isEmpty)

        // RSS library (SQLite repository).
        let rssDatabase = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let rssRepository = SQLiteRssSourceRepository(database: rssDatabase)
        try await rssRepository.save([RssSource(sourceUrl: "https://old-rss.test", sourceName: "旧订阅源")])
        let rssModel = RSSLibraryModel(database: rssDatabase)
        await rssModel.load()
        XCTAssertEqual(rssModel.sources.map(\.sourceUrl), ["https://old-rss.test"])
        try await rssRepository.save([])
        await rssModel.reloadAfterRestore()
        XCTAssertTrue(rssModel.sources.isEmpty)
    }

    // MARK: - 2. In-flight network imports cannot re-add rows removed by a restore

    func testPausedSourceImportCannotReinsertRowsDeletedByRestore() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let old = BookSource(bookSourceUrl: "https://old-source.test", bookSourceName: "旧书源")
        let extra = BookSource(bookSourceUrl: "https://new-source.test", bookSourceName: "新书源")
        let document = String(decoding: try JSONEncoder().encode([old, extra]), as: UTF8.self)
        let transport = PausedImportTransport(body: document)
        defer { Task { await transport.resume() } }

        let repository = FileBookSourceRepository(fileURL: directory.appendingPathComponent("book-sources.json"))
        try await repository.save([old])
        let model = SourceLibraryModel(repository: repository, importTransport: transport)
        await model.load()
        XCTAssertEqual(model.sources.map(\.bookSourceUrl), ["https://old-source.test"])

        let importTask = Task { await model.importRemoteURL("https://subscriptions.test/book-sources.json") }
        try await transport.waitUntilPaused()

        // The backup has already replaced the store with an empty one while the
        // import is still waiting on the network.
        try await repository.save([])

        BackupRuntimeState.beginRestore()
        defer { BackupRuntimeState.finishRestore() }
        await model.prepareForRestore()
        BackupRuntimeState.finishRestore()
        await model.reloadAfterRestore()
        XCTAssertTrue(model.sources.isEmpty)

        await transport.resume()
        await importTask.value

        XCTAssertTrue(model.sources.isEmpty)
        XCTAssertNil(model.pendingImport)
        let stored = try await repository.load()
        XCTAssertTrue(stored.isEmpty)
        let fetches = await transport.fetches()
        XCTAssertEqual(fetches, 1)
    }

    func testPausedRSSRefreshCannotRewriteArticlesRemovedByRestore() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        var source = RssSource(sourceUrl: "https://rss-lifecycle.test", sourceName: "全部")
        source.ruleArticles = "$.items"
        source.ruleTitle = "$.title"
        source.ruleLink = "$.link"

        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let articleRepository = SQLiteRssArticleRepository(database: database)
        try await articleRepository.put([
            RssArticle(origin: source.sourceUrl, sort: source.sourceName, title: "旧文章", link: source.sourceUrl + "/one")
        ])

        // The paused refresh would write exactly the article the restore drops.
        let transport = PausedImportTransport(body: #"{"items":[{"title":"旧文章","link":"/one"}]}"#)
        defer { Task { await transport.resume() } }
        let model = RSSLibraryModel(database: database, service: .init(transport: transport, networkPolicy: .init()))

        let refreshTask = Task { await model.refresh(source) }
        try await transport.waitUntilPaused()

        try await articleRepository.remove(origin: source.sourceUrl)

        BackupRuntimeState.beginRestore()
        defer { BackupRuntimeState.finishRestore() }
        await model.prepareForRestore()
        BackupRuntimeState.finishRestore()
        await model.reloadAfterRestore()
        XCTAssertTrue(model.articles.isEmpty)

        await transport.resume()
        await refreshTask.value

        XCTAssertTrue(model.articles.isEmpty)
        let restored = try await database.loadRssArticles(origin: source.sourceUrl, sort: source.sourceName)
        XCTAssertTrue(restored.isEmpty)
        let fetches = await transport.fetches()
        XCTAssertGreaterThanOrEqual(fetches, 1)
    }

    func testPausedShelfRefreshCannotOverwriteRestoredDirectoryForSameBook() async throws {
        var source = BookSource(bookSourceUrl: "https://shelf-lifecycle.test", bookSourceName: "书源")
        var toc = TocRule()
        toc.chapterList = "@CSS:li"
        toc.chapterName = "@CSS:a@text"
        toc.chapterUrl = "@CSS:a@href"
        source.ruleToc = toc
        var book = Book(bookUrl: source.id + "/book", name: "测试书", origin: source.id)
        book.tocUrl = source.id + "/toc"
        let transport = PausedImportTransport(body: #"<ul><li><a href="/old">旧目录</a></li></ul>"#)
        defer { Task { await transport.resume() } }
        let repository = InMemoryBookRepository(books: [book])
        let chapters = InMemoryBookChapterRepository()
        let updates = BookUpdateCoordinator(repository: chapters, loader: NetworkBookService(transport: transport))
        let model = BookLibraryModel(repository: repository, updateCoordinator: updates, chapterRepository: chapters)
        await model.load()

        let refresh = Task { await model.checkForUpdates(sources: [source]) }
        try await transport.waitUntilPaused()
        let restored = [BookChapter(url: source.id + "/restored", title: "恢复后的目录", bookUrl: book.bookUrl, index: 0)]
        await chapters.save(restored, bookURL: book.bookUrl)
        BackupRuntimeState.beginRestore()
        defer { BackupRuntimeState.finishRestore() }
        await model.prepareForRestore()
        BackupRuntimeState.finishRestore()
        await model.reloadAfterRestore()

        await transport.resume()
        await refresh.value
        let stored = await chapters.load(bookURL: book.bookUrl)
        XCTAssertEqual(stored, restored)
        XCTAssertEqual(model.books, [book])
    }

    // MARK: - 3. Serialized saves settle before prepare; stale timers cannot rewrite

    func testPendingReadRecordSaveIsAwaitedBeforePrepareReturns() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let repository = PausingFileActivityRepository(
            bookmarksURL: directory.appendingPathComponent("bookmarks.json"),
            recordsURL: directory.appendingPathComponent("read-records.json"),
            pauseRecords: true
        )
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let start = Date(timeIntervalSince1970: 1_000)
        model.beginReading(book, now: start)

        let checkpoint = Task { await model.checkpoint(book, now: start.addingTimeInterval(20)) }
        try await repository.waitUntilPaused()

        var preparationFinished = false
        let preparation = Task {
            await model.prepareForRestore()
            preparationFinished = true
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(preparationFinished)
        let savesBeforeRelease = await repository.saveCount()
        XCTAssertEqual(savesBeforeRelease, 0)

        await repository.resume()
        await preparation.value
        await checkpoint.value

        XCTAssertTrue(preparationFinished)
        let saves = await repository.saveCount()
        XCTAssertEqual(saves, 1)
        let records = try await repository.loadReadRecords()
        XCTAssertEqual(records.first?.readTime, Int64(20_000))
    }
    func testPendingBookmarkSaveIsAwaitedBeforePrepareReturns() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let repository = PausingFileActivityRepository(
            bookmarksURL: directory.appendingPathComponent("bookmarks.json"),
            recordsURL: directory.appendingPathComponent("read-records.json"),
            pauseBookmarks: true
        )
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let chapter = BookChapter(url: "https://book.test/1", title: "第一章", bookUrl: book.bookUrl, index: 0)

        let save = Task { await model.addBookmark(book: book, chapter: chapter, position: 10, content: "正文") }
        try await repository.waitUntilPaused()

        var preparationFinished = false
        let preparation = Task {
            await model.prepareForRestore()
            preparationFinished = true
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(preparationFinished)
        let savesBeforeRelease = await repository.saveCount()
        XCTAssertEqual(savesBeforeRelease, 0)

        await repository.resume()
        await preparation.value
        await save.value

        XCTAssertTrue(preparationFinished)
        let saves = await repository.saveCount()
        XCTAssertEqual(saves, 1)
        let bookmarks = try await repository.loadBookmarks()
        XCTAssertEqual(bookmarks.map(\.chapterPosition), [10])
    }

    func testOldSessionCheckpointCannotRewriteRestoredHistory() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let repository = FileReadingActivityRepository(
            bookmarksURL: directory.appendingPathComponent("bookmarks.json"),
            recordsURL: directory.appendingPathComponent("read-records.json")
        )
        try await repository.saveReadRecords([ReadRecord(deviceId: "test", bookName: "测试书", readTime: 90_000)])
        let model = ReadingActivityModel(repository: repository, deviceID: "test")
        await model.load()
        XCTAssertEqual(model.readRecords.map(\.bookName), ["测试书"])

        let book = Book(bookUrl: "https://book.test", name: "测试书")
        let start = Date(timeIntervalSince1970: 1_000)
        model.beginReading(book, now: start)

        // The restore drops the old history from disk before the flag is set.
        try await repository.saveReadRecords([])

        BackupRuntimeState.beginRestore()
        defer { BackupRuntimeState.finishRestore() }
        await model.prepareForRestore()
        XCTAssertTrue(BackupRuntimeState.isRestoring)
        // A timer firing inside the restore window is rejected outright.
        await model.checkpoint(book, now: start.addingTimeInterval(30))
        BackupRuntimeState.finishRestore()
        await model.reloadAfterRestore()
        XCTAssertTrue(model.readRecords.isEmpty)

        // The pre-restore session was discarded, so a late checkpoint only
        // opens a fresh session and writes nothing.
        await model.checkpoint(book, now: start.addingTimeInterval(45))

        XCTAssertTrue(model.readRecords.isEmpty)
        let stored = try await repository.loadReadRecords()
        XCTAssertTrue(stored.isEmpty)
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackupRestoreLifecycleTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Transport that hands back a fixed body but parks the first request until the
/// test resumes it, so a refresh/import can be frozen mid-fetch.
private actor PausedImportTransport: HTTPTransport {
    private let body: String
    private var fetchCount = 0
    private var pending: CheckedContinuation<Void, Never>?
    private var hasPaused = false

    init(body: String) { self.body = body }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        fetchCount += 1
        await pauseFirstFetch()
        return HTTPResponse(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: request.url!)
    }

    private func pauseFirstFetch() async {
        guard !hasPaused else { return }
        hasPaused = true
        await withCheckedContinuation { pending = $0 }
    }

    func waitUntilPaused() async throws {
        for _ in 0..<500 {
            if pending != nil { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw URLError(.timedOut)
    }

    func fetches() -> Int { fetchCount }

    func resume() { pending?.resume(); pending = nil }
}

/// Forwards to the real file-backed repository so writes land on disk, but keeps
/// the selected save in flight until the test releases it.
private actor PausingFileActivityRepository: ReadingActivityRepository {
    private let base: FileReadingActivityRepository
    private var pauseBookmarks: Bool
    private var pauseRecords: Bool
    private var pending: CheckedContinuation<Void, Never>?
    private var completedSaves = 0

    init(bookmarksURL: URL, recordsURL: URL, pauseBookmarks: Bool = false, pauseRecords: Bool = false) {
        base = FileReadingActivityRepository(bookmarksURL: bookmarksURL, recordsURL: recordsURL)
        self.pauseBookmarks = pauseBookmarks
        self.pauseRecords = pauseRecords
    }

    func loadBookmarks() async throws -> [Bookmark] { try await base.loadBookmarks() }
    func loadReadRecords() async throws -> [ReadRecord] { try await base.loadReadRecords() }

    func saveBookmarks(_ values: [Bookmark]) async throws {
        if pauseBookmarks {
            pauseBookmarks = false
            await pauseOnce()
        }
        try await base.saveBookmarks(values)
        completedSaves += 1
    }

    func saveReadRecords(_ values: [ReadRecord]) async throws {
        if pauseRecords {
            pauseRecords = false
            await pauseOnce()
        }
        try await base.saveReadRecords(values)
        completedSaves += 1
    }

    private func pauseOnce() async {
        await withCheckedContinuation { pending = $0 }
    }

    func waitUntilPaused() async throws {
        for _ in 0..<500 {
            if pending != nil { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw URLError(.timedOut)
    }

    func saveCount() -> Int { completedSaves }

    func resume() { pending?.resume(); pending = nil }
}
