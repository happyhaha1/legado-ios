import Combine
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class BookDetailViewModel: ObservableObject {
    enum State: Equatable { case idle, loading, findingSource, ready, failed }
    typealias SourceSwitchCommit = @MainActor (BookSourceSwitchReport) async -> Bool
    typealias PreparedUpdateCommit = @MainActor (BookUpdateReport) async -> Bool

    @Published private(set) var state: State = .idle
    @Published private(set) var book: Book
    @Published private(set) var chapters: [BookChapter] = []
    @Published private(set) var diagnostics: [RuleDiagnostic] = []

    @Published private(set) var source: BookSource
    private var searchBook: SearchBook?
    private let service: NetworkBookService
    private let updateCoordinator: BookUpdateCoordinator
    private let sourceSwitchService: BookSourceSwitchService
    private var loadGeneration = 0
    private var restoredShelfBook = false
    private weak var observedLibrary: BookLibraryModel?
    private var shelfURLSubscription: AnyCancellable?
    private var switchedShelfURL: String?

    init(
        searchBook: SearchBook,
        source: BookSource,
        service: NetworkBookService = .init(),
        chapterRepository: any BookChapterRepository = AppBookChapterRepository.live(),
        sourceSwitchService: BookSourceSwitchService? = nil
    ) {
        self.searchBook = searchBook
        self.source = source
        self.service = service
        let chapters = chapterRepository
        updateCoordinator = BookUpdateCoordinator(repository: chapters, loader: service)
        self.sourceSwitchService = sourceSwitchService ?? BookSourceSwitchService(
            detailLoader: service,
            chapterLoader: service,
            contentLoader: service
        )
        var book = Book(
            bookUrl: searchBook.bookURL,
            name: searchBook.name,
            author: searchBook.author,
            origin: source.bookSourceUrl
        )
        book.originName = source.bookSourceName
        book.coverUrl = searchBook.coverURL
        book.intro = searchBook.intro
        book.kind = searchBook.kind
        self.book = book
    }

    init(book: Book, source: BookSource, service: NetworkBookService = .init()) {
        searchBook = nil
        self.book = book
        self.source = source
        self.service = service
        let chapters = AppBookChapterRepository.live()
        updateCoordinator = BookUpdateCoordinator(repository: chapters, loader: service)
        sourceSwitchService = BookSourceSwitchService(
            detailLoader: service,
            chapterLoader: service,
            contentLoader: service
        )
    }

    init(demoBook: Book, source: BookSource, chapters: [BookChapter]) {
        searchBook = nil
        book = demoBook
        self.source = source
        service = .init()
        updateCoordinator = .init()
        sourceSwitchService = .init()
        self.chapters = chapters
        state = .ready
    }

    func load(in library: BookLibraryModel, sources: [BookSource], forceRefresh: Bool = false) async {
        guard !BackupRuntimeState.isRestoring else { return }
        let restoreGeneration = BackupRuntimeState.generation
        observeShelf(library)
        restoreSourceAfterReading(from: library.books, sources: sources)
        if state == .idle, let stored = library.books.first(where: { $0.bookUrl == book.bookUrl }) {
            restoreLibraryBook(from: stored, sources: sources)
        }

        let requestedBook = book
        let wasShelved = library.contains(requestedBook)
        let commitSwitch: SourceSwitchCommit = { report in
            guard restoreGeneration == BackupRuntimeState.generation else { return false }
            let isShelved = library.books.contains { $0.bookUrl == requestedBook.bookUrl && $0.origin == requestedBook.origin }
            guard isShelved else { return !wasShelved }
            return await library.commitSourceSwitch(oldBookURL: requestedBook.bookUrl, report: report)
        }
        let commitUpdate: PreparedUpdateCommit = { report in
            guard restoreGeneration == BackupRuntimeState.generation else { return false }
            let isShelved = library.books.contains { $0.bookUrl == requestedBook.bookUrl && $0.origin == requestedBook.origin }
            guard isShelved else { return !wasShelved }
            return await library.commitPreparedUpdate(requestedBook: requestedBook, report: report)
        }
        if forceRefresh {
            await refresh(sources: sources, persistDirectory: false, commitSourceSwitch: commitSwitch, commitPreparedUpdate: commitUpdate)
        } else if state == .idle {
            await load(sources: sources, persistDirectory: false, runPreUpdateScript: wasShelved,
                       commitSourceSwitch: commitSwitch, commitPreparedUpdate: commitUpdate)
        }
        guard !Task.isCancelled, restoreGeneration == BackupRuntimeState.generation else { return }
        restoreLatestProgress(in: library)
    }

    private func observeShelf(_ library: BookLibraryModel) {
        guard observedLibrary !== library else { return }
        observedLibrary = library
        switchedShelfURL = nil
        shelfURLSubscription = library.bookURLChanges.sink { [weak self] change in
            guard let self, (switchedShelfURL ?? book.bookUrl) == change.from else { return }
            switchedShelfURL = change.to == book.bookUrl ? nil : change.to
        }
    }

    func readerDidFinish(_ reader: ReaderViewModel, openedFrom original: Book, in library: BookLibraryModel) {
        guard !BackupRuntimeState.isRestoring else { return }
        let sameEdition = reader.book.bookUrl == book.bookUrl && reader.book.origin == book.origin
        guard sameEdition || (original.bookUrl == book.bookUrl && original.origin == book.origin) else { return }
        if !sameEdition {
            applySourceSwitch(.init(book: reader.book, chapters: reader.chapters, exactChapterMatch: true), source: reader.imageSource)
        }
        restoreLatestProgress(in: library)
    }

    private func restoreLatestProgress(in library: BookLibraryModel) {
        if let stored = library.books.first(where: { $0.bookUrl == book.bookUrl && $0.origin == book.origin }) {
            restoreUserSettings(from: stored)
            restoreReadingProgress(from: stored)
        } else {
            restoreReadingProgress(library.pendingReadingProgress(for: book))
        }
    }

    func load(sources: [BookSource] = [], persistDirectory: Bool = true, runPreUpdateScript: Bool? = nil, forceRefresh: Bool = false,
              commitSourceSwitch: SourceSwitchCommit? = nil, commitPreparedUpdate: PreparedUpdateCommit? = nil) async {
        guard state == .idle else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        state = .loading
        if searchBook == nil || restoredShelfBook {
            let stored = await updateCoordinator.storedChapters(bookURL: book.bookUrl)
            guard acceptsLoad(generation) else { return }
            if !stored.isEmpty {
                if chapters.isEmpty || !forceRefresh { chapters = stored }
                if !forceRefresh { state = .ready }
                if !forceRefresh, BookshelfReadViewModel.matchesReadingProgress(book, chapters: stored) {
                    return
                }
            }
        }
        if let searchBook {
            let detail = await service.loadDetail(searchBook: searchBook, source: source)
            guard acceptsLoad(generation) else { return }
            let details = detail.book
            book.name = details.name
            book.author = details.author
            book.originName = details.originName
            if !details.tocUrl.isEmpty { book.tocUrl = details.tocUrl }
            book.type = details.type
            book.kind = details.kind ?? book.kind
            book.coverUrl = details.coverUrl ?? book.coverUrl
            book.intro = details.intro ?? book.intro
            book.charset = details.charset ?? book.charset
            book.wordCount = details.wordCount ?? book.wordCount
            book.latestChapterTitle = details.latestChapterTitle ?? book.latestChapterTitle
            book.originOrder = details.originOrder
            book.variable = details.variable ?? book.variable
            diagnostics += detail.diagnostics
        }
        let oldBookURL = book.bookUrl
        let toc = await updateCoordinator.refresh(book: book, source: source, persistDirectory: persistDirectory,
                                                  runPreUpdateScript: runPreUpdateScript ?? (searchBook == nil), isFromBookInfo: searchBook != nil)
        guard acceptsLoad(generation) else { return }
        if toc.refreshed, let commitPreparedUpdate {
            let committed = await commitPreparedUpdate(toc)
            guard acceptsLoad(generation) else { return }
            if !committed {
                diagnostics += toc.diagnostics
                diagnostics.append(.init(severity: .error, code: "toc.persistence",
                    message: "目录保存失败，已保留原书籍和阅读位置。", rule: oldBookURL))
                state = chapters.isEmpty ? .failed : .ready
                return
            }
        }
        guard acceptsLoad(generation) else { return }
        if !toc.chapters.isEmpty { chapters = toc.chapters }
        diagnostics += toc.diagnostics
        book = toc.book
        if book.bookUrl != oldBookURL {
            searchBook = nil
            switchedShelfURL = nil
        }
        if !chapters.isEmpty {
            state = .ready
            return
        }

        state = .findingSource
        if let available = await sourceSwitchService.firstAvailableSource(for: book, sources: sources) {
            guard acceptsLoad(generation) else { return }
            if let commitSourceSwitch, !(await commitSourceSwitch(available.report)) {
                diagnostics.append(.init(severity: .error, code: "source_switch.persistence",
                    message: "自动换源保存失败，已保留当前书源和阅读位置。", rule: book.bookUrl))
                state = .failed
                return
            }
            applySourceSwitch(available.report, source: available.source)
        } else {
            guard acceptsLoad(generation) else { return }
            state = .failed
        }
    }

    private func acceptsLoad(_ generation: Int) -> Bool {
        guard generation == loadGeneration else { return false }
        guard !Task.isCancelled else { state = .idle; return false }
        return true
    }

    func applySourceSwitch(_ report: BookSourceSwitchReport, source: BookSource) {
        loadGeneration &+= 1
        switchedShelfURL = nil
        searchBook = nil
        book = report.book
        chapters = report.chapters
        diagnostics = report.diagnostics
        self.source = source
        state = .ready
    }

    func restoreLibraryBook(from stored: Book, sources: [BookSource] = []) {
        guard state == .idle, stored.bookUrl == book.bookUrl else { return }
        if stored.origin != source.id,
           let resolved = sources.first(where: { $0.id == stored.origin }) {
            source = resolved
            searchBook = nil
        }
        restoredShelfBook = stored.origin == source.id
        book = stored
        book.origin = source.id
        book.originName = source.bookSourceName
    }

    private func restoreSourceAfterReading(from books: [Book], sources: [BookSource]) {
        guard state == .ready,
              let stored = books.first(where: { $0.bookUrl == (switchedShelfURL ?? book.bookUrl) }),
              stored.bookUrl != book.bookUrl || stored.origin != book.origin,
              let source = sources.first(where: { $0.id == stored.origin }) else { return }
        switchedShelfURL = nil
        book = stored
        self.source = source
        searchBook = nil
        chapters = []
        diagnostics = []
        state = .idle
    }

    func restoreUserSettings(from stored: Book) {
        guard stored.bookUrl == book.bookUrl else { return }
        book.group = stored.group
        book.order = stored.order
        book.customTag = stored.customTag
        book.customCoverUrl = stored.customCoverUrl
        book.customIntro = stored.customIntro
        book.canUpdate = stored.canUpdate
        book.readConfig = stored.readConfig
        book.syncTime = stored.syncTime
    }

    func restoreReadingProgress(from stored: Book) {
        guard stored.bookUrl == book.bookUrl, stored.origin == book.origin else { return }
        restoreReadingProgress(BookProgress(book: stored))
    }

    private func restoreReadingProgress(_ progress: BookProgress?) {
        guard let stored = progress, stored.durChapterTime >= book.durChapterTime else { return }
        if stored.durChapterTime == book.durChapterTime,
           stored.durChapterIndex == book.durChapterIndex, stored.durChapterPos == book.durChapterPos,
           stored.durChapterTitle == book.durChapterTitle { return }
        let chapterIndex = stored.durChapterTitle.flatMap { title in
            let position = min(max(stored.durChapterIndex, 0), max(chapters.count - 1, 0))
            return chapters.indices.filter { !chapters[$0].isVolume && chapters[$0].title == title }
                .min { abs($0 - position) < abs($1 - position) }
        } ?? stored.durChapterIndex
        guard chapters.indices.contains(chapterIndex), !chapters[chapterIndex].isVolume else { return }
        book.durChapterIndex = chapterIndex
        book.durChapterTitle = chapters[chapterIndex].title
        book.durChapterPos = stored.durChapterPos
        book.durChapterTime = stored.durChapterTime
    }

    func refresh(sources: [BookSource] = [], persistDirectory: Bool = true,
                 commitSourceSwitch: SourceSwitchCommit? = nil, commitPreparedUpdate: PreparedUpdateCommit? = nil) async {
        diagnostics = []
        state = .idle
        await load(sources: sources, persistDirectory: persistDirectory, runPreUpdateScript: true, forceRefresh: true,
                   commitSourceSwitch: commitSourceSwitch, commitPreparedUpdate: commitPreparedUpdate)
    }
}
