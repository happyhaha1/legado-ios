#if SWIFT_PACKAGE
import LegadoCore
#endif
import Foundation
import SwiftUI

final class SourceImportFile: @unchecked Sendable {
    let url: URL
    private let hasSecurityScope: Bool

    init(url: URL) {
        self.url = url
        hasSecurityScope = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    }

    func read() throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            result = Result {
                guard try readableURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else {
                    throw BookSourceImportError.invalidDocument("请选择书源 JSON 文件，而不是文件夹。")
                }
                return try Data(contentsOf: readableURL)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}

@MainActor
final class SourceLibraryModel: ObservableObject {
    @Published private(set) var sources: [BookSource] = [] { didSet { catalogRevision &+= 1 } }
    /// Bumped whenever `sources` changes so derived, memoized lists can refresh.
    private(set) var catalogRevision = 0
    @Published private(set) var isWorking = false
    @Published var notice: Notice?
    @Published var pendingImport: PendingImport?

    struct PendingImport: Identifiable, Sendable {
        struct Item: Identifiable, Sendable {
            let source: BookSource
            let existing: BookSource?
            var id: String { source.id }

            var state: String {
                guard let existing else { return "新增" }
                return source.lastUpdateTime > existing.lastUpdateTime ? "更新" : "已有"
            }
        }

        struct InvalidItem: Identifiable, Sendable {
            let id = UUID()
            let source: BookSource
            let issues: [BookSourceIssue]
        }

        let id = UUID()
        let items: [Item]
        let invalidItems: [InvalidItem]

        var validCount: Int { items.count }
        var invalidCount: Int { invalidItems.count }
        var totalCount: Int { validCount + invalidCount }
    }

    struct Notice: Identifiable {
        enum Kind { case success, error }

        let id = UUID()
        let kind: Kind
        let title: String
        let detail: String
    }

    private let repository: any BookSourceRepository
    private let importer = BookSourceImporter()
    private let importTransport: any HTTPTransport
    private var saveTask: Task<Result<Void, Error>, Never>?
    private var saveGeneration = 0
    private var loadGeneration = 0
    private var persistedSources: [BookSource] = []

    var groups: [String] {
        Array(Set(sources.flatMap(\.groups))).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    init(repository: any BookSourceRepository, importTransport: any HTTPTransport = URLSessionHTTPTransport.shared) {
        self.repository = repository
        self.importTransport = importTransport
    }

    static func live() -> SourceLibraryModel {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        let legacy = base.appendingPathComponent("book-sources.json")
        guard let database = try? LegadoDatabase(url: base.appendingPathComponent("legado.sqlite3")) else {
            return SourceLibraryModel(repository: FileBookSourceRepository(fileURL: legacy))
        }
        return SourceLibraryModel(repository: SQLiteBookSourceRepository(database: database, legacyFileURL: legacy))
    }

    static func demo(sources: [BookSource]) -> SourceLibraryModel {
        SourceLibraryModel(repository: InMemoryBookSourceRepository(sources: sources))
    }

    func load() async {
        guard sources.isEmpty, !BackupRuntimeState.isRestoring else { return }
        let generation = loadGeneration
        isWorking = true
        defer { isWorking = false }
        do {
            let loaded = try await repository.load()
            guard generation == loadGeneration else { return }
            sources = loaded
            persistedSources = loaded
        } catch {
            guard generation == loadGeneration else { return }
            present(error, title: "无法读取书源")
        }
    }

    /// Settles queued writes and invalidates in-flight loads and network imports
    /// before the backup service replaces the database and JSON files.
    func prepareForRestore() async {
        loadGeneration &+= 1
        // A settled save must not roll the visible rows back over restored data
        // if it fails after the flag is set.
        saveGeneration &+= 1
        pendingImport = nil
        if let saveTask { _ = await saveTask.value }
        saveTask = nil
        isWorking = false
    }

    /// Force-reloads every persisted row after a restore, ignoring the
    /// "already loaded" guard so rows the backup removed disappear.
    func reloadAfterRestore() async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isWorking = true
        defer { isWorking = false }
        do {
            let loaded = try await repository.load()
            guard generation == loadGeneration else { return }
            sources = loaded
            persistedSources = loaded
            pendingImport = nil
            notice = nil
        } catch {
            guard generation == loadGeneration else { return }
            sources = []
            persistedSources = []
            present(error, title: "无法读取书源")
        }
    }

