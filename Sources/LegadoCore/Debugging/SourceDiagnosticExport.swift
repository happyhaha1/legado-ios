import Foundation

/// Failure class of a debug stage. The class is derived from the stage
/// diagnostics so the UI can offer a recovery path instead of a raw error.
public enum SourceDiagnosticCategory: String, Codable, CaseIterable, Sendable {
    case configuration
    case request
    case parse
    case script
    case empty
    case cancelled
    case unknown

    public var title: String {
        switch self {
        case .configuration: "配置缺失"
        case .request: "请求失败"
        case .parse: "解析失败"
        case .script: "脚本失败"
        case .empty: "结果为空"
        case .cancelled: "已取消"
        case .unknown: "未知问题"
        }
    }

    public var systemImage: String {
        switch self {
        case .configuration: "slider.horizontal.3"
        case .request: "wifi.exclamationmark"
        case .parse: "text.magnifyingglass"
        case .script: "curlybraces"
        case .empty: "tray"
        case .cancelled: "stop.circle"
        case .unknown: "questionmark.circle"
        }
    }

    /// Concrete next step shown next to a failed stage. Kept generic enough to
    /// serve both book sources and RSS sources.
    public func recoveryHint(stageTitle: String) -> String {
        switch self {
        case .configuration:
            "补齐\(stageTitle)所需的源配置后重新运行"
        case .request:
            "检查网络、请求头与登录状态，稍后重试；仍失败时核对\(stageTitle)地址是否需要脚本"
        case .parse:
            "对照\(stageTitle)页面的实际结构检查选择器或路径规则"
        case .script:
            "检查脚本语法、执行超时与 jsLib 依赖后重新运行"
        case .empty:
            "换一个能命中内容的样本关键词，或调整\(stageTitle)规则"
        case .cancelled:
            "已取消，可直接重新运行；未完成的阶段不会写入书源"
        case .unknown:
            "展开诊断查看原始错误，处理后重新运行"
        }
    }
}

public struct SourceDiagnosticClassifier: Sendable {
    public init() {}

    public func category(forCode code: String) -> SourceDiagnosticCategory {
        let lower = code.lowercased()
        if lower.contains("cancel") { return .cancelled }
        if lower.contains("configuration") || lower.contains("rule_missing") { return .configuration }
        if lower.contains("javascript") || lower.hasPrefix("rule.") || lower.contains("script") { return .script }
        if lower.contains("request") || lower.contains("network") || lower.contains("page_unavailable") {
            return .request
        }
        if lower.contains("empty") { return .empty }
        return .parse
    }

    public func category(
        status: SourceDebugStatus,
        diagnostics: [RuleDiagnostic],
        summary: String
    ) -> SourceDiagnosticCategory? {
        if let error = diagnostics.first(where: { $0.severity == .error }) {
            return category(forCode: error.code)
        }
        if let warning = diagnostics.first {
            return category(forCode: warning.code)
        }
        switch status {
        case .failed: return .empty
        case .passed, .warning, .skipped: return nil
        }
    }

    public func category(for error: Error) -> SourceDiagnosticCategory {
        if error is CancellationError { return .cancelled }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return .cancelled
        }
        if error is RuleEngineError { return .script }
        if error is HTTPClientError { return .request }
        return .unknown
    }
}

extension SourceDebugStep {
    public var diagnosticCategory: SourceDiagnosticCategory? {
        SourceDiagnosticClassifier().category(
            status: status,
            diagnostics: diagnostics,
            summary: summary
        )
    }
}

extension RSSDebugStep {
    public var diagnosticCategory: SourceDiagnosticCategory? {
        SourceDiagnosticClassifier().category(
            status: status,
            diagnostics: diagnostics,
            summary: summary
        )
    }
}

extension BookSourceDebugReport {
    public var cancelled: Bool {
        steps.contains { $0.diagnosticCategory == .cancelled }
    }

    public var firstFailureCategory: SourceDiagnosticCategory? {
        if cancelled { return .cancelled }
        if let failed = steps.first(where: { $0.status == .failed }) {
            return failed.diagnosticCategory
        }
        return steps.compactMap(\.diagnosticCategory).first
    }
}

extension RSSSourceDebugReport {
    public var cancelled: Bool {
        steps.contains { $0.diagnosticCategory == .cancelled }
    }

    public var firstFailureCategory: SourceDiagnosticCategory? {
        if cancelled { return .cancelled }
        if let failed = steps.first(where: { $0.status == .failed }) {
            return failed.diagnosticCategory
        }
        return steps.compactMap(\.diagnosticCategory).first
    }
}

