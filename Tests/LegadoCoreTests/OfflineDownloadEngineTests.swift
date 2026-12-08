import Foundation
import Testing
import LegadoCore

// MARK: - Fixtures

private struct Scratch {
    let base: URL
    let store: URL
    let cache: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("OfflineDownload-\(UUID().uuidString)", isDirectory: true)
        self.base = base
        store = base.appendingPathComponent("Tasks", isDirectory: true)
        cache = base.appendingPathComponent("Cache", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: base)
    }

    func makeCache() -> ChapterContentCache {
        ChapterContentCache(directory: cache, maximumTotalBytes: 64 * 1_024 * 1_024)
    }

    var storeReader: OfflineDownloadStore {
        OfflineDownloadStore(directory: store)
    }
}

private func makeBook(_ slug: String) -> Book {
    Book(
        bookUrl: "https://books.test/\(slug)",
        name: "书名-\(slug)",
        author: "作者-\(slug)",
        origin: "https://source.test"
    )
}

private func makeSource() -> BookSource {
    BookSource(bookSourceUrl: "https://source.test", bookSourceName: "测试源")
}

private func makeChapters(count: Int, book: Book) -> [BookChapter] {
    (0..<count).map { index in
        BookChapter(
            url: "\(book.bookUrl)/chapter/\(index)",
            title: "第\(index + 1)章",
            bookUrl: book.bookUrl,
            index: index
        )
    }
}

private func cachedContent(
    _ cache: ChapterContentCache,
    bookURL: String,
    chapterURL: String
) async -> String? {
    let entry = try? await cache.load(bookURL: bookURL, chapterURL: chapterURL)
    return entry?.content
}

private func waitForState(
    _ engine: OfflineDownloadEngine,
    bookURL: String,
    chapterIndex: Int,
    state: OfflineDownloadChapterState,
    timeoutNanoseconds: UInt64 = 20_000_000_000
) async throws {
    let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
    var observed: OfflineDownloadChapterState?
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if let task = await engine.task(bookURL: bookURL),
           task.chapters.indices.contains(chapterIndex) {
            observed = task.chapters[chapterIndex].state
            if observed == state { return }
        }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
    Issue.record("等待章节 \(chapterIndex) 进入 \(state.rawValue) 超时，最后状态：\(observed?.rawValue ?? "无任务")")
}

// MARK: - Controlled loader