    func importFiles(_ urls: [URL]) async {
        let generation = loadGeneration
        isWorking = true
        defer { isWorking = false }
        var combined = sources
        var inserted = 0
        var replaced = 0
        var warnings = 0
        do {
            for url in urls {
                let granted = url.startAccessingSecurityScopedResource()
                defer { if granted { url.stopAccessingSecurityScopedResource() } }
                let result = try await Task.detached(priority: .userInitiated) { [importer, existing = combined] in
                    try importer.prepare(data: Data(contentsOf: url), existing: existing, duplicatePolicy: .replace)
                }.value
                combined = result.sources
                inserted += result.inserted
                replaced += result.replaced
                warnings += result.warnings.count
            }
            guard generation == loadGeneration, !BackupRuntimeState.isRestoring else { return }
            try await saveSources(combined)
            guard generation == loadGeneration else { return }
            notice = .init(
                kind: .success,
                title: "书源导入完成",
                detail: "新增 \(inserted) 个，覆盖 \(replaced) 个，警告 \(warnings) 条"
            )
        } catch {
            present(error, title: "书源导入失败")
        }
    }

    func importText(_ text: String) async { await importRemoteURL(text) }

    func importRemoteURL(_ value: String) async {
        let generation = loadGeneration
        isWorking = true
        defer { isWorking = false }
        do {
            var budget = 100
            let batch = try await resolveImport(value, depth: 0, visited: [], budget: &budget)
            guard batch.invalidItems.isEmpty else {
                throw BookSourceImportError.invalidSources(batch.invalidItems.flatMap(\.issues))
            }
            guard generation == loadGeneration, !BackupRuntimeState.isRestoring else { return }
            try await applyImport(
                JSONEncoder().encode(batch.sources),
                successTitle: "书源导入完成",
                generation: generation
            )
        } catch {
            present(error, title: "书源导入失败")
        }
    }

    func remove(at offsets: IndexSet) async {
        var updated = sources
        updated.remove(atOffsets: offsets)
        await persist(updated, successTitle: "已删除书源")
    }

    func remove(sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty else { return }
        await persist(sources.filter { !sourceIDs.contains($0.id) }, successTitle: "已删除 \(sourceIDs.count) 个书源")
    }

    func setEnabled(_ enabled: Bool, for sourceID: String) async {
        var updated = sources
        guard let index = updated.firstIndex(where: { $0.id == sourceID }) else { return }
        updated[index].enabled = enabled
        await persist(updated, successTitle: nil)
    }

    func applySilentSubscription(_ data: Data) async throws {
        let epoch = BackupRuntimeState.generation
        let incoming = try await Task.detached(priority: .userInitiated) { [importer] in
            try importer.decode(data)
        }.value
        guard epoch == BackupRuntimeState.generation, !BackupRuntimeState.isRestoring else {
            throw BackupRestoreInProgressError()
        }
        var updated = sources
        for var source in incoming {
            if let index = updated.firstIndex(where: { $0.bookSourceUrl == source.bookSourceUrl }) {
                guard updated[index].lastUpdateTime < source.lastUpdateTime else { continue }
                source.bookSourceGroup = updated[index].bookSourceGroup
                updated[index] = source
            } else { updated.append(source) }
        }
        try await saveSources(updated)
    }

    func previewFiles(_ urls: [URL]) async {
        await previewPickedFiles(urls.map { SourceImportFile(url: $0) })
    }

    func previewPickedFiles(_ files: [SourceImportFile]) async {
        let generation = loadGeneration
        isWorking = true
        defer { isWorking = false }
        do {
            var incoming: [String: BookSource] = [:]
            var invalidItems: [PendingImport.InvalidItem] = []
            for file in files {
                let data = try await Task.detached(priority: .userInitiated) { [importer] in
                    try importer.normalizedData(file.read())
                }.value
                var budget = 100
                let batch = try await resolveImport(String(decoding: data, as: UTF8.self), depth: 0, visited: [], budget: &budget)
                invalidItems.append(contentsOf: batch.invalidItems)
                for source in batch.sources {
                    incoming[source.id] = source
                }
            }
            stage(Array(incoming.values), invalidItems: invalidItems, generation: generation)
        } catch {
            present(error, title: "书源导入失败")
        }
    }

    func previewText(_ text: String) async { await previewInput(text) }

    func previewRemoteURL(_ value: String) async { await previewInput(value) }

    func previewInput(_ value: String) async {
        let generation = loadGeneration
        isWorking = true
        defer { isWorking = false }
        do {
            var budget = 100
            let batch = try await resolveImport(value, depth: 0, visited: [], budget: &budget)
            stage(batch.sources, invalidItems: batch.invalidItems, generation: generation)
        } catch {
            present(error, title: "书源导入失败")
        }
    }