/// Removes credentials, tokens, cookies and device identifiers from anything
/// that leaves the app in a diagnostic report.
public struct SourceDiagnosticRedactor: Sendable {
    public static let placeholder = "[已隐藏]"
    public static let urlPlaceholder = "REDACTED"

    private static let sensitiveFragments = [
        "token", "secret", "password", "passwd", "pwd", "session", "cookie",
        "auth", "signature", "apikey", "api_key", "accesskey", "access_key",
        "deviceid", "device_id", "imei", "idfa", "idfv", "oaid", "udid",
        "androidid", "android_id", "serial", "uuid", "openid", "unionid",
        "userid", "user_id", "ticket"
    ]

    private static let maxMessageLength = 400
    private static let maxRuleLength = 96

    public init() {}

    /// Redacts an absolute URL while keeping the host, path and benign query
    /// parameters readable.
    public func url(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if var components = URLComponents(string: trimmed) {
            components.user = nil
            components.password = nil
            components.fragment = nil
            if let items = components.queryItems {
                components.queryItems = items.map { item in
                    var item = item
                    if Self.isSensitive(name: item.name) {
                        item.value = Self.urlPlaceholder
                    } else if let value = item.value, Self.looksLikeToken(value) {
                        item.value = Self.urlPlaceholder
                    }
                    return item
                }
            }
            if let result = components.string {
                return result
            }
        }
        return Self.redactCredentialPatterns(in: trimmed)
    }

