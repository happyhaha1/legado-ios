import Foundation

public struct RSSSourceImportPayload: Sendable {
    public var sources: [RssSource]
    public var subscriptionURLs: [String]
    public init(sources: [RssSource] = [], subscriptionURLs: [String] = []) {
        self.sources = sources
        self.subscriptionURLs = subscriptionURLs
    }
}

public struct RSSSourceImportOptions: Sendable, Equatable {
    public var keepName: Bool
    public var keepGroup: Bool
    public var keepEnabled: Bool
    public var group: String
    public var appendGroup: Bool

    public init(
        keepName: Bool = true,
        keepGroup: Bool = true,
        keepEnabled: Bool = true,
        group: String = "",
        appendGroup: Bool = true
    ) {
        self.keepName = keepName
        self.keepGroup = keepGroup
        self.keepEnabled = keepEnabled
        self.group = group
        self.appendGroup = appendGroup
    }
}

public enum RSSSourceImportError: Error, Equatable, LocalizedError, Sendable {
    case emptyDocument
    case wrongFormat
    case invalidSource
    case duplicate(String)
    case cyclicReference(String)
    public var errorDescription: String? {
        switch self {
        case .emptyDocument: "订阅内容为空"
        case .wrongFormat: "订阅格式错误"
        case .invalidSource: "不是有效的订阅源"
        case .duplicate(let url): "订阅源已存在：\(url)"
        case .cyclicReference(let url): "订阅源引用出现循环：\(url)"
        }
    }
}

public struct RSSSourceImporter: Sendable {
    public init() {}

    public func decode(_ data: Data) throws -> RSSSourceImportPayload {
        var data = data
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = Data(data.dropFirst(3)) }
        guard !data.isEmpty else { throw RSSSourceImportError.emptyDocument }
        let decoder = JSONDecoder()
        if let manifest = try? decoder.decode(SubscriptionManifest.self, from: data), !manifest.sourceUrls.isEmpty {
            return .init(subscriptionURLs: manifest.sourceUrls)
        }
        let sources: [RssSource]
        if let values = try? decoder.decode([RssSource].self, from: data) { sources = values }
        else if let value = try? decoder.decode(RssSource.self, from: data) { sources = [value] }
        else { throw RSSSourceImportError.wrongFormat }
        guard !sources.isEmpty else { throw RSSSourceImportError.invalidSource }
        guard sources.allSatisfy({ !$0.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw RSSSourceImportError.invalidSource
        }
        return .init(sources: sources)
    }

    public func merge(
        _ incoming: [RssSource],
        into existing: [RssSource],
        duplicatePolicy: DuplicatePolicy = .replace,
        addGroup: String? = nil,
        options: RSSSourceImportOptions? = nil
    ) throws -> [RssSource] {
        var result = existing
        var indexes = Dictionary(uniqueKeysWithValues: result.enumerated().map { ($0.element.sourceUrl, $0.offset) })
        var nextOrder = (result.map(\.customOrder).max() ?? -1) + 1
        let legacyGroup = addGroup?.trimmingCharacters(in: .whitespacesAndNewlines)
        let optionGroup = options?.group.trimmingCharacters(in: .whitespacesAndNewlines)
        for original in incoming {
            var source = original
            source.sourceUrl = source.sourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.sourceUrl.isEmpty else { continue }
            if let index = indexes[source.sourceUrl] {
                switch duplicatePolicy {
                case .replace:
                    let current = result[index]
                    var updated = source
                    // Imported payloads never own the user's order.
                    updated.customOrder = current.customOrder
                    if let options {
                        if options.keepName { updated.sourceName = current.sourceName }
                        if options.keepGroup { updated.sourceGroup = current.sourceGroup }
                        if options.keepEnabled { updated.enabled = current.enabled }
                    }
                    if let legacyGroup, !legacyGroup.isEmpty { updated.addGroups(legacyGroup) }
                    if let options, let optionGroup, !optionGroup.isEmpty {
                        if options.appendGroup { updated.addGroups(optionGroup) }
                        else { updated.sourceGroup = optionGroup }
                    }
                    result[index] = updated
                case .skip: continue
                case .fail: throw RSSSourceImportError.duplicate(source.sourceUrl)
                }
            } else {
                var created = source
                created.customOrder = nextOrder
                nextOrder += 1
                if let legacyGroup, !legacyGroup.isEmpty { created.addGroups(legacyGroup) }
                if let options, let optionGroup, !optionGroup.isEmpty {
                    if options.appendGroup { created.addGroups(optionGroup) }
                    else { created.sourceGroup = optionGroup }
                }
                indexes[created.sourceUrl] = result.count
                result.append(created)
            }
        }
        return result
    }

    public func defaultSelection(incoming: [RssSource], existing: [RssSource]) -> [Bool] {
        let current = Dictionary(uniqueKeysWithValues: existing.map { ($0.sourceUrl, $0.lastUpdateTime) })
        return incoming.map { source in
            guard let oldTime = current[source.sourceUrl] else { return true }
            return oldTime < source.lastUpdateTime
        }
    }

    public func encode(_ sources: [RssSource], prettyPrinted: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        if prettyPrinted { encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] }
        return try encoder.encode(sources)
    }

    private struct SubscriptionManifest: Decodable {
        var sourceUrls: [String]
    }
}