    private nonisolated func resolveImport(_ value: String, depth: Int, visited: Set<String>, budget: inout Int) async throws -> (
        sources: [BookSource], invalidItems: [PendingImport.InvalidItem]
    ) {
        guard depth < 8 else { throw BookSourceImportError.invalidDocument("订阅清单嵌套过深") }
        let input = try RuleImportInput.parse(value)
        let data: Data
        var visited = visited
        switch input {
        case .json(let json): data = Data(json.utf8)
        case .remote(let url, _):
            guard budget > 0 else { throw BookSourceImportError.invalidDocument("订阅清单的总链接数超过 100") }
            budget -= 1
            guard visited.insert(url.absoluteString).inserted else {
                throw BookSourceImportError.invalidDocument("订阅清单出现循环链接")
            }
            let response = try await importTransport.data(for: input.request()!)
            guard (200...299).contains(response.statusCode) else {
                throw BookSourceImportError.invalidDocument("服务器返回 HTTP \(response.statusCode)")
            }
            data = response.data
        }
        let normalized = try importer.normalizedData(data)
        let document = try JSONValue.decode(data: normalized)
        if case .array(let urls) = document["sourceUrls"] {
            guard !urls.isEmpty, urls.count <= 100 else { throw BookSourceImportError.invalidDocument("订阅清单需包含 1–100 个链接") }
            var sources: [BookSource] = []
            var invalid: [PendingImport.InvalidItem] = []
            for item in urls {
                guard case .string(let url) = item else { throw BookSourceImportError.invalidDocument("sourceUrls 必须是链接数组") }
                let batch = try await resolveImport(url, depth: depth + 1, visited: visited, budget: &budget)
                sources += batch.sources
                invalid += batch.invalidItems
            }
            return (sources, invalid)
        }
        try validateBookSourceDocumentKind(document)
        return try validatedSources(from: normalized)
    }

    /// An automatic link may point to RSS, purification rules, or other Legado
    /// exports. Inspect every entry so a mixed collection is not partially
    /// misrepresented as broken book sources in the import review.
    private nonisolated func validateBookSourceDocumentKind(_ document: JSONValue) throws {
        let entries: [JSONValue]
        if case .array(let values) = document { entries = values }
        else { entries = [document] }
        var kinds: Set<String> = []
        for entry in entries {
            guard case .object = entry else { continue }
            if entry["bookSourceUrl"] != nil || entry["bookSourceName"] != nil { kinds.insert("书源") }
            else if entry["sourceUrl"] != nil { kinds.insert("RSS 订阅") }
            else if entry["pattern"] != nil { kinds.insert("净化规则") }
            else if entry["themeName"] != nil { kinds.insert("阅读主题") }
            else if entry["showRule"] != nil { kinds.insert("字典规则") }
            else if entry["name"] != nil, entry["rule"] != nil { kinds.insert("TXT 目录规则") }
            else if entry["name"] != nil, entry["url"] != nil { kinds.insert("朗读引擎") }
        }
        if kinds.count > 1 {
            throw BookSourceImportError.invalidDocument("导入内容混合了 \(kinds.sorted().joined(separator: "、"))，请分别从对应入口导入。")
        }
        if let kind = kinds.first, kind != "书源" {
            throw BookSourceImportError.invalidDocument("检测到\(kind)，当前入口仅支持书源，请从对应的规则管理入口导入。")
        }
    }

    func cancelPendingImport() { pendingImport = nil }

    func commitPendingImport(
        selectedIDs: Set<String>,
        keepOriginalName: Bool,
        keepOriginalGroup: Bool,
        keepOriginalEnabled: Bool,
        customGroup: String?,
        addCustomGroup: Bool
    ) async {
        guard let pendingImport else { return }
        var updated = sources
        var inserted = 0
        var replaced = 0
        for item in pendingImport.items where selectedIDs.contains(item.id) {
            var source = item.source
            if let existing = item.existing {
                if keepOriginalName { source.bookSourceName = existing.bookSourceName }
                if keepOriginalGroup { source.bookSourceGroup = existing.bookSourceGroup }
                if keepOriginalEnabled {
                    source.enabled = existing.enabled
                    source.enabledExplore = existing.enabledExplore
                }
                source.customOrder = existing.customOrder
            }
            if let customGroup, !BookSource.parseGroups(customGroup).isEmpty {
                if addCustomGroup { source.addGroups(customGroup) }
                else { source.bookSourceGroup = BookSource.joinGroups(BookSource.parseGroups(customGroup)) }
            }
            if let index = updated.firstIndex(where: { $0.id == source.id }) {
                updated[index] = source
                replaced += 1
            } else {
                updated.append(source)
                inserted += 1
            }
        }
        do {
            try await saveSources(updated)
            self.pendingImport = nil
            notice = .init(
                kind: .success,
                title: "书源导入完成",
                detail: "新增 \(inserted) 个，更新 \(replaced) 个"
            )
        } catch {
            present(error, title: "保存失败")
            return
        }
    }