    public func text(_ raw: String) -> String {
        var value = raw
        if let regex = try? NSRegularExpression(pattern: #"https?://[^\s"'<>\)\]]+"#) {
            let matches = regex.matches(in: value, range: NSRange(value.startIndex..., in: value))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: value) else { continue }
                value.replaceSubrange(range, with: url(String(value[range])))
            }
        }
        return Self.redactCredentialPatterns(in: value)
    }

    private static func redactCredentialPatterns(in raw: String) -> String {
        var value = raw
        let patterns: [(String, String)] = [
            (#"(?im)(["']?(?:authorization|proxy-authorization|cookie|set-cookie|x-api-key|x-auth-token|www-authenticate)["']?\s*[=:]\s*)(?:"[^"]*"|'[^']*'|[^\r\n]+)"#,
             "$1\(placeholder)"),
            (#"(?i)((?:access[_-]?token|refresh[_-]?token|id[_-]?token|token|secret|client[_-]?secret|password|passwd|pwd|api[_-]?key|apikey|signature|sig|session[_-]?id|sessionid|session|csrf|xsrf|imei|idfa|idfv|oaid|udid|device[_-]?id|android[_-]?id|serial(?:no)?)\s*[=:]\s*)(?:"[^"]*"|'[^']*'|[^\s,;&]+)"#,
             "$1\(placeholder)"),
            (#"(?i)([a-z0-9._%+-]+):[^\s@/]+@"#, "\(placeholder)@"),
            (#"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{6,}\b"#, placeholder),
            (#"\b[0-9a-fA-F]{32,}\b"#, placeholder)
        ]
        for (pattern, template) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            value = regex.stringByReplacingMatches(
                in: value,
                range: NSRange(value.startIndex..., in: value),
                withTemplate: template
            )
        }
        return value
    }

    /// Diagnostic messages can quote a malformed rule verbatim. Hide anything
    /// script-like and cap the length so page text cannot leak either.
    public func message(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if Self.looksLikeScript(trimmed) {
            return "[脚本内容已隐藏 · \(trimmed.count) 字符]"
        }
        let redacted = text(trimmed)
        guard redacted.count > Self.maxMessageLength else { return redacted }
        return String(redacted.prefix(Self.maxMessageLength)) + "…（已截断 · \(redacted.count) 字符）"
    }

    /// A rule short enough to be a selector stays readable; long or script-like
    /// rules are reduced to their length so private source logic never leaves
    /// the device.
    public func rule(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count > Self.maxRuleLength || Self.looksLikeScript(trimmed) {
            return "[规则已隐藏 · \(trimmed.count) 字符]"
        }
        return text(trimmed)
    }

    private static func isSensitive(name: String) -> Bool {
        let lower = name.lowercased()
        return sensitiveFragments.contains { lower.contains($0) }
    }

    private static func looksLikeToken(_ value: String) -> Bool {
        guard value.count >= 24 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_=./+")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func looksLikeScript(_ value: String) -> Bool {
        let lower = value.lowercased()
        return ["<js>", "@js:", "javascript:", "function", "=>", "java.", "//@", "fetch(", "ajax(", "json.parse"]
            .contains { lower.contains($0) }
    }
}

public enum SourceDiagnosticKind: String, Codable, Sendable {
    case bookSource
    case rssSource

    public var title: String {
        switch self {
        case .bookSource: "书源"
        case .rssSource: "订阅源"
        }
    }
}

public enum SourceDiagnosticFormat: String, Codable, CaseIterable, Sendable {
    case json
    case text

    public var fileExtension: String {
        switch self {
        case .json: "json"
        case .text: "txt"
        }
    }

    public var title: String {
        switch self {
        case .json: "JSON 报告"
        case .text: "文本报告"
        }
    }
}

public struct SourceDiagnosticItem: Codable, Hashable, Sendable {
    public var severity: String
    public var code: String
    public var message: String
    public var rule: String

    public init(severity: String, code: String, message: String, rule: String) {
        self.severity = severity
        self.code = code
        self.message = message
        self.rule = rule
    }
}

public struct SourceDiagnosticStepReport: Codable, Hashable, Sendable {
    public var stage: String
    public var stageTitle: String
    public var status: String
    public var category: SourceDiagnosticCategory?
    public var summary: String
    public var elapsedMilliseconds: Int
    public var diagnostics: [SourceDiagnosticItem]
    public var recovery: String?

    public init(
        stage: String,
        stageTitle: String,
        status: String,
        category: SourceDiagnosticCategory? = nil,
        summary: String,
        elapsedMilliseconds: Int = 0,
        diagnostics: [SourceDiagnosticItem] = [],
        recovery: String? = nil
    ) {
        self.stage = stage
        self.stageTitle = stageTitle
        self.status = status
        self.category = category
        self.summary = summary
        self.elapsedMilliseconds = elapsedMilliseconds
        self.diagnostics = diagnostics
        self.recovery = recovery
    }
}

public struct SourceDiagnosticReport: Codable, Sendable {
    public var schema: String
    public var generatedAt: Date
    public var kind: SourceDiagnosticKind
    public var sourceName: String
    public var sourceURL: String
    public var keyword: String
    public var passed: Bool
    public var cancelled: Bool
    public var primaryCategory: SourceDiagnosticCategory?
    public var elapsedMilliseconds: Int
    public var articleCount: Int?
    public var contentCharacters: Int?
    public var steps: [SourceDiagnosticStepReport]
    public var recoveryHints: [String]

    public init(
        schema: String = SourceDiagnosticReport.schemaVersion,
        generatedAt: Date,
        kind: SourceDiagnosticKind,
        sourceName: String,
        sourceURL: String,
        keyword: String,
        passed: Bool,
        cancelled: Bool,
        primaryCategory: SourceDiagnosticCategory? = nil,
        elapsedMilliseconds: Int = 0,
        articleCount: Int? = nil,
        contentCharacters: Int? = nil,
        steps: [SourceDiagnosticStepReport] = [],
        recoveryHints: [String] = []
    ) {
        self.schema = schema
        self.generatedAt = generatedAt
        self.kind = kind
        self.sourceName = sourceName
        self.sourceURL = sourceURL
        self.keyword = keyword
        self.passed = passed
        self.cancelled = cancelled
        self.primaryCategory = primaryCategory
        self.elapsedMilliseconds = elapsedMilliseconds
        self.articleCount = articleCount
        self.contentCharacters = contentCharacters
        self.steps = steps
        self.recoveryHints = recoveryHints
    }

    public static let schemaVersion = "legado-source-diagnostic-v1"
}

public struct SourceDiagnosticExporter: Sendable {
    public var generatedAt: Date
    public var redactor: SourceDiagnosticRedactor

    public init(generatedAt: Date = Date(), redactor: SourceDiagnosticRedactor = .init()) {
        self.generatedAt = generatedAt
        self.redactor = redactor
    }

    public func report(for report: BookSourceDebugReport, source: BookSource) -> SourceDiagnosticReport {
        let steps = report.steps.map { step in
            SourceDiagnosticStepReport(
                stage: step.stage.rawValue,
                stageTitle: step.stage.title,
                status: step.status.rawValue,
                category: step.diagnosticCategory,
                summary: redactor.message(step.summary),
                elapsedMilliseconds: step.elapsedMilliseconds,
                diagnostics: step.diagnostics.map(item),
                recovery: step.diagnosticCategory?.recoveryHint(stageTitle: step.stage.title)
            )
        }
        return SourceDiagnosticReport(
            generatedAt: generatedAt,
            kind: .bookSource,
            sourceName: redactor.text(source.bookSourceName),
            sourceURL: redactor.url(source.bookSourceUrl),
            keyword: redactor.message(report.keyword),
            passed: report.passed,
            cancelled: report.cancelled,
            primaryCategory: report.firstFailureCategory,
            elapsedMilliseconds: totalElapsed(report.elapsedMilliseconds, steps: steps),
            contentCharacters: report.contentCharacterCount > 0 ? report.contentCharacterCount : nil,
            steps: steps,
            recoveryHints: recoveryHints(for: steps)
        )
    }

    public func report(for report: RSSSourceDebugReport, source: RssSource) -> SourceDiagnosticReport {
        let steps = report.steps.map { step in
            SourceDiagnosticStepReport(
                stage: step.stage.rawValue,
                stageTitle: step.stage.title,
                status: step.status.rawValue,
                category: step.diagnosticCategory,
                summary: redactor.message(step.summary),
                elapsedMilliseconds: step.elapsedMilliseconds,
                diagnostics: step.diagnostics.map(item),
                recovery: step.diagnosticCategory?.recoveryHint(stageTitle: step.stage.title)
            )
        }
        return SourceDiagnosticReport(
            generatedAt: generatedAt,
            kind: .rssSource,
            sourceName: redactor.text(source.sourceName),
            sourceURL: redactor.url(source.sourceUrl),
            keyword: redactor.message(report.input),
            passed: report.passed,
            cancelled: report.cancelled,
            primaryCategory: report.firstFailureCategory,
            elapsedMilliseconds: totalElapsed(report.elapsedMilliseconds, steps: steps),
            articleCount: report.articles.count,
            contentCharacters: report.contentCharacterCount > 0 ? report.contentCharacterCount : nil,
            steps: steps,
            recoveryHints: recoveryHints(for: steps)
        )
    }

    public func json(for report: SourceDiagnosticReport) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(report), as: UTF8.self)
    }

    public func text(for report: SourceDiagnosticReport) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var lines: [String] = [
            "\(report.kind.title)调试报告"
        ]
        if let error = report.primaryCategory {
            lines[0] += " · \(error.title)"
        }
        lines.append("源：\(report.sourceName)")
        lines.append("地址：\(report.sourceURL)")
        if !report.keyword.isEmpty { lines.append("关键词：\(report.keyword)") }
        lines.append("生成：\(formatter.string(from: report.generatedAt))")
        lines.append("结果：\(report.cancelled ? "已取消" : (report.passed ? "通过" : "失败"))")
        lines.append("总耗时：\(report.elapsedMilliseconds) ms")
        if let count = report.articleCount { lines.append("文章：\(count) 篇") }
        if let count = report.contentCharacters { lines.append("正文：\(count) 字（内容不导出）") }
        for step in report.steps {
            lines.append("")
            var header = "[\(step.stageTitle)] \(step.status)"
            if let category = step.category { header += " · \(category.title)" }
            header += " · \(step.elapsedMilliseconds) ms"
            lines.append(header)
            if !step.summary.isEmpty { lines.append("  摘要：\(step.summary)") }
            for item in step.diagnostics {
                var line = "  诊断：\(item.severity) \(item.code)"
                if !item.message.isEmpty { line += " · \(item.message)" }
                if !item.rule.isEmpty { line += " · 规则：\(item.rule)" }
                lines.append(line)
            }
            if let recovery = step.recovery { lines.append("  建议：\(recovery)") }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func export(_ report: SourceDiagnosticReport, format: SourceDiagnosticFormat) throws -> String {
        switch format {
        case .json: try json(for: report)
        case .text: text(for: report)
        }
    }

    public static func filename(
        kind: SourceDiagnosticKind,
        sourceName: String,
        format: SourceDiagnosticFormat,
        date: Date
    ) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines)
        var name = sourceName.components(separatedBy: invalid).joined(separator: "-")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = "source" }
        name = String(name.prefix(40))
        return "\(kind.title)调试-\(name)-\(Self.timestamp(date)).\(format.fileExtension)"
    }

    private func item(_ diagnostic: RuleDiagnostic) -> SourceDiagnosticItem {
        SourceDiagnosticItem(
            severity: diagnostic.severity.rawValue,
            code: diagnostic.code,
            message: redactor.message(diagnostic.message),
            rule: redactor.rule(diagnostic.rule)
        )
    }

    private func totalElapsed(_ stored: Int, steps: [SourceDiagnosticStepReport]) -> Int {
        if stored > 0 { return stored }
        return steps.reduce(0) { $0 + max($1.elapsedMilliseconds, 0) }
    }

    private func recoveryHints(for steps: [SourceDiagnosticStepReport]) -> [String] {
        var hints: [String] = []
        for step in steps where step.category != nil {
            guard let hint = step.recovery, !hints.contains(hint) else { continue }
            hints.append(hint)
        }
        return hints
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