/// Fake chapter source with per-chapter gates, delays, failures and payload
/// inspection, so queue behaviour is asserted without any network access.
private actor ControlledChapterLoader: ChapterContentLoading {
    private var held: Set<String> = []
    private var parked: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var failing: Set<String> = []
    private var empty: Set<String> = []
    private var delayNanoseconds: UInt64 = 0
    private var requested: [String] = []
    private var active = 0
    private var peakActive = 0

    func hold(_ chapterURL: String) { held.insert(chapterURL) }

    func release(_ chapterURL: String) {
        held.remove(chapterURL)
        let waiting = parked.removeValue(forKey: chapterURL) ?? []
        for continuation in waiting { continuation.resume() }
    }

    func fail(_ chapterURL: String) { failing.insert(chapterURL) }
    func recover(_ chapterURL: String) { failing.remove(chapterURL) }
    func returnEmpty(_ chapterURL: String) { empty.insert(chapterURL) }
    func setDelay(milliseconds: UInt64) { delayNanoseconds = milliseconds * 1_000_000 }

    func requestedURLs() -> [String] { requested }
    func peak() -> Int { peakActive }

    func loadContent(
        book: Book,
        chapter: BookChapter,
        source: BookSource,
        nextChapterURL: String?,
        maxPages: Int
    ) async -> ChapterContentReport {
        requested.append(chapter.url)
        active += 1
        peakActive = max(peakActive, active)
        defer { active -= 1 }

        if held.contains(chapter.url) {
            await withCheckedContinuation { continuation in
                parked[chapter.url, default: []].append(continuation)
            }
        }
        if delayNanoseconds > 0 {
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if failing.contains(chapter.url) {
            return ChapterContentReport(
                title: chapter.title,
                diagnostics: [RuleDiagnostic(
                    severity: .error,
                    code: "content.page",
                    message: "正文加载失败",
                    rule: chapter.url
                )]
            )
        }
        if empty.contains(chapter.url) {
            return ChapterContentReport(title: chapter.title, content: "   ")
        }
        return ChapterContentReport(title: chapter.title, content: "正文-\(chapter.url)")
    }
}

// MARK: - Tests

@Suite("离线下载队列")
struct OfflineDownloadEngineTests {
    @Test("整本下载后落盘，重启不重复抓取")
    func downloadsWholeBookAndRestartsWithCachedProgress() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("alpha")
        let source = makeSource()
        let chapters = makeChapters(count: 4, book: book)

        let engine = OfflineDownloadEngine(
            directory: scratch.store,
            cache: cache,
            loader: loader,
            concurrency: 2
        )
        let queued = await engine.enqueue(book: book, source: source, chapters: chapters)
        #expect(queued?.totalCount == 4)
        await engine.waitForIdle()

        let finished = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(finished.cachedCount == 4)
        #expect(finished.failedCount == 0)
        #expect(finished.isFinished)
        #expect(finished.progress == 1)
        #expect(finished.downloadedBytes > 0)
        #expect(finished.chapters.allSatisfy { $0.state == .cached })

        for chapter in chapters {
            let content = await cachedContent(cache, bookURL: book.bookUrl, chapterURL: chapter.url)
            #expect(content == "正文-\(chapter.url)")
        }
        let bytes = try #require(finished.chapters.first?.bytes)
        #expect(bytes == "正文-\(chapters[0].url)".utf8.count)

        let documents = scratch.storeReader.loadAll()
        #expect(documents.count == 1)
        #expect(documents.first?.chapters.count == 4)
        #expect(documents.first?.chapters.allSatisfy { $0.state == .cached } == true)

        let requestsBeforeRestart = await loader.requestedURLs()
        #expect(requestsBeforeRestart.count == 4)

        let restarted = OfflineDownloadEngine(
            directory: scratch.store,
            cache: cache,
            loader: loader,
            concurrency: 2
        )
        let restored = try #require(await restarted.task(bookURL: book.bookUrl))
        #expect(restored.cachedCount == 4)
        await restarted.startup()
        await restarted.waitForIdle()

        let requestsAfterRestart = await loader.requestedURLs()
        #expect(requestsAfterRestart == requestsBeforeRestart)
        let afterRestart = try #require(await restarted.task(bookURL: book.bookUrl))
        #expect(afterRestart.isFinished)
    }

    @Test("并发上限内下载所有章节")
    func respectsConcurrencyLimit() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        await loader.setDelay(milliseconds: 25)
        let book = makeBook("beta")
        let chapters = makeChapters(count: 6, book: book)

        let engine = OfflineDownloadEngine(
            directory: scratch.store,
            cache: cache,
            loader: loader,
            concurrency: 2
        )
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        await engine.waitForIdle()

        let peak = await loader.peak()
        #expect(peak == 2)
        #expect(peak <= OfflineDownloadEngine.maximumConcurrency)

        let task = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(task.cachedCount == 6)
        #expect(task.isFinished)
    }

    @Test("失败章节记录原因并可重试")
    func recordsFailuresAndRetriesThem() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("gamma")
        let chapters = makeChapters(count: 3, book: book)
        await loader.fail(chapters[1].url)
        await loader.returnEmpty(chapters[2].url)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 2)
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        await engine.waitForIdle()

        let failed = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(failed.cachedCount == 1)
        #expect(failed.failedCount == 2)
        #expect(failed.chapters[1].state == .failed)
        #expect(failed.chapters[1].errorMessage == "正文加载失败")
        #expect(failed.chapters[2].state == .failed)
        #expect(failed.chapters[2].errorMessage == "章节正文为空")
        #expect(failed.firstFailureMessage == "正文加载失败")
        #expect(failed.chapters[1].bytes == 0)

        let missing = await cachedContent(cache, bookURL: book.bookUrl, chapterURL: chapters[1].url)
        #expect(missing == nil)
        let failedDocument = scratch.storeReader.loadAll().first
        #expect(failedDocument?.failedCount == 2)

        await loader.recover(chapters[1].url)
        let engineAfterRecover = engine
        await engineAfterRecover.retryFailed(bookURL: book.bookUrl)
        await engine.waitForIdle()

        let retried = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(retried.cachedCount == 2)
        #expect(retried.failedCount == 1)
        #expect(retried.chapters[1].state == .cached)
        #expect(retried.chapters[2].errorMessage == "章节正文为空")
        let recovered = await cachedContent(cache, bookURL: book.bookUrl, chapterURL: chapters[1].url)
        #expect(recovered == "正文-\(chapters[1].url)")
    }

    @Test("暂停不保存进行中的章节，继续后补齐")
    func pauseDiscardsInFlightResultAndResumeFinishes() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("delta")
        let chapters = makeChapters(count: 2, book: book)
        await loader.hold(chapters[0].url)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 1)
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        try await waitForState(engine, bookURL: book.bookUrl, chapterIndex: 0, state: .downloading)

        await engine.pause(bookURL: book.bookUrl)
        let paused = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(paused.isPaused)
        #expect(paused.chapters[0].state == .queued)
        #expect(paused.chapters[0].errorMessage == nil)
        #expect(paused.chapters[1].state == .queued)

        await loader.release(chapters[0].url)
        await engine.waitForIdle()

        let lateBody = await cachedContent(cache, bookURL: book.bookUrl, chapterURL: chapters[0].url)
        #expect(lateBody == nil)
        let stillPaused = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(stillPaused.cachedCount == 0)
        #expect(stillPaused.chapters[0].state == .queued)
        let requestsWhilePaused = await loader.requestedURLs()
        #expect(requestsWhilePaused.count == 1)

        await engine.resume(bookURL: book.bookUrl)
        await engine.waitForIdle()

        let finished = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(finished.isPaused == false)
        #expect(finished.cachedCount == 2)
        #expect(finished.isFinished)
    }

    @Test("取消丢弃迟到结果且不复活任务")
    func cancelDiscardsLateResultAndRemovesMetadata() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("epsilon")
        let chapters = makeChapters(count: 2, book: book)
        await loader.hold(chapters[0].url)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 1)
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        try await waitForState(engine, bookURL: book.bookUrl, chapterIndex: 0, state: .downloading)

        let cancelled = await engine.cancel(bookURL: book.bookUrl)
        #expect(cancelled)
        let removed = await engine.task(bookURL: book.bookUrl)
        #expect(removed == nil)
        #expect(scratch.storeReader.loadAll().isEmpty)

        await loader.release(chapters[0].url)
        await engine.waitForIdle()

        let lateBody = await cachedContent(cache, bookURL: book.bookUrl, chapterURL: chapters[0].url)
        #expect(lateBody == nil)
        let tasksAfterLateResult = await engine.tasks()
        #expect(tasksAfterLateResult.isEmpty)
        #expect(scratch.storeReader.loadAll().isEmpty)

        let requests = await loader.requestedURLs()
        #expect(requests == [chapters[0].url])
    }

    @Test("按书清理只影响目标书")
    func removalIsSelectivePerBook() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let source = makeSource()
        let first = makeBook("zeta")
        let second = makeBook("eta")
        let firstChapters = makeChapters(count: 2, book: first)
        let secondChapters = makeChapters(count: 2, book: second)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 2)
        _ = await engine.enqueue(book: first, source: source, chapters: firstChapters)
        _ = await engine.enqueue(book: second, source: source, chapters: secondChapters)
        await engine.waitForIdle()

        await engine.remove(bookURL: second.bookUrl)

        let remaining = await engine.tasks()
        #expect(remaining.map(\.id) == [first.bookUrl])
        #expect(scratch.storeReader.loadAll().map(\.book.bookUrl) == [first.bookUrl])
        let secondBody = await cachedContent(cache, bookURL: second.bookUrl, chapterURL: secondChapters[0].url)
        #expect(secondBody == nil)
        let firstBody = await cachedContent(cache, bookURL: first.bookUrl, chapterURL: firstChapters[0].url)
        #expect(firstBody == "正文-\(firstChapters[0].url)")
        let keptTask = try #require(await engine.task(bookURL: first.bookUrl))
        #expect(keptTask.cachedCount == 2)
    }

    @Test("退出时回队，重启后续传")
    func shutdownRequeuesWorkAndRestartResumes() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("theta")
        let chapters = makeChapters(count: 2, book: book)
        await loader.hold(chapters[0].url)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 1)
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        try await waitForState(engine, bookURL: book.bookUrl, chapterIndex: 0, state: .downloading)

        await engine.shutdown()

        let persisted = try #require(scratch.storeReader.loadAll().first)
        #expect(persisted.chapters.allSatisfy { $0.state == .queued })
        #expect(persisted.isPaused == false)
        let downloadingCount = persisted.downloadingCount
        #expect(downloadingCount == 0)

        await loader.release(chapters[0].url)
        try await Task.sleep(nanoseconds: 50_000_000)
        let shutdownBody = await cachedContent(cache, bookURL: book.bookUrl, chapterURL: chapters[0].url)
        #expect(shutdownBody == nil)

        let secondLoader = ControlledChapterLoader()
        let restarted = OfflineDownloadEngine(
            directory: scratch.store,
            cache: cache,
            loader: secondLoader,
            concurrency: 2
        )
        let restored = try #require(await restarted.task(bookURL: book.bookUrl))
        #expect(restored.cachedCount == 0)
        #expect(restored.totalCount == 2)
        await restarted.startup()
        await restarted.waitForIdle()

        let finished = try #require(await restarted.task(bookURL: book.bookUrl))
        #expect(finished.cachedCount == 2)
        #expect(finished.isFinished)
        let requested = await secondLoader.requestedURLs()
        #expect(Set(requested) == Set(chapters.map(\.url)))
    }

    @Test("重复入队保留既有进度")
    func enqueueMergesChaptersAndPreservesProgress() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("iota")
        let chapters = makeChapters(count: 4, book: book)
        let source = makeSource()

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 2)
        _ = await engine.enqueue(book: book, source: source, chapters: chapters, startIndex: 0, limit: 2)
        await engine.waitForIdle()

        let partial = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(partial.totalCount == 2)
        #expect(partial.cachedCount == 2)
        let firstRequests = await loader.requestedURLs()
        #expect(Set(firstRequests) == Set(chapters.prefix(2).map(\.url)))

        let merged = try #require(await engine.enqueue(book: book, source: source, chapters: chapters))
        #expect(merged.totalCount == 4)
        #expect(merged.cachedCount == 2)
        #expect(merged.progress == 0.5)
        await engine.waitForIdle()

        let finished = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(finished.cachedCount == 4)
        let allRequests = await loader.requestedURLs()
        #expect(allRequests.count == 4)
        #expect(Set(allRequests) == Set(chapters.map(\.url)))
    }

    @Test("清空缓存后任务回到排队并暂停")
    func clearedCacheRequeuesAndPausesWithoutRedownloading() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("kappa")
        let chapters = makeChapters(count: 2, book: book)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 2)
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        await engine.waitForIdle()

        await engine.cacheWasCleared()

        let paused = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(paused.isPaused)
        #expect(paused.cachedCount == 0)
        #expect(paused.chapters.allSatisfy { $0.state == .queued })
        #expect(paused.downloadedBytes == 0)

        try await Task.sleep(nanoseconds: 50_000_000)
        let requests = await loader.requestedURLs()
        #expect(requests.count == 2)
        let persisted = try #require(scratch.storeReader.loadAll().first)
        #expect(persisted.chapters.allSatisfy { $0.state == .queued })
    }

    @Test("卷标题跳过，本地书不进入队列")
    func skipsVolumesAndRejectsLocalBooks() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("lambda")
        let source = makeSource()
        let chapters = makeChapters(count: 2, book: book)
        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 2)

        let localBook = Book(bookUrl: "local://offline", name: "本地书", author: "", origin: "local")
        let rejected = await engine.enqueue(book: localBook, source: source, chapters: chapters)
        #expect(rejected == nil)

        var directory = chapters
        var volume = BookChapter(url: "\(book.bookUrl)/volume/0", title: "第一卷", bookUrl: book.bookUrl, index: 0)
        volume.isVolume = true
        directory.insert(volume, at: 0)
        directory[1].index = 1
        directory[2].index = 2

        let task = try #require(await engine.enqueue(book: book, source: source, chapters: directory))
        #expect(task.totalCount == 2)
        #expect(task.chapters.allSatisfy { !$0.chapter.isVolume })
        await engine.waitForIdle()

        let finished = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(finished.cachedCount == 2)
        let requested = await loader.requestedURLs()
        #expect(Set(requested) == Set(chapters.map(\.url)))
    }

    @Test("恢复前挂起：取消在途抓取且不写入正文")
    func prepareForRestoreCancelsInFlightWithoutWriting() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("mu")
        let chapters = makeChapters(count: 2, book: book)
        await loader.hold(chapters[0].url)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 1)
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        try await waitForState(engine, bookURL: book.bookUrl, chapterIndex: 0, state: .downloading)

        await engine.prepareForRestore()

        let suspended = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(suspended.chapters.allSatisfy { $0.state == .queued })
        #expect(suspended.isPaused == false)
        let persisted = try #require(scratch.storeReader.loadAll().first)
        #expect(persisted.chapters.allSatisfy { $0.state == .queued })

        await loader.release(chapters[0].url)
        try await Task.sleep(nanoseconds: 60_000_000)
        let lateBody = await cachedContent(cache, bookURL: book.bookUrl, chapterURL: chapters[0].url)
        #expect(lateBody == nil)
        let after = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(after.cachedCount == 0)
        let requests = await loader.requestedURLs()
        #expect(requests.count == 1)
    }

    @Test("恢复后清理已删书籍、暂停失效书源并续传有效任务")
    func finishRestoreReconcilesShelfAndSources() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let validSource = makeSource()
        let removedSource = BookSource(bookSourceUrl: "https://gone.test", bookSourceName: "已删源")
        let deletedBook = makeBook("nu")
        let staleSourceBook = makeBook("xi")
        let keptBook = makeBook("omicron")

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 1)
        let deletedChapters = makeChapters(count: 1, book: deletedBook)
        _ = await engine.enqueue(book: deletedBook, source: validSource, chapters: deletedChapters)
        await engine.waitForIdle()
        _ = await engine.enqueue(book: staleSourceBook, source: removedSource, chapters: makeChapters(count: 1, book: staleSourceBook))
        await engine.waitForIdle()
        let keptChapters = makeChapters(count: 2, book: keptBook)
        await loader.hold(keptChapters[0].url)
        _ = await engine.enqueue(book: keptBook, source: validSource, chapters: keptChapters)
        try await waitForState(engine, bookURL: keptBook.bookUrl, chapterIndex: 0, state: .downloading)

        await engine.prepareForRestore()
        // The cancelled fetch parks behind the gate; release it before the
        // restore resumes so the new claim never races the parked continuation.
        await loader.release(keptChapters[0].url)
        await engine.finishRestore(books: [staleSourceBook, keptBook], sources: [validSource])

        #expect(await engine.task(bookURL: deletedBook.bookUrl) == nil)
        let storedURLs = scratch.storeReader.loadAll().map(\.book.bookUrl)
        #expect(!storedURLs.contains(deletedBook.bookUrl))
        let deletedBody = await cachedContent(cache, bookURL: deletedBook.bookUrl, chapterURL: deletedChapters[0].url)
        #expect(deletedBody == nil)

        let stale = try #require(await engine.task(bookURL: staleSourceBook.bookUrl))
        #expect(stale.isPaused)
        #expect(stale.cachedCount == 1)
        let persistedStale = try #require(scratch.storeReader.loadAll().first { $0.book.bookUrl == staleSourceBook.bookUrl })
        #expect(persistedStale.isPaused)

        try await waitForState(engine, bookURL: keptBook.bookUrl, chapterIndex: 1, state: .cached)
        await engine.waitForIdle()
        let kept = try #require(await engine.task(bookURL: keptBook.bookUrl))
        #expect(kept.cachedCount == 2)
        #expect(kept.isFinished)
    }

    @Test("恢复时读取书架失败不清空队列")
    func finishRestoreKeepsQueueWhenSnapshotMissing() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanup() }
        let cache = scratch.makeCache()
        let loader = ControlledChapterLoader()
        let book = makeBook("pi")
        let chapters = makeChapters(count: 2, book: book)

        let engine = OfflineDownloadEngine(directory: scratch.store, cache: cache, loader: loader, concurrency: 1)
        _ = await engine.enqueue(book: book, source: makeSource(), chapters: chapters)
        await engine.waitForIdle()

        await engine.prepareForRestore()
        await engine.finishRestore(books: nil, sources: nil)

        let restored = try #require(await engine.task(bookURL: book.bookUrl))
        #expect(restored.totalCount == 2)
        #expect(restored.cachedCount == 2)
        #expect(scratch.storeReader.loadAll().count == 1)
    }
}
