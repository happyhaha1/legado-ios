import Foundation

public struct RSSSort: Hashable, Identifiable, Sendable {
    public var name: String
    public var url: String
    public var id: String { "\(name)\u{0}\(url)" }
    public init(name: String, url: String) { self.name = name; self.url = url }
}

public struct RSSSortResolver: Sendable {
    private let engine: RuleEngine
    public init(engine: RuleEngine = .init()) { self.engine = engine }

    public func resolve(_ source: RssSource) async -> [RSSSort] {
        var value = source.sortUrl
        if let rule = value, rule.hasPrefix("@js:") || rule.hasPrefix("<js>") {
            let result = await engine.evaluate(rule, in: .null, context: .init(source: source.bookSourceAdapter))
            value = result.joinedString
        }
        guard let value else { return [.init(name: "", url: source.sourceUrl)] }
        let pattern = try? NSRegularExpression(pattern: "(?:&&|\\n)+")
        let range = NSRange(value.startIndex..., in: value)
        let normalized = pattern?.stringByReplacingMatches(in: value, range: range, withTemplate: "\u{1F}") ?? value
        let sorts = normalized.split(separator: "\u{1F}", omittingEmptySubsequences: true).compactMap { item -> RSSSort? in
            let text = String(item)
            let parts = text.components(separatedBy: "::")
            let name = parts.first ?? ""
            let url = parts.dropFirst().joined(separator: "::")
            return url.isEmpty ? nil : .init(name: name, url: url)
        }
        return sorts.isEmpty ? [.init(name: "", url: source.sourceUrl)] : sorts
    }
}

public struct RSSSingleURLResolver: Sendable {
    private let engine: RuleEngine
    public init(engine: RuleEngine = .init()) { self.engine = engine }

    public func resolve(_ source: RssSource) async throws -> String {
        var value = source.sortUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.hasPrefix("@js:") || value.hasPrefix("<js>") {
            let result = await engine.evaluate(value, in: .null, context: .init(baseURL: source.sourceUrl, source: source.bookSourceAdapter))
            if let error = result.diagnostics.first(where: { $0.severity == .error }) {
                throw RuleEngineError.malformedRule(rule: value, detail: error.message)
            }
            value = result.joinedString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        if let separator = value.range(of: "::") { value = String(value[separator.upperBound...]) }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { value = source.sourceUrl }
        guard let url = URL(string: value, relativeTo: URL(string: source.sourceUrl))?.absoluteURL,
              let scheme = url.scheme, !scheme.isEmpty,
              !["javascript", "data", "file"].contains(scheme.lowercased()) else {
            throw RuleEngineError.invalidInput(rule: value, expected: "订阅源没有可打开的地址")
        }
        return url.absoluteString
    }
}
