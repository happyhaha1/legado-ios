import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct RuleSubscriptionRegressionTests {
    @Test func deletingSubscriptionsDuringAutomaticUpdateDoesNotCrashOrImportRemovedRules() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rules.sqlite3"))
        let repository = SQLiteConfigurationRepository(database: database)
        var first = RuleSub(id: 1, name: "订阅一", url: "https://subscriptions.test/one")
        first.autoUpdate = true
        first.silentUpdate = true
        first.update = 0
        var second = first
        second.id = 2
        second.url = "https://subscriptions.test/two"
        second.customOrder = 1
        try await repository.saveRuleSubs([first, second])
        let transport = PausedSubscriptionTransport()
        let model = RuleSubscriptionModel(repository: repository, transport: transport)
        let sources = SourceLibraryModel.demo(sources: [])
        let rss = RSSLibraryModel(database: database)
        let rules = ReplaceRuleLibraryModel.demo()
        await model.load()
        let update = Task { await model.checkAutomaticUpdates(bookSources: sources, rssSources: rss, replaceRules: rules) }
        try await transport.waitUntilPaused()
        await model.remove(at: IndexSet(integersIn: 0..<2))
        await transport.resume()
        await update.value
        #expect(model.values.isEmpty)
        #expect(sources.sources.isEmpty)
        #expect(model.pendingIDs.isEmpty)
        #expect(await transport.requestCount() == 1)
    }

    @Test func rssSubscriptionDetectsUpdatesAndKeepsSilentConfiguration() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rules.sqlite3"))
        let repository = SQLiteConfigurationRepository(database: database)
        var subscription = RuleSub(id: 3, name: "RSS订阅", url: "https://subscriptions.test/rss.json")
        subscription.type = 1
        subscription.autoUpdate = true
        subscription.silentUpdate = false
        subscription.updateInterval = 1
        subscription.update = 0
        try await repository.saveRuleSubs([subscription])
        let transport = StubSubscriptionTransport(["https://subscriptions.test/rss.json": Data(#"[{"sourceUrl":"https://rss.test/new","sourceName":"新订阅"}]"#.utf8)])
        let model = RuleSubscriptionModel(repository: repository, transport: transport)
        let sources = SourceLibraryModel.demo(sources: [])
        let rss = RSSLibraryModel(database: database)
        let rules = ReplaceRuleLibraryModel.demo()
        await model.load()
        await model.checkAutomaticUpdates(bookSources: sources, rssSources: rss, replaceRules: rules)
        #expect(model.pendingIDs == [3])
        #expect(model.errorMessage == nil)
        #expect(sources.sources.isEmpty)
        #expect(model.values.count == 1)
        #expect(model.values.first?.autoUpdate == true)
        #expect(model.values.first?.silentUpdate == false)
        #expect(model.values.first?.update != 0)
    }

    @Test func automaticSubscriptionAppliesDetectedRSSSource() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rules.sqlite3"))
        let repository = SQLiteConfigurationRepository(database: database)
        var subscription = RuleSub(id: 4, name: "自动订阅", url: "https://subscriptions.test/auto.json")
        subscription.type = 3
        subscription.autoUpdate = true
        subscription.silentUpdate = true
        subscription.updateInterval = 1
        subscription.update = 0
        try await repository.saveRuleSubs([subscription])
        let transport = StubSubscriptionTransport(["https://subscriptions.test/auto.json": Data(#"[{"sourceUrl":"https://rss.test/auto","sourceName":"自动订阅源"}]"#.utf8)])
        let model = RuleSubscriptionModel(repository: repository, transport: transport)
        let sources = SourceLibraryModel.demo(sources: [])
        let rss = RSSLibraryModel(database: database)
        let rules = ReplaceRuleLibraryModel.demo()
        await model.load()
        await model.checkAutomaticUpdates(bookSources: sources, rssSources: rss, replaceRules: rules)
        #expect(model.errorMessage == nil)
        #expect(sources.sources.isEmpty)
        #expect(rss.sources.map(\.sourceUrl) == ["https://rss.test/auto"])
    }

    @Test func automaticSubscriptionAppliesDetectedReplaceRule() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rules.sqlite3"))
        let repository = SQLiteConfigurationRepository(database: database)
        var subscription = RuleSub(id: 5, name: "净化订阅", url: "https://subscriptions.test/replace.json")
        subscription.type = 3
        subscription.autoUpdate = true
        subscription.silentUpdate = true
        subscription.updateInterval = 1
        subscription.update = 0
        try await repository.saveRuleSubs([subscription])
        let transport = StubSubscriptionTransport(["https://subscriptions.test/replace.json": Data(#"[{"id":7,"name":"替换","pattern":"广告","replacement":""}]"#.utf8)])
        let model = RuleSubscriptionModel(repository: repository, transport: transport)
        let sources = SourceLibraryModel.demo(sources: [])
        let rss = RSSLibraryModel(database: database)
        let rules = ReplaceRuleLibraryModel.demo()
        await model.load()
        await model.checkAutomaticUpdates(bookSources: sources, rssSources: rss, replaceRules: rules)
        #expect(model.errorMessage == nil)
        #expect(sources.sources.isEmpty)
        #expect(rss.sources.isEmpty)
        #expect(rules.rules.map(\.pattern) == ["广告"])
    }

    @Test func automaticSubscriptionManifestAsksForManualImport() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try LegadoDatabase(url: directory.appendingPathComponent("rules.sqlite3"))
        let repository = SQLiteConfigurationRepository(database: database)
        var subscription = RuleSub(id: 6, name: "聚合订阅", url: "https://subscriptions.test/manifest.json")
        subscription.type = 3
        subscription.autoUpdate = true
        subscription.silentUpdate = false
        subscription.updateInterval = 1
        subscription.update = 0
        try await repository.saveRuleSubs([subscription])
        let transport = StubSubscriptionTransport(["https://subscriptions.test/manifest.json": Data(#"{"sourceUrls":["https://import.test/one"]}"#.utf8)])
        let model = RuleSubscriptionModel(repository: repository, transport: transport)
        let sources = SourceLibraryModel.demo(sources: [])
        let rss = RSSLibraryModel(database: database)
        let rules = ReplaceRuleLibraryModel.demo()
        await model.load()
        await model.checkAutomaticUpdates(bookSources: sources, rssSources: rss, replaceRules: rules)
        #expect(model.errorMessage?.contains("手动导入") == true)
        #expect(sources.sources.isEmpty)
        #expect(rss.sources.isEmpty)
    }
}

private actor PausedSubscriptionTransport: HTTPTransport {
    private var pending: CheckedContinuation<Void, Never>?
    private var count = 0
    func data(for request: URLRequest) async throws -> HTTPResponse {
        count += 1
        await withCheckedContinuation { pending = $0 }
        return .init(data: Data(#"[{"bookSourceUrl":"https://new.test","bookSourceName":"已删除订阅的书源"}]"#.utf8), statusCode: 200, headers: [:], finalURL: request.url!)
    }
    func waitUntilPaused() async throws {
        for _ in 0..<500 {
            if pending != nil { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw URLError(.timedOut)
    }
    func resume() { pending?.resume(); pending = nil }
    func requestCount() -> Int { count }
}

private actor StubSubscriptionTransport: HTTPTransport {
    private let payloads: [String: Data]
    init(_ payloads: [String: Data]) { self.payloads = payloads }
    func data(for request: URLRequest) async throws -> HTTPResponse {
        guard let url = request.url?.absoluteString, let data = payloads[url] else { throw URLError(.badURL) }
        return .init(data: data, statusCode: 200, headers: [:], finalURL: request.url!)
    }
}
