import Foundation
import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif
struct RSSSourceImportPreview: Identifiable {
    let id: UUID
    let sources: [RssSource]

    init(id: UUID = UUID(), sources: [RssSource]) {
        self.id = id
        self.sources = sources
    }
}

@MainActor
final class RSSLibraryModel: ObservableObject {
    @Published private(set) var sources: [RssSource] = []
    @Published private(set) var articles: [RssArticle] = []
    @Published private(set) var stars: [RssStar] = []
    @Published private(set) var records: [RssReadRecord] = []
    @Published private(set) var isWorking = false
    @Published var errorMessage: String?
    @Published var pendingImport: RSSSourceImportPreview?

    private var sourceRepository: SQLiteRssSourceRepository { get throws { .init(database: try database) } }
    private var articleRepository: SQLiteRssArticleRepository { get throws { .init(database: try database) } }
    private var starRepository: SQLiteRssStarRepository { get throws { .init(database: try database) } }
    private var recordRepository: SQLiteRssReadRecordRepository { get throws { .init(database: try database) } }
    private let service: RSSService
    private let importer = RSSSourceImporter()
    private let databaseResult: Result<LegadoDatabase, Error>
    private var database: LegadoDatabase { get throws { try databaseResult.get() } }
    private var nextURL: String?
    private var page = 1
    private var order: Int64 = 0
    private struct Feed: Equatable {
        let origin: String
        let sort: String
        let key: String?
    }
    private var activeFeed: Feed?
    private var articleRequestID = UUID()
    private var loadingMoreRequestID: UUID?
    private var activeOperations = 0
    private var loadGeneration = 0

    init(database: LegadoDatabase, service: RSSService = .init()) {
        databaseResult = .success(database)
        self.service = service
    }

    private init(databaseError: Error) {
        let error = LegadoDatabaseError.open("订阅数据库无法打开：\(databaseError.localizedDescription)。请检查存储空间后重新启动应用。")
        databaseResult = .failure(error)
        service = .init()
        errorMessage = error.localizedDescription
    }

    static func live(databaseURL: URL = LegadoDatabase.defaultURL()) -> RSSLibraryModel {
        do { return .init(database: try LegadoDatabase(url: databaseURL)) }
        catch { return .init(databaseError: error) }
    }

    func load() async {
        guard !BackupRuntimeState.isRestoring else { return }
        let generation = loadGeneration
        do {
            async let loadedSources = sourceRepository.all()
            async let loadedStars = starRepository.all()
            async let loadedRecords = recordRepository.all()
            let value = try await (loadedSources, loadedStars, loadedRecords)
            guard generation == loadGeneration else { return }
            (sources, stars, records) = value
        } catch { present(error) }
    }

    /// Cancels in-flight feed requests and drops cached articles before the
    /// backup service replaces the database, so their results cannot be written
    /// over restored subscriptions.
    func prepareForRestore() async {
        loadGeneration &+= 1
        articleRequestID = UUID()
        loadingMoreRequestID = nil
        activeFeed = nil
        nextURL = nil
        page = 1
        order = 0
        articles = []
        pendingImport = nil
    }

