import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

@MainActor
final class RuleSubscriptionModel: ObservableObject {
    @Published private(set) var values: [RuleSub] = []
    @Published var errorMessage: String?
    @Published private(set) var pendingIDs = Set<Int64>()
    private let repository: SQLiteConfigurationRepository?
    private let transport: any HTTPTransport
    private var isCheckingUpdates = false
    private var saveTask: Task<Bool, Never>?
    private var saveGeneration = 0
    private var persistedValues: [RuleSub] = []

    init(repository: SQLiteConfigurationRepository? = nil, transport: any HTTPTransport = URLSessionHTTPTransport.shared) {
        self.repository = repository ?? (try? LegadoDatabase(url: LegadoDatabase.defaultURL())).map { SQLiteConfigurationRepository(database: $0) }
        self.transport = transport
    }
    func load() async {
        guard !BackupRuntimeState.isRestoring else { return }
        guard let repository else { errorMessage = "无法打开规则订阅数据库"; return }
        let generation = saveGeneration
        let epoch = BackupRuntimeState.generation
        do {
            let loaded = try await repository.loadRuleSubs().sorted { $0.customOrder < $1.customOrder }
            guard generation == saveGeneration, saveTask == nil,
                  epoch == BackupRuntimeState.generation else { return }
            values = loaded
            persistedValues = loaded
        } catch {
            present(error, title: error.localizedDescription)
        }
    }

    /// Settles queued writes and cancels automatic updates before the backup
    /// service replaces the database and JSON files.
    func prepareForRestore() async {
        // A settled save must not roll the visible rows back over restored data
        // if it fails after the flag is set.
        saveGeneration &+= 1
        pendingIDs.removeAll()
        if let saveTask { _ = await saveTask.value }
        saveTask = nil
    }

    /// Force-reloads every persisted subscription after a restore so rows the
    /// backup removed disappear even though the list was already populated.
    func reloadAfterRestore() async {
        guard let repository else { errorMessage = "无法打开规则订阅数据库"; return }
        let generation = saveGeneration
        let epoch = BackupRuntimeState.generation
        do {
            let loaded = try await repository.loadRuleSubs().sorted { $0.customOrder < $1.customOrder }
            guard generation == saveGeneration,
                  epoch == BackupRuntimeState.generation else { return }
            values = loaded
            persistedValues = loaded
            pendingIDs.formIntersection(Set(loaded.map(\.id)))
            errorMessage = nil
        } catch {
            guard generation == saveGeneration,
                  epoch == BackupRuntimeState.generation else { return }
            values = []
            persistedValues = []
            pendingIDs.removeAll()
            present(error, title: error.localizedDescription)
        }
    }

