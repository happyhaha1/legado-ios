import Foundation

/// Serialises offline download work for every book in the app.
///
/// The engine owns queue state only; chapter bodies are written through
/// `ChapterContentCache` and fetched through the same `ChapterContentLoading`
/// path the reader uses, so source rules, rate limiting and cookies all behave
/// exactly like an online read.
///
/// Ordering guarantees:
/// - chapter states mutate only inside the actor, so a caller always observes a
///   consistent snapshot;
/// - a cancelled or removed task has a different `generation` (or is absent), so
///   a body that finishes after cancellation can never be stored;
/// - completed bodies are persisted through the cache before the chapter is
///   reported as cached, which makes restart recovery truthful.
public actor OfflineDownloadEngine {
    public static let defaultConcurrency = 3
    public static let maximumConcurrency = 6

    private struct Claim: Sendable {
        let id: UUID
        let bookURL: String
        let generation: Int
        let chapterIndex: Int
        let chapter: BookChapter
        let book: Book
        let source: BookSource
        let nextChapterURL: String?
    }

    private let store: OfflineDownloadStore
    private let cache: ChapterContentCache
    private let loader: any ChapterContentLoading
    private let concurrency: Int
    private let maxPages: Int
    private let persistInterval: Int64
    private let now: @Sendable () -> Int64

    private var tasksByBook: [String: OfflineDownloadTask] = [:]
    private var order: [String] = []
    private var lastServed: [String: Int64] = [:]
    private var claims: [String: [Int: UUID]] = [:]
    private var inFlight: [String: [UUID: Task<ChapterContentReport, Never>]] = [:]
    private var workers: [UUID: Task<Void, Never>] = [:]
    private var activeWorkers = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [UUID: AsyncStream<[OfflineDownloadTask]>.Continuation] = [:]
    private var lastPersisted: [String: Int64] = [:]
    private var isStarted = false
    private var isRestoring = false
    private var activeWrites = 0
    private var resumeAfterRestore = false

    /// - Parameters:
    ///   - directory: Metadata directory; defaults to Application Support.
    ///   - cache: Shared chapter cache; pass a temporary one in tests.
    ///   - loader: Chapter fetch path; defaults to `NetworkBookService`.
    ///   - concurrency: Maximum simultaneous chapter fetches across all books.
    ///   - persistInterval: Minimum spacing for intermediate metadata writes.
    ///   - now: Injectable clock in milliseconds, for deterministic tests.
    public init(
        directory: URL? = nil,
        cache: ChapterContentCache = .live(),
        loader: any ChapterContentLoading = NetworkBookService(),
        concurrency: Int = OfflineDownloadEngine.defaultConcurrency,
        maxPages: Int = 20,
        persistInterval: Int64 = 400,
        now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    ) {
        let store = directory.map { OfflineDownloadStore(directory: $0) } ?? .live()
        self.store = store
        self.cache = cache
        self.loader = loader
        self.concurrency = min(max(concurrency, 1), Self.maximumConcurrency)
        self.maxPages = max(maxPages, 1)
        self.persistInterval = max(persistInterval, 0)
        self.now = now

        var restored: [OfflineDownloadTask] = []
        for var task in store.loadAll() {
            // Nothing may stay "downloading" across launches: no in-flight work
            // survives process death, so those chapters go back to the queue.
            for index in task.chapters.indices where task.chapters[index].state == .downloading {
                task.chapters[index].state = .queued
                task.chapters[index].errorMessage = nil
            }
            restored.append(task)
        }
        let ordered = restored.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        for task in ordered {
            tasksByBook[task.id] = task
            order.append(task.id)
        }
    }

    public static func live() -> OfflineDownloadEngine {
        OfflineDownloadEngine(cache: .live(), loader: NetworkBookService())
    }

    // MARK: - Lifecycle

    /// Resumes every restored task that is not paused. Idempotent.
    public func startup() {
        guard !isStarted, !isRestoring else { return }
        isStarted = true
        notify()
        pump()
    }

    /// Stops all work and persists the queue as resumable. Outstanding results
    /// are rejected by bumping each task's generation.
    public func shutdown() {
        isStarted = false
        for worker in workers.values { worker.cancel() }
        workers.removeAll()
        activeWorkers = 0
        cancelAllInFlight()
        for bookURL in order {
            guard var task = tasksByBook[bookURL] else { continue }
            releaseClaims(bookURL: bookURL, in: &task)
            task.generation += 1
            task.updatedAt = now()
            tasksByBook[bookURL] = task
            persist(task, force: true)
        }
        notify()
        resolveIdleWaiters()
    }

    /// Suspends the queue before a backup restore replaces the database.
    ///
    /// Every worker and in-flight fetch is cancelled, each task's generation is
    /// bumped so late bodies can never be stored, and the resumable state is
    /// written. Waits until no cache write is in flight: new writes cannot start
    /// once `isRestoring` is set, so this is the barrier the restore relies on.
    /// Queue metadata and cached bodies stay untouched — they are device-local
    /// and never part of a backup archive.
    public func prepareForRestore() async {
        guard !isRestoring else { return }
        isRestoring = true
        resumeAfterRestore = isStarted
        isStarted = false
        for worker in workers.values { worker.cancel() }
        workers.removeAll()
        activeWorkers = 0
        cancelAllInFlight()
        for bookURL in order {
            guard var task = tasksByBook[bookURL] else { continue }
            releaseClaims(bookURL: bookURL, in: &task)
            task.generation += 1
            task.updatedAt = now()
            tasksByBook[bookURL] = task
            write(task)
        }
        notify()
        resolveIdleWaiters()
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while activeWrites > 0, DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Reconciles the queue with the shelf and sources loaded from the restored
    /// database.
    ///
    /// A task whose book is no longer on the shelf is deleted together with its
    /// cached bodies; a task whose source disappeared is paused so it cannot
    /// fetch with stale rules. Passing `nil` skips that check (a failed reload
    /// must not wipe the queue). This never writes to the shelf or sources.
    public func finishRestore(
        books: [Book]? = nil,
        sources: [BookSource]? = nil,
        resumeActive: Bool = true
    ) async {
        guard isRestoring else { return }
        var removed: [String] = []
        for bookURL in order {
            guard var task = tasksByBook[bookURL] else { continue }
            if let books {
                guard let stored = books.first(where: { $0.bookUrl == bookURL }) else {
                    removed.append(bookURL)
                    continue
                }
                task.book = stored
            }
            if let sources, !sources.contains(where: { $0.id == task.source.id }) {
                task.isPaused = true
            }
            task.updatedAt = now()
            tasksByBook[bookURL] = task
        }
        for bookURL in removed {
            tasksByBook[bookURL] = nil
            order.removeAll { $0 == bookURL }
            lastServed[bookURL] = nil
            lastPersisted[bookURL] = nil
            claims[bookURL] = nil
            cancelInFlight(bookURL: bookURL)
            do {
                try store.remove(bookURL: bookURL)
            } catch {
                DiagnosticLog.shared.record(.error, category: "离线下载",
                    message: "恢复后删除任务失败：\(error.localizedDescription)")
            }
            do {
                try await cache.remove(bookURL: bookURL)
            } catch {
                DiagnosticLog.shared.record(.error, category: "离线下载",
                    message: "恢复后清理缓存失败：\(error.localizedDescription)")
            }
        }
        isRestoring = false
        isStarted = resumeActive && resumeAfterRestore
        persistAll(force: true)
        notify()
        if isStarted {
            pump()
        }
    }

    // MARK: - Reading state

    public func tasks() -> [OfflineDownloadTask] {
        snapshot()
    }

    public func task(bookURL: String) -> OfflineDownloadTask? {
        tasksByBook[bookURL]
    }

    /// Snapshot stream: yields immediately, then on every state change. The
    /// buffering policy keeps the newest snapshot when a consumer is slow.
    public func changes() -> AsyncStream<[OfflineDownloadTask]> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[id] = continuation
            continuation.yield(snapshot())
            continuation.onTermination = { [weak self] _ in
                Task { await self?.endObservation(id) }
            }
        }
    }

    /// Resolves once no worker is fetching and every claim has landed.
    public func waitForIdle() async {
        guard activeWorkers > 0 else { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    /// Forces every task document to disk. Called on idle and by tests.
    public func flush() {
        for task in tasksByBook.values {
            persist(task, force: true)
        }
        notify()
    }

    // MARK: - Enqueue

    /// Adds a book's chapters to the queue.
    ///
    /// `chapters` is expected to be the current directory; `startIndex` and
    /// `limit` narrow the slice that should be downloaded. Volume entries are
    /// skipped. Chapters already present keep their progress, so re-enqueueing
    /// after a directory refresh never re-downloads cached bodies.
    @discardableResult
    public func enqueue(
        book: Book,
        source: BookSource,
        chapters: [BookChapter],
        startIndex: Int = 0,
        limit: Int? = nil
    ) -> OfflineDownloadTask? {
        guard !isRestoring else { return nil }
        guard book.origin != "local", !book.bookUrl.isEmpty else { return nil }
        if let limit, limit <= 0 { return tasksByBook[book.bookUrl] }
        guard !chapters.isEmpty else { return tasksByBook[book.bookUrl] }

        // `startIndex` addresses the caller's directory array, so volume rows
        // keep their position; only readable chapters are queued.
        let start = min(max(startIndex, 0), chapters.count - 1)
        var selected: [BookChapter] = []
        for chapter in chapters[start...] where !chapter.isVolume && !chapter.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selected.append(chapter)
            if let limit, selected.count >= limit { break }
        }

        // Union of the selected slice and chapters already queued: an enqueue of
        // a later range must not drop earlier progress.
        let existing = tasksByBook[book.bookUrl]
        var byURL: [String: OfflineDownloadChapter] = [:]
        for record in existing?.chapters ?? [] {
            byURL[record.chapter.url] = record
        }
        var added = false
        for chapter in selected {
            if byURL[chapter.url] == nil {
                byURL[chapter.url] = OfflineDownloadChapter(chapter: chapter, updatedAt: now())
                added = true
            } else {
                byURL[chapter.url]?.chapter = chapter
            }
        }
        guard existing != nil || added else { return existing }

        var records = Array(byURL.values).sorted { ($0.chapter.index, $0.chapter.url) < ($1.chapter.index, $1.chapter.url) }
        // `nextChapterURL` must point into the real directory even when only a
        // slice is queued, otherwise the last chapter of a partial enqueue would
        // look like the end of the book to content rules.
        let readable = chapters.filter { !$0.isVolume && !$0.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        var nextByURL: [String: String] = [:]
        for position in readable.indices where position + 1 < readable.count {
            nextByURL[readable[position].url] = readable[position + 1].url
        }
        let readableURLs = Set(readable.map(\.url))
        for index in records.indices {
            if let next = nextByURL[records[index].chapter.url] {
                records[index].nextChapterURL = next
            } else if readableURLs.contains(records[index].chapter.url) {
                records[index].nextChapterURL = nil
            }
        }

        var task = existing ?? OfflineDownloadTask(
            book: book,
            source: source,
            chapters: [],
            createdAt: now(),
            updatedAt: now()
        )
        if existing == nil {
            order.append(book.bookUrl)
        }
        task.book = book
        task.source = source
        task.chapters = records
        task.isPaused = false
        task.updatedAt = now()
        tasksByBook[book.bookUrl] = task
        order.sort { (tasksByBook[$0]?.createdAt ?? 0, $0) < (tasksByBook[$1]?.createdAt ?? 0, $1) }
        persist(task, force: true)
        isStarted = true
        notify()
        pump()
        return task
    }

    // MARK: - Controls

    public func pause(bookURL: String) {
        guard !isRestoring, var task = tasksByBook[bookURL], !task.isPaused else { return }
        task.isPaused = true
        releaseClaims(bookURL: bookURL, in: &task)
        cancelInFlight(bookURL: bookURL)
        task.updatedAt = now()
        tasksByBook[bookURL] = task
        persist(task, force: true)
        notify()
    }

    public func resume(bookURL: String) {
        guard !isRestoring, var task = tasksByBook[bookURL], task.isPaused else { return }
        task.isPaused = false
        task.updatedAt = now()
        tasksByBook[bookURL] = task
        persist(task, force: true)
        isStarted = true
        notify()
        pump()
    }

    /// Drops the task and its metadata. Chapter bodies already written stay in
    /// the reading cache unless `remove(bookURL:)` is used.
    @discardableResult
    public func cancel(bookURL: String) -> Bool {
        guard !isRestoring, tasksByBook.removeValue(forKey: bookURL) != nil else { return false }
        order.removeAll { $0 == bookURL }
        lastServed[bookURL] = nil
        claims[bookURL] = nil
        lastPersisted[bookURL] = nil
        cancelInFlight(bookURL: bookURL)
        do {
            try store.remove(bookURL: bookURL)
        } catch {
            DiagnosticLog.shared.record(.error, category: "离线下载", message: "删除下载任务失败：\(error.localizedDescription)")
        }
        notify()
        return true
    }

    /// Selective cleanup: removes the task and every cached body of that book.
    public func remove(bookURL: String) async {
        guard !isRestoring else { return }
        let hadTask = cancel(bookURL: bookURL)
        do {
            try await cache.remove(bookURL: bookURL)
        } catch {
            DiagnosticLog.shared.record(.error, category: "离线下载", message: "清理章节缓存失败：\(error.localizedDescription)")
        }
        if hadTask {
            notify()
        }
    }

    /// Requeues failed chapters and resumes the task.
    public func retryFailed(bookURL: String) {
        guard !isRestoring, var task = tasksByBook[bookURL] else { return }
        var changed = false
        for index in task.chapters.indices where task.chapters[index].state == .failed {
            task.chapters[index].state = .queued
            task.chapters[index].errorMessage = nil
            task.chapters[index].bytes = 0
            task.chapters[index].updatedAt = now()
            changed = true
        }
        guard changed else { return }
        task.isPaused = false
        task.updatedAt = now()
        tasksByBook[bookURL] = task
        persist(task, force: true)
        isStarted = true
        notify()
        pump()
    }

    /// Re-checks cached chapters against the chapter cache and requeues any body
    /// that disappeared (cache eviction or a manual cache clear).
    public func reconcile(bookURL: String) async {
        guard !isRestoring, let task = tasksByBook[bookURL] else { return }
        var missing: Set<String> = []
        for record in task.chapters where record.state == .cached {
            let cached = try? await cache.load(bookURL: bookURL, chapterURL: record.chapter.url)
            let usable = cached.map { $0.sourceID == nil || $0.sourceID == task.source.id } ?? false
            if !usable {
                missing.insert(record.chapter.url)
            }
        }
        guard !isRestoring, !missing.isEmpty,
              var current = tasksByBook[bookURL],
              current.generation == task.generation else { return }
        var changed = false
        for index in current.chapters.indices
        where current.chapters[index].state == .cached && missing.contains(current.chapters[index].chapter.url) {
            current.chapters[index].state = .queued
            current.chapters[index].bytes = 0
            current.chapters[index].errorMessage = nil
            current.chapters[index].updatedAt = now()
            changed = true
        }
        guard changed else { return }
        current.updatedAt = now()
        tasksByBook[bookURL] = current
        persist(current, force: true)
        notify()
        pump()
    }

    public func reconcileAll() async {
        for bookURL in order {
            await reconcile(bookURL: bookURL)
        }
    }

    /// Called after the chapter cache was emptied: nothing is cached any more,
    /// so queued state is restored and every task pauses instead of silently
    /// re-downloading what the user just deleted.
    public func cacheWasCleared() {
        guard !isRestoring else { return }
        for bookURL in order {
            guard var task = tasksByBook[bookURL] else { continue }
            for index in task.chapters.indices where task.chapters[index].state == .cached {
                task.chapters[index].state = .queued
                task.chapters[index].bytes = 0
                task.chapters[index].errorMessage = nil
                task.chapters[index].updatedAt = now()
            }
            task.isPaused = true
            releaseClaims(bookURL: bookURL, in: &task)
            cancelInFlight(bookURL: bookURL)
            task.updatedAt = now()
            tasksByBook[bookURL] = task
            persist(task, force: true)
        }
        notify()
    }

    // MARK: - Scheduling

    private func snapshot() -> [OfflineDownloadTask] {
        order.compactMap { tasksByBook[$0] }.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    private func notify() {
        guard !observers.isEmpty else { return }
        let value = snapshot()
        for observer in observers.values {
            observer.yield(value)
        }
    }

    private func endObservation(_ id: UUID) {
        observers[id] = nil
    }

    private func pump() {
        guard isStarted else {
            if activeWorkers == 0 { resolveIdleWaiters() }
            return
        }
        while activeWorkers < concurrency, activeWorkers < runnableCount() {
            activeWorkers += 1
            let id = UUID()
            let worker = Task { [weak self] in
                await self?.workerLoop()
                await self?.workerDidExit(id)
            }
            workers[id] = worker
        }
        if activeWorkers == 0 {
            persistAll(force: true)
            resolveIdleWaiters()
        }
    }

    private func workerLoop() async {
        while isStarted, !Task.isCancelled, let claim = claimNext() {
            await perform(claim)
        }
    }

    private func workerDidExit(_ id: UUID) {
        // `shutdown()` and `prepareForRestore()` unregister workers they cancel;
        // ignoring those exits keeps the counter honest for the workers that
        // start afterwards.
        guard workers.removeValue(forKey: id) != nil else { return }
        activeWorkers = max(activeWorkers - 1, 0)
        pump()
        if activeWorkers == 0 {
            persistAll(force: true)
            resolveIdleWaiters()
        }
    }

    private func resolveIdleWaiters() {
        guard activeWorkers == 0 else { return }
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func runnableCount() -> Int {
        guard isStarted else { return 0 }
        return tasksByBook.values.reduce(0) { $0 + ($1.isPaused ? 0 : $1.queuedCount) }
    }

    /// Claims the oldest queued chapter, least-recently-served book first, so
    /// concurrent workers spread across books instead of draining one book.
    private func claimNext() -> Claim? {
        let candidates = tasksByBook.values.filter { !$0.isPaused && $0.queuedCount > 0 }
        guard let task = candidates.min(by: { left, right in
            let leftServed = lastServed[left.id] ?? 0
            let rightServed = lastServed[right.id] ?? 0
            if leftServed != rightServed { return leftServed < rightServed }
            return (left.createdAt, left.id) < (right.createdAt, right.id)
        }),
        let index = task.chapters.firstIndex(where: { $0.state == .queued }) else { return nil }

        let claimID = UUID()
        var updated = task
        updated.chapters[index].state = .downloading
        updated.chapters[index].updatedAt = now()
        tasksByBook[task.id] = updated
        claims[task.id, default: [:]][index] = claimID
        lastServed[task.id] = now()
        notify()
        return Claim(
            id: claimID,
            bookURL: task.id,
            generation: task.generation,
            chapterIndex: index,
            chapter: updated.chapters[index].chapter,
            book: task.book,
            source: task.source,
            nextChapterURL: updated.chapters[index].nextChapterURL
        )
    }

    private func perform(_ claim: Claim) async {
        let loader = self.loader
        let maxPages = self.maxPages
        let handle = Task {
            await loader.loadContent(
                book: claim.book,
                chapter: claim.chapter,
                source: claim.source,
                nextChapterURL: claim.nextChapterURL,
                maxPages: maxPages
            )
        }
        inFlight[claim.bookURL, default: [:]][claim.id] = handle
        let report = await handle.value
        let abandoned = handle.isCancelled || Task.isCancelled
        if var handles = inFlight[claim.bookURL] {
            handles[claim.id] = nil
            inFlight[claim.bookURL] = handles.isEmpty ? nil : handles
        }
        await record(report, for: claim, abandoned: abandoned)
    }

    // MARK: - Result handling

    private func record(_ report: ChapterContentReport, for claim: Claim, abandoned: Bool) async {
        guard var task = tasksByBook[claim.bookURL],
              task.generation == claim.generation,
              claims[claim.bookURL]?[claim.chapterIndex] == claim.id,
              task.chapters.indices.contains(claim.chapterIndex),
              task.chapters[claim.chapterIndex].id == claim.chapter.url else {
            // The task was removed or its work abandoned; the claim id no longer
            // matches, so this result must not touch queue state.
            return
        }
        claims[claim.bookURL]?[claim.chapterIndex] = nil
        if claims[claim.bookURL]?.isEmpty == true {
            claims[claim.bookURL] = nil
        }
        let index = claim.chapterIndex

        if abandoned || !isStarted || isRestoring {
            task.chapters[index].state = .queued
            task.chapters[index].errorMessage = nil
            task.chapters[index].bytes = 0
            task.chapters[index].updatedAt = now()
            task.updatedAt = now()
            tasksByBook[claim.bookURL] = task
            persist(task, force: false)
            notify()
            return
        }

        let trimmed = report.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let failureMessage: String?
        if !trimmed.isEmpty, !report.diagnostics.contains(where: { $0.severity == .error }) {
            failureMessage = nil
        } else if let diagnostic = report.diagnostics.first(where: { $0.severity == .error }) {
            failureMessage = diagnostic.message
        } else {
            failureMessage = "章节正文为空"
        }

        if let failureMessage {
            task.chapters[index].state = .failed
            task.chapters[index].errorMessage = failureMessage
            task.chapters[index].bytes = 0
            task.chapters[index].updatedAt = now()
            task.updatedAt = now()
            tasksByBook[claim.bookURL] = task
            persist(task, force: task.remainingCount == 0)
            notify()
            return
        }

        let bytes = report.content.utf8.count + (report.supplementalContent?.utf8.count ?? 0)
        var saveError: String?
        activeWrites += 1
        do {
            try await cache.save(CachedChapterContent(
                bookURL: claim.bookURL,
                chapterURL: claim.chapter.url,
                title: report.title ?? claim.chapter.title,
                content: report.content,
                supplementalContent: report.supplementalContent,
                savedAt: now(),
                sourceID: claim.source.id
            ))
        } catch {
            saveError = error.localizedDescription
        }
        activeWrites -= 1
        if let saveError {
            DiagnosticLog.shared.record(.error, category: "离线下载", message: "正文保存失败：\(saveError)")
        }

        guard var current = tasksByBook[claim.bookURL], current.generation == claim.generation else {
            // Removed (or abandoned) while the body was being written: a late
            // result must not outlive the task it belongs to.
            if saveError == nil {
                activeWrites += 1
                try? await cache.remove(bookURL: claim.bookURL, chapterURL: claim.chapter.url)
                activeWrites -= 1
            }
            return
        }
        guard current.chapters.indices.contains(index),
              current.chapters[index].id == claim.chapter.url else { return }

        if let saveError {
            current.chapters[index].state = .failed
            current.chapters[index].errorMessage = "缓存写入失败：\(saveError)"
            current.chapters[index].bytes = 0
        } else {
            current.chapters[index].state = .cached
            current.chapters[index].errorMessage = nil
            current.chapters[index].bytes = bytes
        }
        current.chapters[index].updatedAt = now()
        current.updatedAt = now()
        tasksByBook[claim.bookURL] = current
        persist(current, force: current.remainingCount == 0)
        notify()
    }

    // MARK: - Helpers

    private func persist(_ task: OfflineDownloadTask, force: Bool) {
        guard !isRestoring else { return }
        let stamp = now()
        if !force, stamp - (lastPersisted[task.id] ?? 0) < persistInterval {
            return
        }
        lastPersisted[task.id] = stamp
        write(task)
    }

    private func write(_ task: OfflineDownloadTask) {
        do {
            try store.save(task)
        } catch {
            DiagnosticLog.shared.record(.error, category: "离线下载", message: "下载任务保存失败：\(error.localizedDescription)")
        }
    }

    private func persistAll(force: Bool) {
        for task in tasksByBook.values {
            persist(task, force: force)
        }
    }

    private func releaseClaims(bookURL: String, in task: inout OfflineDownloadTask) {
        claims[bookURL] = nil
        for index in task.chapters.indices where task.chapters[index].state == .downloading {
            task.chapters[index].state = .queued
            task.chapters[index].errorMessage = nil
            task.chapters[index].updatedAt = now()
        }
    }

    private func cancelInFlight(bookURL: String) {
        guard let handles = inFlight.removeValue(forKey: bookURL) else { return }
        for handle in handles.values {
            handle.cancel()
        }
    }

    private func cancelAllInFlight() {
        let handles = inFlight.values.flatMap { $0.values }
        inFlight.removeAll()
        for handle in handles {
            handle.cancel()
        }
    }
}