    func setExploreEnabled(_ enabled: Bool, for sourceID: String) async {
        var updated = sources
        guard let index = updated.firstIndex(where: { $0.id == sourceID }) else { return }
        updated[index].enabledExplore = enabled
        await persist(updated, successTitle: nil)
    }

    func saveSource(_ source: BookSource, replacing oldSourceID: String? = nil) async -> Bool {
        let errors = BookSourceValidator.validate(source).filter { $0.severity == .error }
        guard errors.isEmpty else {
            notice = .init(kind: .error, title: "书源无效", detail: errors.map(\.message).joined(separator: "；"))
            return false
        }
        let oldSourceID = oldSourceID ?? source.id
        var updated = sources
        if updated.contains(where: { $0.id == oldSourceID }) {
            if source.id != oldSourceID, updated.contains(where: { $0.id == source.id }) {
                notice = .init(kind: .error, title: "地址冲突", detail: "该地址已有书源，请使用导入预览选择更新。")
                return false
            }
            guard let replacement = updated.firstIndex(where: { $0.id == oldSourceID }) else { return false }
            updated[replacement] = source
        } else if let index = updated.firstIndex(where: { $0.id == source.id }) {
            updated[index] = source
        } else {
            updated.append(source)
        }
        return await persist(updated, successTitle: "书源已保存")
    }

    func setEnabled(_ enabled: Bool, for sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty else { return }
        var updated = sources
        for index in updated.indices where sourceIDs.contains(updated[index].id) {
            updated[index].enabled = enabled
        }
        await persist(updated, successTitle: enabled ? "已批量启用" : "已批量停用")
    }

    func addGroup(_ group: String, to sourceIDs: Set<String>) async {
        let values = BookSource.parseGroups(group)
        guard !values.isEmpty, !sourceIDs.isEmpty else { return }
        var updated = sources
        for index in updated.indices where sourceIDs.contains(updated[index].id) {
            updated[index].addGroups(values.joined(separator: ","))
        }
        await persist(updated, successTitle: "已加入分组 \(values.joined(separator: "、"))")
    }

    func removeGroup(_ group: String, from sourceIDs: Set<String>) async {
        guard !sourceIDs.isEmpty else { return }
        var updated = sources
        for index in updated.indices where sourceIDs.contains(updated[index].id) {
            updated[index].removeGroups(group)
        }
        await persist(updated, successTitle: "已移出分组")
    }

    func renameGroup(_ oldValue: String, to newValue: String) async {
        guard !BookSource.parseGroups(newValue).isEmpty else { return }
        var updated = sources
        for index in updated.indices where updated[index].hasGroup(oldValue) {
            updated[index].replaceGroup(oldValue, with: newValue)
        }
        await persist(updated, successTitle: "分组已重命名")
    }

    func deleteGroup(_ group: String) async {
        var updated = sources
        for index in updated.indices where updated[index].hasGroup(group) {
            updated[index].removeGroups(group)
        }
        await persist(updated, successTitle: "已删除分组 \(group)")
    }

    func handleDeepLink(_ url: URL) async {
        if url.isFileURL {
            await previewFiles([url])
            return
        }
        await previewInput(url.absoluteString)
    }

    @discardableResult
    private func persist(_ updated: [BookSource], successTitle: String?) async -> Bool {
        do {
            try await saveSources(updated)
            if let successTitle {
                notice = .init(kind: .success, title: successTitle, detail: "")
            }
            return true
        } catch {
            present(error, title: "保存失败")
            return false
        }
    }