    /// Force-reloads subscriptions, stars and read records after a restore so
    /// rows the backup removed disappear even though the lists were populated.
    func reloadAfterRestore() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        articleRequestID = UUID()
        loadingMoreRequestID = nil
        activeFeed = nil
        nextURL = nil
        page = 1
        order = 0
        articles = []
        pendingImport = nil
        do {
            async let loadedSources = sourceRepository.all()
            async let loadedStars = starRepository.all()
            async let loadedRecords = recordRepository.all()
            let value = try await (loadedSources, loadedStars, loadedRecords)
            guard generation == loadGeneration else { return }
            (sources, stars, records) = value
            errorMessage = nil
        } catch {
            guard generation == loadGeneration else { return }
            sources = []
            stars = []
            records = []
            present(error)
        }
    }

    /// Restore rejections are not user-visible failures: the backup screen owns
    /// the UI while the stores are replaced.
    private func present(_ error: Error) {
        guard !(error is BackupRestoreInProgressError) else { return }
        errorMessage = error.localizedDescription
    }

    func importFiles(_ urls: [URL]) async -> Bool {
        await stageImport {
            var visited = Set<String>()
            var incoming: [RssSource] = []
            for url in urls {
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                incoming += try await self.resolve(Data(contentsOf: url), visited: &visited)
            }
            return incoming
        }
    }

    func importText(_ text: String) async -> Bool {
        await stageImport {
            let input = try RuleImportInput.parse(text, kind: "rssSource")
            var visited = Set<String>()
            switch input {
            case .json(let value):
                return try await self.resolve(Data(value.utf8), visited: &visited)
            case .remote(let url, _):
                visited.insert(url.absoluteString)
                return try await self.resolve(try await self.fetch(input), visited: &visited)
            }
        }
    }

    func applySilentSubscription(_ data: Data) async throws {
        guard !BackupRuntimeState.isRestoring else { throw BackupRestoreInProgressError() }
        let epoch = BackupRuntimeState.generation
        let incoming = try importer.decode(data).sources
        let updates = incoming.filter { source in
            guard let old = sources.first(where: { $0.sourceUrl == source.sourceUrl }) else { return true }
            return old.lastUpdateTime < source.lastUpdateTime
        }
        guard !updates.isEmpty else { return }
        let updated = try importer.merge(updates, into: sources, options: .init())
        try await sourceRepository.save(updated)
        guard epoch == BackupRuntimeState.generation else { throw BackupRestoreInProgressError() }
        sources = try await sourceRepository.all()
    }

    func confirmImport(selectedURLs: Set<String>, options: RSSSourceImportOptions = .init()) async -> Bool {
        guard !BackupRuntimeState.isRestoring else { return false }
        guard let preview = pendingImport else { errorMessage = "没有待确认的订阅源"; return false }
        let selected = preview.sources.filter { selectedURLs.contains($0.sourceUrl) }
        guard !selected.isEmpty else { pendingImport = nil; return true }
        activeOperations += 1
        isWorking = true
        defer { activeOperations -= 1; isWorking = activeOperations > 0 }
        do {
            let merged = try importer.merge(selected, into: sources, options: options)
            try await sourceRepository.save(merged)
            sources = try await sourceRepository.all()
            pendingImport = nil
            errorMessage = nil
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func moveToTop(_ source: RssSource) async {
        guard let index = sources.firstIndex(where: { $0.sourceUrl == source.sourceUrl }) else { return }
        var values = sources
        let value = values.remove(at: index)
        values.insert(value, at: 0)
        for index in values.indices { values[index].customOrder = index }
        await persist(values)
    }

    func setEnabled(_ enabled: Bool, source: RssSource) async {
        await setEnabled(enabled, sources: [source])
    }

    func setEnabled(_ enabled: Bool, sources selected: [RssSource]) async {
        guard !selected.isEmpty else { return }
        let urls = Set(selected.map(\.sourceUrl))
        var values = sources
        for index in values.indices where urls.contains(values[index].sourceUrl) {
            values[index].enabled = enabled
        }
        await persist(values)
    }

    func remove(_ source: RssSource) async {
        await remove(sources: [source])
    }

    func remove(sources selected: [RssSource]) async {
        guard !selected.isEmpty else { return }
        let urls = Set(selected.map(\.sourceUrl))
        var values = sources.filter { !urls.contains($0.sourceUrl) }
        for index in values.indices { values[index].customOrder = index }
        await persist(values)
    }

    func setGroup(_ group: String, sources selected: [RssSource], append: Bool) async {
        guard !selected.isEmpty else { return }
        let value = group.trimmingCharacters(in: .whitespacesAndNewlines)
        if append, value.isEmpty { return }
        let urls = Set(selected.map(\.sourceUrl))
        var values = sources
        for index in values.indices where urls.contains(values[index].sourceUrl) {
            if append { values[index].addGroups(value) }
            else { values[index].sourceGroup = value }
        }
        await persist(values)
    }

    func moveSources(from offsets: IndexSet, to destination: Int) async {
        var values = sources
        values.move(fromOffsets: offsets, toOffset: destination)
        for index in values.indices { values[index].customOrder = index }
        await persist(values)
    }

    func save(_ value: RssSource, replacing originalURL: String?) async -> Bool {
        let name = value.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = value.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !url.isEmpty else { errorMessage = "订阅名称和URL不能为空"; return false }
        guard !BackupRuntimeState.isRestoring else { return false }
        do {
            var source = value; source.sourceName = name; source.sourceUrl = url
            let original = originalURL.flatMap { key in sources.first { $0.sourceUrl == key } }
            let encoder = JSONEncoder()
            let oldData = try encoder.encode(original)
            let newData = try encoder.encode(source)
            if oldData != newData { source.lastUpdateTime = Int64(Date().timeIntervalSince1970 * 1_000) }
            if let originalURL, originalURL != source.sourceUrl {
                try await starRepository.updateOrigin(from: originalURL, to: source.sourceUrl)
                try await articleRepository.updateOrigin(from: originalURL, to: source.sourceUrl)
                try await database.deleteSourceVariables(originalURL)
            }
            var values = sources.filter { $0.sourceUrl != originalURL && $0.sourceUrl != source.sourceUrl }
            values.append(source)
            try await sourceRepository.save(values)
            sources = try await sourceRepository.all()
            return true
        } catch { errorMessage = error.localizedDescription; return false }
    }

    func refresh(_ source: RssSource, sortName: String? = nil, sortURL: String? = nil, key: String? = nil) async {
        guard !BackupRuntimeState.isRestoring else { return }
        let name = sortName ?? source.sourceName
        let url = sortURL ?? source.sortUrl?.nilIfBlank ?? source.sourceUrl
        let feed = Feed(origin: source.sourceUrl, sort: name, key: key)
        let requestID = UUID()
        let epoch = BackupRuntimeState.generation
        articleRequestID = requestID
        loadingMoreRequestID = nil
        if activeFeed != feed {
            articles = []
            nextURL = nil
            page = 1
        }
        activeFeed = feed
        await perform(isCurrent: { self.articleRequestID == requestID && epoch == BackupRuntimeState.generation }) {
            let report = try await self.service.articles(sortName: name, sortURL: url, source: source, page: 1, key: key)
            guard self.articleRequestID == requestID, epoch == BackupRuntimeState.generation else { return }
            var nextOrder = Int64(Date().timeIntervalSince1970 * 1_000)
            var values = report.result.articles
            for index in values.indices { values[index].order = nextOrder; nextOrder -= 1 }
            let articles: [RssArticle]
            if key != nil {
                // Search results belong to this query, not the persistent feed.
                let records = try await self.recordRepository.all()
                let readLinks = Set(records.map(\.record))
                for index in values.indices { values[index].read = readLinks.contains(values[index].link) }
                articles = values
            } else {
                if source.ruleNextPage?.nilIfBlank != nil {
                    try await self.articleRepository.replace(values, origin: source.sourceUrl, sort: name)
                } else {
                    try await self.articleRepository.put(values)
                }
                articles = try await self.articleRepository.articles(origin: source.sourceUrl, sort: name)
            }
            guard self.articleRequestID == requestID, epoch == BackupRuntimeState.generation else { return }
            self.page = 1
            self.order = nextOrder
            self.nextURL = report.result.nextURL
            self.articles = articles
        }
    }

    func loadMore(_ source: RssSource, sortName: String? = nil, key: String? = nil) async {
        let name = sortName ?? source.sourceName
        guard activeFeed == Feed(origin: source.sourceUrl, sort: name, key: key),
              !BackupRuntimeState.isRestoring,
              loadingMoreRequestID == nil, let nextURL, !nextURL.isEmpty else { return }
        let requestID = articleRequestID
        let epoch = BackupRuntimeState.generation
        loadingMoreRequestID = requestID
        defer { if loadingMoreRequestID == requestID { loadingMoreRequestID = nil } }
        let nextPage = page + 1
        await perform(isCurrent: { self.articleRequestID == requestID && epoch == BackupRuntimeState.generation }) {
            let report = try await self.service.articles(sortName: name, sortURL: nextURL, source: source, page: nextPage, key: key)
            guard self.articleRequestID == requestID, epoch == BackupRuntimeState.generation else { return }
            var nextOrder = self.order
            var values = report.result.articles
            for index in values.indices { values[index].order = nextOrder; nextOrder -= 1 }
            let articles: [RssArticle]
            if key != nil {
                let records = try await self.recordRepository.all()
                guard self.articleRequestID == requestID, epoch == BackupRuntimeState.generation else { return }
                let readLinks = Set(records.map(\.record))
                for index in values.indices { values[index].read = readLinks.contains(values[index].link) }
                var seen = Set(self.articles.map(\.id))
                articles = self.articles + values.filter { seen.insert($0.id).inserted }
            } else {
                try await self.articleRepository.append(values)
                articles = try await self.articleRepository.articles(origin: source.sourceUrl, sort: name)
            }
            guard self.articleRequestID == requestID, epoch == BackupRuntimeState.generation else { return }
            self.page = nextPage
            self.order = nextOrder
            self.nextURL = report.result.nextURL
            self.articles = articles
        }
    }

    func read(_ article: RssArticle) async {
        guard !BackupRuntimeState.isRestoring else { return }
        do {
            try await recordRepository.insertIgnoringExisting(article.record())
            records = try await recordRepository.all()
            if let index = articles.firstIndex(of: article) { articles[index].read = true }
        }
        catch { errorMessage = error.localizedDescription }
    }
    func readingMode(for article: RssArticle, source: RssSource, forceRefresh: Bool = false) async -> RSSReadingMode {
        let policy = RSSReadingPolicy()
        if !forceRefresh, article.type == 0, article.description?.nilIfBlank != nil {
            return policy.mode(article: article, source: source)
        }
        guard let rule = source.ruleContent?.nilIfBlank else {
            return policy.mode(article: article, source: source)
        }
        let epoch = BackupRuntimeState.generation
        do {
            let fetched = try await service.contentDetailed(article: article, rule: rule, source: source)
            let content = fetched.content
            var updated = fetched.article
            if article.type == 0 {
                updated.description = content
                guard epoch == BackupRuntimeState.generation, !BackupRuntimeState.isRestoring else {
                    return .html(content: content, baseURL: source.loadWithBaseUrl ? fetched.finalURL : nil)
                }
                // Scripts can adjust their working URL and source context, but
                // a content refresh updates the entry the user opened. It must
                // not move primary keys or overwrite another cached article.
                var persisted = updated
                persisted.origin = article.origin
                persisted.sort = article.sort
                persisted.link = article.link
                try await articleRepository.put([persisted])
                if var star = try await starRepository.star(origin: article.origin, link: article.link) {
                    star.description = content
                    star.variable = updated.variable
                    try await starRepository.save(star)
                    stars = try await starRepository.all()
                }
                if let index = articles.firstIndex(where: { $0.id == article.id }) { articles[index] = persisted }
                return .html(content: content, baseURL: source.loadWithBaseUrl ? fetched.finalURL : nil)
            }
            return policy.mode(article: updated, source: source, resolvedContent: content)
        } catch {
            errorMessage = error.localizedDescription
            if article.type == 0 { return .html(content: "加载正文失败\n\(error.localizedDescription)", baseURL: nil) }
            return policy.mode(article: article, source: source)
        }
    }
    func toggleStar(_ article: RssArticle) async {
        guard !BackupRuntimeState.isRestoring else { return }
        do {
            if try await starRepository.star(origin: article.origin, link: article.link) != nil {
                try await starRepository.remove(origin: article.origin, link: article.link)
            } else { try await starRepository.save(article.star()) }
            stars = try await starRepository.all()
        } catch { errorMessage = error.localizedDescription }
    }
    func isStarred(_ article: RssArticle) -> Bool { stars.contains { $0.origin == article.origin && $0.link == article.link } }

    func removeStar(_ value: RssStar) async {
        guard !BackupRuntimeState.isRestoring else { return }
        do { try await starRepository.remove(origin: value.origin, link: value.link); stars = try await starRepository.all() }
        catch { errorMessage = error.localizedDescription }
    }

    func saveStar(_ value: RssStar) async {
        guard !BackupRuntimeState.isRestoring else { return }
        do { try await starRepository.save(value); stars = try await starRepository.all() }
        catch { errorMessage = error.localizedDescription }
    }

    func clearStars() async {
        guard !BackupRuntimeState.isRestoring else { return }
        do { try await starRepository.clear(); stars = [] }
        catch { errorMessage = error.localizedDescription }
    }

    func clearRecords() async {
        guard !BackupRuntimeState.isRestoring else { return }
        do { try await recordRepository.clear(); records = [] }
        catch { errorMessage = error.localizedDescription }
    }

    private func fetch(_ input: RuleImportInput) async throws -> Data {
        guard let request = input.request() else { throw URLError(.badURL) }
        let (data, response) = try await URLSessionHTTPTransport.shared.download(for: request)
        guard (response as? HTTPURLResponse).map({ (200...299).contains($0.statusCode) }) != false else { throw URLError(.badServerResponse) }
        return data
    }
    private func download(_ value: String) async throws -> Data {
        try await fetch(try RuleImportInput.parse(value, kind: "rssSource"))
    }
    private func resolve(_ data: Data, visited: inout Set<String>) async throws -> [RssSource] {
        let payload = try importer.decode(data)
        var sources = payload.sources
        for remote in payload.subscriptionURLs {
            let key: String
            switch try RuleImportInput.parse(remote, kind: "rssSource") {
            case .remote(let url, _): key = url.absoluteString
            case .json: key = remote
            }
            guard visited.insert(key).inserted else { throw RSSSourceImportError.cyclicReference(key) }
            sources += try await resolve(try await download(remote), visited: &visited)
        }
        return sources
    }
    private func stageImport(_ operation: () async throws -> [RssSource]) async -> Bool {
        guard !BackupRuntimeState.isRestoring else { return false }
        let epoch = BackupRuntimeState.generation
        activeOperations += 1
        isWorking = true
        defer { activeOperations -= 1; isWorking = activeOperations > 0 }
        do {
            let incoming = normalized(try await operation())
            guard epoch == BackupRuntimeState.generation, !BackupRuntimeState.isRestoring else { return false }
            guard !incoming.isEmpty else { throw RSSSourceImportError.invalidSource }
            pendingImport = .init(sources: incoming)
            errorMessage = nil
            return true
        } catch {
            present(error)
            return false
        }
    }
    private func normalized(_ incoming: [RssSource]) -> [RssSource] {
        var order: [String] = []
        var values: [String: RssSource] = [:]
        for var source in incoming {
            source.sourceUrl = source.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.sourceUrl.isEmpty else { continue }
            let name = source.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
            source.sourceName = name.isEmpty ? source.sourceUrl : name
            if values[source.sourceUrl] == nil { order.append(source.sourceUrl) }
            values[source.sourceUrl] = source
        }
        return order.compactMap { values[$0] }
    }
    private func persist(_ values: [RssSource]) async {
        guard !BackupRuntimeState.isRestoring else { return }
        do {
            try await sourceRepository.save(values)
            sources = try await sourceRepository.all()
            errorMessage = nil
        } catch { present(error) }
    }
    private func perform(isCurrent: () -> Bool = { true }, _ operation: () async throws -> Void) async {
        activeOperations += 1
        isWorking = true
        defer { activeOperations -= 1; isWorking = activeOperations > 0 }
        do { try await operation() } catch { if isCurrent() { present(error) } }
    }
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