    /// Restore rejections are not user-visible failures: the backup screen owns
    /// the UI while the stores are replaced.
    private func present(_ error: Error, title: String) {
        guard !(error is BackupRestoreInProgressError) else { return }
        errorMessage = title
    }
    func save(_ value: RuleSub) async -> Bool {
        guard !value.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { errorMessage = "URL不能为空"; return false }
        guard !values.contains(where: { $0.id != value.id && $0.url == value.url }) else { errorMessage = "URL已存在"; return false }
        var updated = values
        if let index = updated.firstIndex(where: { $0.id == value.id }) { updated[index] = value }
        else { var item = value; item.customOrder = (updated.map(\.customOrder).max() ?? -1) + 1; updated.append(item) }
        return await persist(updated)
    }
    func remove(at offsets: IndexSet) async { _ = await persist(values.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)) }
    func move(from offsets: IndexSet, to destination: Int) async {
        var updated = values; updated.move(fromOffsets: offsets, toOffset: destination)
        for index in updated.indices { updated[index].customOrder = index + 1 }
        _ = await persist(updated)
    }
    func checkAutomaticUpdates(bookSources: SourceLibraryModel, rssSources: RSSLibraryModel, replaceRules: ReplaceRuleLibraryModel) async {
        let epoch = BackupRuntimeState.generation
        guard !isCheckingUpdates, !BackupRuntimeState.isRestoring else { return }
        isCheckingUpdates = true
        defer { isCheckingUpdates = false }
        let now = Int64(Date().timeIntervalSince1970 * 1_000)
        let ids = values.map(\.id)
        // Network and persistence waits allow the user to edit or delete rows.
        // Resolve each ID again instead of retaining indexes across suspension.
        for id in ids {
            guard !Task.isCancelled else { return }
            guard epoch == BackupRuntimeState.generation, !BackupRuntimeState.isRestoring else { return }
            guard let index = values.firstIndex(where: { $0.id == id }),
                  values[index].autoUpdate,
                  values[index].update <= now else { continue }
            let elapsedHours = (now - max(values[index].update, 0)) / 3_600_000
            guard Int64(max(values[index].updateInterval, 0)) <= elapsedHours else { continue }
            var subscription = values[index]
            subscription.update = now
            var timestamped = values; timestamped[index] = subscription
            guard await persist(timestamped) else { continue }
            do {
                let data = try await fetch(subscription.url)
                try Task.checkCancellation()
                guard values.contains(subscription) else { continue }
                guard epoch == BackupRuntimeState.generation, !BackupRuntimeState.isRestoring else { return }
                if subscription.silentUpdate {
                    switch try resolvedType(subscription.type, data: data) {
                    case 1: try await rssSources.applySilentSubscription(data)
                    case 2: try await replaceRules.applySilentSubscription(data)
                    default: try await bookSources.applySilentSubscription(data)
                    }
                } else if try hasUpdates(data, type: subscription.type, bookSources: bookSources, rssSources: rssSources, replaceRules: replaceRules) {
                    guard epoch == BackupRuntimeState.generation else { return }
                    pendingIDs.insert(subscription.id)
                }
            } catch is CancellationError {
                return
            } catch {
                present(error, title: "\(subscription.name.isEmpty ? subscription.url : subscription.name)：\(error.localizedDescription)")
            }
        }
    }
    func clearPending(_ id: Int64) { pendingIDs.remove(id) }

    private func fetch(_ value: String) async throws -> Data {
        let withoutUA = value.hasSuffix("#requestWithoutUA")
        let raw = withoutUA ? String(value.dropLast("#requestWithoutUA".count)) : value
        guard let url = URL(string: raw) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        if withoutUA { request.setValue("", forHTTPHeaderField: "User-Agent") }
        let response = try await transport.data(for: request)
        guard (200...299).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        return response.data
    }

    private func hasUpdates(_ data: Data, type: Int, bookSources: SourceLibraryModel, rssSources: RSSLibraryModel, replaceRules: ReplaceRuleLibraryModel) throws -> Bool {
        switch try resolvedType(type, data: data) {
        case 1:
            let incoming = try RSSSourceImporter().decode(data).sources
            guard incoming.first?.sourceUrl.isEmpty == false else { throw RSSSourceImportError.invalidSource }
            return incoming.contains { value in rssSources.sources.first(where: { $0.sourceUrl == value.sourceUrl }).map { $0.lastUpdateTime < value.lastUpdateTime } ?? true }
        case 2:
            let incoming = try ReplaceRuleImporter().decode(data)
            return incoming.contains { value in
                guard let old = replaceRules.rules.first(where: { $0.id == value.id }) else { return true }
                return old.pattern != value.pattern || old.replacement != value.replacement
            }
        default:
            let incoming = try BookSourceImporter().decode(data)
            guard incoming.first?.bookSourceUrl.isEmpty == false else { throw BookSourceImportError.emptyDocument }
            return incoming.contains { value in bookSources.sources.first(where: { $0.bookSourceUrl == value.bookSourceUrl }).map { $0.lastUpdateTime < value.lastUpdateTime } ?? true }
        }
    }

    /// `type == 3` is the automatic subscription: inspect the downloaded
    /// document so RSS sources and purification rules are never treated as
    /// book sources. Aggregated manifests are left to the app import router.
    private func resolvedType(_ type: Int, data: Data) throws -> Int {
        guard type == 3 else { return type }
        if let document = try? JSONValue.decode(data: data),
           case .array(let urls)? = document["sourceUrls"], !urls.isEmpty {
            throw RuleSubscriptionError.manifestNeedsManualImport
        }
        do {
            switch try RuleImportDocumentKind.detect(data) {
            case .bookSource: return 0
            case .rssSource: return 1
            case .replaceRule: return 2
            }
        } catch {
            throw RuleSubscriptionError.undetectableAutomaticType
        }
    }
    private func persist(_ updated: [RuleSub]) async -> Bool {
        guard let repository else { errorMessage = "无法打开规则订阅数据库"; return false }
        guard !BackupRuntimeState.isRestoring else { return false }
        values = updated.sorted { $0.customOrder < $1.customOrder }
        saveGeneration &+= 1
        let generation = saveGeneration
        let previous = saveTask
        let save = Task { @MainActor [weak self, repository] in
            _ = await previous?.value
            do {
                try await repository.saveRuleSubs(updated)
                self?.persistedValues = updated
                return true
            } catch {
                if let self {
                    if saveGeneration == generation { values = persistedValues.sorted { $0.customOrder < $1.customOrder } }
                    present(error, title: error.localizedDescription)
                }
                return false
            }
        }
        saveTask = save
        let succeeded = await save.value
        if saveGeneration == generation { saveTask = nil }
        pendingIDs.formIntersection(Set(values.map(\.id)))
        return succeeded
    }
}

private enum RuleSubscriptionError: LocalizedError {
    case manifestNeedsManualImport
    case undetectableAutomaticType
    var errorDescription: String? {
        switch self {
        case .manifestNeedsManualImport: "自动订阅是包含多个链接的清单，请在“订阅”页手动导入"
        case .undetectableAutomaticType: "无法识别订阅内容类型，请在“订阅”页手动导入"
        }
    }
}