    private func applyImport(_ data: Data, successTitle: String, generation: Int) async throws {
        let result = try await Task.detached(priority: .userInitiated) { [importer, existing = sources] in
            try importer.prepare(data: data, existing: existing, duplicatePolicy: .replace)
        }.value
        guard generation == loadGeneration, !BackupRuntimeState.isRestoring else { return }
        try await saveSources(result.sources)
        guard generation == loadGeneration else { return }
        notice = .init(
            kind: .success,
            title: successTitle,
            detail: "新增 \(result.inserted) 个，覆盖 \(result.replaced) 个，警告 \(result.warnings.count) 条"
        )
    }

    private func saveSources(_ updated: [BookSource]) async throws {
        guard !BackupRuntimeState.isRestoring else { throw BackupRestoreInProgressError() }
        sources = updated
        saveGeneration &+= 1
        let generation = saveGeneration
        let previousSave = saveTask
        let task = Task { @MainActor [weak self, repository] () -> Result<Void, Error> in
            _ = await previousSave?.value
            do {
                try await repository.save(updated)
                self?.persistedSources = updated
                return .success(())
            } catch {
                if let self, saveGeneration == generation { sources = persistedSources }
                return .failure(error)
            }
        }
        saveTask = task
        let result = await task.value
        if saveGeneration == generation { saveTask = nil }
        try result.get()
    }

    private nonisolated func validatedSources(from data: Data) throws -> (
        sources: [BookSource],
        invalidItems: [PendingImport.InvalidItem]
    ) {
        let result = try importer.inspect(data)
        return (result.sources, result.rejected.map { .init(source: $0.source, issues: $0.issues) })
    }

    private func stage(
        _ incoming: [BookSource],
        invalidItems: [PendingImport.InvalidItem] = [],
        generation: Int
    ) {
        guard generation == loadGeneration, !BackupRuntimeState.isRestoring else { return }
        let existingByID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let unique = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        pendingImport = .init(items: Array(unique.values)
            .sorted { $0.bookSourceName.localizedStandardCompare($1.bookSourceName) == .orderedAscending }
            .map { .init(source: $0, existing: existingByID[$0.id]) },
            invalidItems: invalidItems)
    }

    /// Restore rejections are not user-visible failures: the backup screen owns
    /// the UI while the stores are replaced.
    private func present(_ error: Error, title: String) {
        guard !(error is BackupRestoreInProgressError) else { return }
        notice = .init(kind: .error, title: title, detail: error.localizedDescription)
    }
}

/// Manages large-scale batch source checks off the SwiftUI view body with
/// bounded concurrency, safe deduplication, and throttled UI snapshots.
@MainActor
final class SourceBatchTestModel: ObservableObject {
    enum Status: Equatable, Sendable {
        case waiting
        case testing
        case passed(Int)
        case failed(String)
        case skipped(String)
    }

    struct Snapshot: Equatable, Sendable {
        var statuses: [String: Status] = [:]
        var completedCount = 0
        var totalCount = 0
        var failedCount = 0
        var skippedCount = 0
        var isTesting = false
        var selectedFailedIDs = Set<String>()
    }

    static let defaultPublishInterval: TimeInterval = 0.2
    static let maximumBatchConcurrency = 8
    static let maximumBatchComplexConcurrency = 1
    static let maximumBatchItemsPerSource = 20
    static let maximumBatchResponseBytes = 4 * 1_024 * 1_024

    @Published private(set) var snapshot = Snapshot()

    var statuses: [String: Status] { snapshot.statuses }
    var completedCount: Int { snapshot.completedCount }
    var totalCount: Int { snapshot.totalCount }
    var failedCount: Int { snapshot.failedCount }
    var skippedCount: Int { snapshot.skippedCount }
    var isTesting: Bool { snapshot.isTesting }
    var selectedFailedIDs: Set<String> { snapshot.selectedFailedIDs }

    private let service: BookSearchService
    private let publishInterval: TimeInterval
    private let configuredConcurrencyOverride: Int?
    private var task: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var working = Snapshot()
    private var hasUnpublishedChanges = false
    private var lastPublishedAt: TimeInterval = 0
    private var runGeneration = 0

    init(
        service: BookSearchService = .init(),
        publishInterval: TimeInterval = defaultPublishInterval,
        maximumConcurrentSources: Int? = nil
    ) {
        self.service = service
        self.publishInterval = max(publishInterval, 0)
        self.configuredConcurrencyOverride = maximumConcurrentSources
    }

    deinit {
        task?.cancel()
        flushTask?.cancel()
    }

