import Foundation
import SQLite3
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct RSSLibraryRegressionTests {
    @Test func databaseSaveFailureReportsErrorButDoesNotRollbackEarlierRuleFileWrites() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("rss.sqlite3")
        let database = try LegadoDatabase(url: databaseURL)
        let store = RSSVariableStore(directory: directory.appendingPathComponent("ruleData"))
        var source = source()
        source.ruleContent = "@js:rssArticle.title = 'unsaved'; rssArticle.putBigVariable('key', 'rule-committed'); 'new content'"
        let article = RssArticle(origin: source.sourceUrl, sort: "全部", title: "original", link: source.sourceUrl + "/article")
        try await database.putRssArticles([article])
        var handle: OpaquePointer?
        #expect(sqlite3_open(databaseURL.path, &handle) == SQLITE_OK)
        defer { if let handle { sqlite3_close(handle) } }
        #expect(sqlite3_exec(handle, "CREATE TRIGGER reject_article_save BEFORE INSERT ON rssArticles BEGIN SELECT RAISE(FAIL, 'article save failed'); END", nil, nil, nil) == SQLITE_OK)
        let model = RSSLibraryModel(database: database, service: .init(
            transport: RSSSequenceTransport(bodies: ["body"]), urlBuilder: .init(rssVariableStore: store),
            engine: .init(javaScript: .init(rssVariableStore: store)), networkPolicy: .init()
        ))

        _ = await model.readingMode(for: article, source: source)

        #expect(model.errorMessage?.contains("article save failed") == true)
        let saved = try await database.findRssArticle(origin: article.origin, link: article.link)
        #expect(saved?.title == "original")
        #expect(try store.get(origin: article.origin, link: article.link, key: "key") == "rule-committed")
    }

    @Test func failedContentScriptDoesNotPersistPartialArticleMutations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let model = RSSLibraryModel(database: database, service: .init(transport: RSSSequenceTransport(bodies: ["body"]), networkPolicy: .init()))
        var source = source()
        source.ruleContent = "@js:rssArticle.title = 'partial'; rssArticle.putVariable('token', 'partial'); throw new Error('failed content')"
        var article = RssArticle(origin: source.sourceUrl, sort: "全部", title: "original", link: source.sourceUrl + "/article")
        article.variable = #"{"token":"original"}"#
        try await database.putRssArticles([article])

        _ = await model.readingMode(for: article, source: source)

        #expect(model.errorMessage?.contains("failed content") == true)
        let saved = try await database.findRssArticle(origin: article.origin, link: article.link)
        #expect(saved?.title == "original")
        #expect(saved?.variableMap["token"] == "original")
    }

    @Test func scriptIdentityChangesDoNotMoveCachedArticlesOrOverwriteOtherEntries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let model = RSSLibraryModel(database: database, service: .init(transport: RSSSequenceTransport(bodies: ["body"]), networkPolicy: .init()))
        var source = source()
        source.ruleContent = "@js:rssArticle.origin = 'https://other.test'; rssArticle.link = '/target'; rssArticle.sort = 'other'; rssArticle.putVariable('token', 'kept'); 'fresh'"
        let article = RssArticle(origin: source.sourceUrl, sort: "全部", title: "original", link: source.sourceUrl + "/article")
        let other = RssArticle(origin: "https://other.test", sort: "other", title: "protected", link: "/target")
        try await database.putRssArticles([article, other])
        await model.toggleStar(article)

        #expect(await model.readingMode(for: article, source: source) == .html(content: "fresh", baseURL: article.link))
        let original = try await database.findRssArticle(origin: article.origin, link: article.link, sort: article.sort)
        let target = try await database.findRssArticle(origin: other.origin, link: other.link, sort: other.sort)
        #expect(original?.description == "fresh")
        #expect(original?.variableMap["token"] == "kept")
        #expect(target?.title == "protected")
        #expect(target?.description == nil)
        #expect(model.stars.count == 1)
        #expect(model.stars.first?.link == article.link)
    }

    @Test func contentRuleArticleMutationsPersistWithArticleAndFavoriteVariables() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let model = RSSLibraryModel(database: database, service: .init(transport: RSSSequenceTransport(bodies: ["body"]), networkPolicy: .init()))
        var source = source()
        source.ruleContent = "@js:rssArticle.setTitle('updated'); rssArticle.putVariable('token', 'saved'); java.get('token')"
        let article = RssArticle(origin: source.sourceUrl, sort: "全部", title: "original", link: source.sourceUrl + "/article")
        await model.toggleStar(article)

        let mode = await model.readingMode(for: article, source: source)

        #expect(mode == .html(content: "saved", baseURL: article.link))
        let saved = try await database.findRssArticle(origin: article.origin, link: article.link)
        #expect(saved?.title == "updated")
        #expect(saved?.variableMap["token"] == "saved")
        #expect(model.stars.first?.article.variableMap["token"] == "saved")
    }

    @Test func explicitContentRefreshReplacesTheExistingDescription() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let transport = RSSSequenceTransport(bodies: [#"{"content":"更新后的正文"}"#])
        let model = RSSLibraryModel(database: database, service: .init(transport: transport, networkPolicy: .init()))
        var source = source()
        source.ruleContent = "$.content"
        var article = RssArticle(origin: source.sourceUrl, sort: "全部", title: "文章", link: source.sourceUrl + "/one")
        article.description = "旧正文"
        #expect(await model.readingMode(for: article, source: source) == .html(content: "旧正文", baseURL: article.link))
        let refreshed = await model.readingMode(for: article, source: source, forceRefresh: true)
        #expect(refreshed == .html(content: "更新后的正文", baseURL: article.link))
        #expect(try await database.findRssArticle(origin: source.sourceUrl, link: article.link)?.description == "更新后的正文")
    }

    @Test func searchesDoNotMixPreviousQueriesOrTheCachedFeed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let transport = RSSSequenceTransport(bodies: [
            #"{"items":[{"title":"旧搜索","link":"/old"}]}"#,
            #"{"items":[{"title":"新搜索","link":"/new"}]}"#,
            #"{"items":[]}"#
        ])
        let model = RSSLibraryModel(database: database, service: .init(transport: transport, networkPolicy: .init()))
        let source = source()
        let cached = RssArticle(origin: source.sourceUrl, sort: "全部", title: "缓存文章", link: "/cached")
        try await database.putRssArticles([cached])
        await model.refresh(source, sortName: "搜索", key: "old")
        #expect(model.articles.map(\.title) == ["旧搜索"])
        await model.refresh(source, sortName: "搜索", key: "new")
        #expect(model.articles.map(\.title) == ["新搜索"])
        await model.refresh(source, sortName: "搜索", key: "missing")
        #expect(model.articles.isEmpty)
        #expect(try await database.loadRssArticles(origin: source.sourceUrl, sort: "全部") == [cached])
    }

    @Test func failedRefreshKeepsTheExistingPageAndNextPageCursor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let transport = RSSSequenceTransport(bodies: [
            #"{"items":[{"title":"第一页","link":"/one"}],"next":"/page2"}"#,
            nil,
            #"{"items":[{"title":"第二页","link":"/two"}]}"#
        ])
        let model = RSSLibraryModel(database: database, service: .init(transport: transport, networkPolicy: .init()))
        var source = source()
        source.ruleNextPage = "$.next"
        await model.refresh(source)
        await model.refresh(source)
        #expect(model.errorMessage != nil)
        #expect(model.articles.map(\.title) == ["第一页"])
        await model.loadMore(source)
        #expect(model.articles.map(\.title) == ["第一页", "第二页"])
        #expect(await transport.requestCount() == 3)
    }

    @Test func searchPaginationDeduplicatesResultsAndPreservesReadState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let transport = RSSSequenceTransport(bodies: [
            #"{"items":[{"title":"第一篇","link":"/one"}],"next":"/page2"}"#,
            #"{"items":[{"title":"第一篇","link":"/one"},{"title":"第二篇","link":"/two"}]}"#
        ])
        let model = RSSLibraryModel(database: database, service: .init(transport: transport, networkPolicy: .init()))
        var source = source()
        source.ruleNextPage = "$.next"
        await model.refresh(source, sortName: "搜索", key: "test")
        let article = try #require(model.articles.first)
        await model.read(article)
        await model.toggleStar(article)
        await model.loadMore(source, sortName: "搜索", key: "test")
        #expect(model.articles.map(\.title) == ["第一篇", "第二篇"])
        #expect(model.articles.first?.read == true)
        #expect(model.isStarred(article))
    }

    @Test func failedRuleEvaluationPreservesPersistedArticles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let transport = RSSSequenceTransport(bodies: [#"{"items":[{"title":"已有文章","link":"/one"}]}"#, "{}"])
        let model = RSSLibraryModel(database: database, service: .init(transport: transport, networkPolicy: .init()))
        var source = source()
        source.ruleNextPage = "PAGE"
        await model.refresh(source)
        source.ruleArticles = "@js:throw new Error('broken rule')"
        await model.refresh(source)
        #expect(model.errorMessage != nil)
        #expect(model.articles.map(\.title) == ["已有文章"])
        #expect(try await database.loadRssArticles(origin: source.sourceUrl, sort: source.sourceName).map(\.title) == ["已有文章"])
    }

    @Test func importStagesPreviewWithoutWritingAndConfirmationPreservesPersonalSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        var existing = RssSource(sourceUrl: "https://kept.test", sourceName: "我的名字")
        existing.sourceGroup = "我的分组"
        existing.enabled = false
        existing.customOrder = 4
        existing.lastUpdateTime = 100
        try await database.replaceRssSources([existing])
        let model = RSSLibraryModel(database: database)
        await model.load()
        let document = """
        [{"sourceUrl":"https://kept.test","sourceName":"远端名字","sourceGroup":"远端分组","enabled":true,"lastUpdateTime":200,"ruleArticles":"$.items"},
         {"sourceUrl":"https://new.test","sourceName":"新订阅","lastUpdateTime":50}]
        """

        #expect(await model.importText(document))

        let preview = try #require(model.pendingImport)
        #expect(preview.sources.map(\.sourceUrl) == ["https://kept.test", "https://new.test"])
        #expect(RSSSourceImporter().defaultSelection(incoming: preview.sources, existing: model.sources) == [true, true])
        let untouched = try await database.loadRssSources()
        #expect(untouched.count == 1)
        #expect(untouched.first?.sourceName == "我的名字")
        #expect(untouched.first?.ruleArticles == nil)

        #expect(await model.confirmImport(selectedURLs: Set(preview.sources.map(\.sourceUrl)), options: .init()))

        #expect(model.pendingImport == nil)
        let reloaded = try await database.loadRssSources()
        #expect(reloaded.map(\.sourceUrl) == ["https://kept.test", "https://new.test"])
        #expect(reloaded[0].sourceName == "我的名字")
        #expect(reloaded[0].sourceGroup == "我的分组")
        #expect(reloaded[0].enabled == false)
        #expect(reloaded[0].customOrder == 4)
        #expect(reloaded[0].ruleArticles == "$.items")
        #expect(reloaded[1].sourceName == "新订阅")
        #expect(reloaded[1].customOrder == 5)
    }

    @Test func staleSubscriptionIsNotSelectedByDefaultAndCancelKeepsPersistedData() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        var existing = RssSource(sourceUrl: "https://stale.test", sourceName: "本地名称")
        existing.sourceGroup = "本地分组"
        existing.lastUpdateTime = 200
        try await database.replaceRssSources([existing])
        let model = RSSLibraryModel(database: database)
        await model.load()

        #expect(await model.importText(#"[{"sourceUrl":"https://stale.test","sourceName":"远端名称","lastUpdateTime":100}]"#))

        let preview = try #require(model.pendingImport)
        #expect(RSSSourceImporter().defaultSelection(incoming: preview.sources, existing: model.sources) == [false])
        model.pendingImport = nil
        let reloaded = try await database.loadRssSources()
        #expect(reloaded.count == 1)
        #expect(reloaded.first?.sourceName == "本地名称")
        #expect(reloaded.first?.sourceGroup == "本地分组")
    }

    @Test func invalidSubscriptionDocumentsDoNotStageOrWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let model = RSSLibraryModel(database: database)
        await model.load()

        #expect(await model.importText("[]") == false)
        #expect(model.pendingImport == nil)
        #expect(model.errorMessage?.contains("订阅源") == true)
        #expect(await model.importText(#"[{"sourceUrl":"https://valid.test","sourceName":"有效"},{"sourceName":"损坏"}]"#) == false)
        #expect(model.pendingImport == nil)
        #expect(await model.importText(#"{"sourceUrl":"   ","sourceName":"空地址"}"#) == false)
        #expect(model.pendingImport == nil)
        #expect(try await database.loadRssSources().isEmpty)
    }

    @Test func subscriptionDeepLinksResolveThroughTheSharedParser() async throws {
        let encoded = "yuedu://rsssource/importonline?src=https%3A%2F%2Fexample.test%2Fsub.json%23requestWithoutUA"
        let input = try RuleImportInput.parse(encoded, kind: "rssSource")
        guard case .remote(let url, let withoutUserAgent) = input else {
            Issue.record("深链应解析为远程订阅地址")
            return
        }
        #expect(url.absoluteString == "https://example.test/sub.json")
        #expect(withoutUserAgent)
        #expect(input.request()?.value(forHTTPHeaderField: "User-Agent") == "null")
        #expect(try RuleImportInput.parse("legado://import/rssSource?src=https%3A%2F%2Fexample.test%2Fsub.json", kind: "rssSource")
            == .remote(URL(string: "https://example.test/sub.json")!, withoutUserAgent: false))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        let model = RSSLibraryModel(database: database)
        await model.load()

        #expect(await model.importText("legado://import/bookSource?src=https%3A%2F%2Fexample.test%2Fbook.json") == false)
        #expect(model.pendingImport == nil)
        #expect(try await database.loadRssSources().isEmpty)
    }

    @Test func confirmationOptionsCanKeepOnlyOrderAndApplyGroupOverrides() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        var existing = RssSource(sourceUrl: "https://options.test", sourceName: "旧名")
        existing.sourceGroup = "旧分组"
        existing.enabled = false
        existing.customOrder = 2
        existing.lastUpdateTime = 10
        try await database.replaceRssSources([existing])
        let model = RSSLibraryModel(database: database)
        await model.load()
        #expect(await model.importText(#"[{"sourceUrl":"https://options.test","sourceName":"新名","sourceGroup":"新分组","enabled":true,"lastUpdateTime":20}]"#))

        let options = RSSSourceImportOptions(keepName: false, keepGroup: false, keepEnabled: false, group: "追加", appendGroup: true)
        #expect(await model.confirmImport(selectedURLs: ["https://options.test"], options: options))

        let reloaded = try await database.loadRssSources()
        #expect(reloaded.count == 1)
        #expect(reloaded[0].sourceName == "新名")
        #expect(Set(reloaded[0].groups) == ["新分组", "追加"])
        #expect(reloaded[0].enabled == true)
        #expect(reloaded[0].customOrder == 2)
    }

    @Test func batchManagementAPIsPersistOrderEnabledGroupAndRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rss.sqlite3"))
        var sources = (0..<3).map { index -> RssSource in
            var source = RssSource(sourceUrl: "https://batch\(index).test", sourceName: "批量\(index)")
            source.customOrder = index
            source.sourceGroup = "原分组"
            return source
        }
        try await database.replaceRssSources(sources)
        let model = RSSLibraryModel(database: database)
        await model.load()

        await model.moveToTop(model.sources[2])
        #expect(model.sources.map(\.sourceUrl) == ["https://batch2.test", "https://batch0.test", "https://batch1.test"])
        #expect(model.sources.map(\.customOrder) == [0, 1, 2])

        await model.setEnabled(false, sources: Array(model.sources.prefix(2)))
        #expect(model.sources.map(\.enabled) == [false, false, true])

        await model.setGroup("批量分组", sources: Array(model.sources.prefix(2)), append: true)
        #expect(Set(model.sources[0].groups) == ["原分组", "批量分组"])
        #expect(model.sources[2].groups == ["原分组"])

        await model.setGroup("唯一分组", sources: [model.sources[2]], append: false)
        #expect(model.sources[2].groups == ["唯一分组"])

        await model.remove(sources: Array(model.sources.prefix(2)))
        #expect(model.sources.map(\.sourceUrl) == ["https://batch1.test"])
        #expect(model.sources[0].customOrder == 0)

        sources = try await database.loadRssSources()
        #expect(sources.map(\.sourceUrl) == ["https://batch1.test"])
        #expect(sources[0].enabled == true)
        #expect(sources[0].groups == ["唯一分组"])
    }

    private func source() -> RssSource {
        var source = RssSource(sourceUrl: "https://rss-model.test", sourceName: "全部")
        source.ruleArticles = "$.items"
        source.ruleTitle = "$.title"
        source.ruleLink = "$.link"
        return source
    }
}

private actor RSSSequenceTransport: HTTPTransport {
    private var bodies: [String?]
    private var count = 0
    init(bodies: [String?]) { self.bodies = bodies }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        count += 1
        guard !bodies.isEmpty, let body = bodies.removeFirst() else { throw URLError(.networkConnectionLost) }
        return .init(data: Data(body.utf8), statusCode: 200, headers: [:], finalURL: request.url!)
    }
    func requestCount() -> Int { count }
}