    func start(sources: [BookSource], keyword: String) {
        stop()
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !sources.isEmpty else { return }

        var seen = Set<String>()
        var uniqueSources: [BookSource] = []
        uniqueSources.reserveCapacity(sources.count)
        for source in sources where seen.insert(source.id).inserted {
            uniqueSources.append(source)
        }

        var initialStatuses: [String: Status] = [:]
        initialStatuses.reserveCapacity(uniqueSources.count)
        var testable: [BookSource] = []
        testable.reserveCapacity(uniqueSources.count)
        var skipped = 0
        for source in uniqueSources {
            if source.searchUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                initialStatuses[source.id] = .waiting
                testable.append(source)
            } else {
                initialStatuses[source.id] = .skipped("无搜索规则")
                skipped += 1
            }
        }

        runGeneration &+= 1
        let generation = runGeneration
        working = Snapshot(
            statuses: initialStatuses,
            completedCount: 0,
            totalCount: testable.count,
            failedCount: 0,
            skippedCount: skipped,
            isTesting: !testable.isEmpty,
            selectedFailedIDs: []
        )
        publishNow()

        guard !testable.isEmpty else { return }

        let requestedConcurrency = max(
            configuredConcurrencyOverride ?? ApplicationSettingsStore.shared.settings.concurrentSources,
            1
        )
        let batchConcurrency = min(requestedConcurrency, Self.maximumBatchConcurrency)

        task = Task { [service] in
            for await outcome in service.searchOutcomes(
                keyword: keyword,
                sources: testable,
                maximumConcurrentSources: batchConcurrency,
                includeDisabled: true,
                maximumConcurrentComplexSources: Self.maximumBatchComplexConcurrency,
                maximumItemsPerSource: Self.maximumBatchItemsPerSource,
                maximumResponseBytes: Self.maximumBatchResponseBytes,
                recordHistory: false,
                onSourceStarted: { [weak self] sourceID in
                    Task { @MainActor [weak self] in
                        self?.markStarted(sourceID, generation: generation)
                    }
                }
            ) {
                guard !Task.isCancelled, generation == runGeneration else { return }
                working.completedCount += 1
                if outcome.books.isEmpty {
                    let message = outcome.diagnostics.first(where: { $0.severity == .error })?.message
                        ?? "没有搜索到结果"
                    working.statuses[outcome.sourceID] = .failed(message)
                    working.failedCount += 1
                    working.selectedFailedIDs.insert(outcome.sourceID)
                } else {
                    working.statuses[outcome.sourceID] = .passed(outcome.books.count)
                }
                scheduleThrottledPublish(generation: generation)
            }
            guard !Task.isCancelled, generation == runGeneration else { return }
            working.isTesting = false
            task = nil
            flushTask?.cancel()
            flushTask = nil
            publishNow()
        }
    }

    func stop() {
        runGeneration &+= 1
        task?.cancel()
        task = nil
        flushTask?.cancel()
        flushTask = nil
        var changed = working.isTesting
        working.isTesting = false
        for (id, status) in working.statuses where status == .testing {
            working.statuses[id] = .waiting
            changed = true
        }
        if changed || hasUnpublishedChanges {
            publishNow()
        }
    }

    func toggleSelection(_ sourceID: String) {
        if !working.selectedFailedIDs.insert(sourceID).inserted {
            working.selectedFailedIDs.remove(sourceID)
        }
        publishNow()
    }

    func clearSelectedFailedIDs() {
        guard !working.selectedFailedIDs.isEmpty else { return }
        working.selectedFailedIDs.removeAll()
        publishNow()
    }

    func waitUntilFinished() async {
        await task?.value
    }

    private func markStarted(_ sourceID: String, generation: Int) {
        guard generation == runGeneration,
              working.isTesting,
              working.statuses[sourceID] == .waiting else { return }
        working.statuses[sourceID] = .testing
        scheduleThrottledPublish(generation: generation)
    }

    private func scheduleThrottledPublish(generation: Int) {
        hasUnpublishedChanges = true
        let now = ProcessInfo.processInfo.systemUptime
        if publishInterval <= 0 || now - lastPublishedAt >= publishInterval {
            flushTask?.cancel()
            flushTask = nil
            publishNow()
            return
        }
        guard flushTask == nil else { return }
        let remaining = max(publishInterval - (now - lastPublishedAt), 0.01)
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            guard !Task.isCancelled, let self, self.runGeneration == generation else { return }
            self.flushTask = nil
            if self.hasUnpublishedChanges {
                self.publishNow()
            }
        }
    }

    private func publishNow() {
        hasUnpublishedChanges = false
        lastPublishedAt = ProcessInfo.processInfo.systemUptime
        if snapshot != working {
            snapshot = working
        }
    }
}
