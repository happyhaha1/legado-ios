import Foundation

public enum RSSDebugStage: String, Codable, CaseIterable, Sendable {
    case configuration, listRequest, listParse, contentRequest, contentParse

    public var title: String {
        switch self {
        case .configuration: "配置"
        case .listRequest: "列表请求"
        case .listParse: "列表解析"
        case .contentRequest: "正文请求"
        case .contentParse: "正文解析"
        }
    }
}

public struct RSSDebugStep: Codable, Hashable, Identifiable, Sendable {
    public var stage: RSSDebugStage
    public var status: SourceDebugStatus
    public var summary: String
    public var elapsedMilliseconds: Int
    public var diagnostics: [RuleDiagnostic]
    public var id: RSSDebugStage { stage }

    public init(
        stage: RSSDebugStage,
        status: SourceDebugStatus,
        summary: String,
        elapsedMilliseconds: Int = 0,
        diagnostics: [RuleDiagnostic] = []
    ) {
        self.stage = stage
        self.status = status
        self.summary = summary
        self.elapsedMilliseconds = elapsedMilliseconds
        self.diagnostics = diagnostics
    }
}

public struct RSSSourceDebugReport: Sendable {
    public var sourceURL: String
    public var input: String
    public var steps: [RSSDebugStep] = []
    public var listSource: String?
    public var contentSource: String?
    public var articles: [RssArticle] = []
    public var contentPreview: String?
    public var elapsedMilliseconds: Int = 0
    public var contentCharacterCount: Int = 0
    public var passed: Bool { !cancelled && !steps.contains { $0.status == .failed } && steps.contains { $0.stage == .listParse && $0.status != .skipped } }
}

public struct RSSSourceDebugger: Sendable {
    private let service: RSSService
    private let redactor = SourceDiagnosticRedactor()

    public init(service: RSSService = .init()) { self.service = service }

    public func run(source: RssSource, input: String) async -> RSSSourceDebugReport {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var report = await performRun(source: source, input: input)
        let milliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000)
        report.elapsedMilliseconds = max(milliseconds, 0)
        return report
    }

    private func performRun(source: RssSource, input: String) async -> RSSSourceDebugReport {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var report = RSSSourceDebugReport(sourceURL: source.sourceUrl, input: input)
        let listURL = resolvedListURL(source: source, input: input)
        let missing = source.sourceUrl.isEmpty || listURL.isEmpty || source.sourceName.isEmpty
        report.steps.append(.init(
            stage: .configuration,
            status: missing ? .failed : .passed,
            summary: missing ? "源名称、源URL或调试地址为空" : "使用地址：\(redactor.url(listURL))",
            diagnostics: missing
                ? [.init(severity: .error, code: "rss.configuration.missing", message: "源名称、源URL或调试地址为空", rule: "")]
                : []
        ))
        guard !missing else {
            appendSkipped(after: .configuration, to: &report, reason: "配置不完整")
            return report
        }
        guard !Task.isCancelled else {
            appendCancelled(after: .configuration, to: &report)
            return report
        }

        let listStart = ProcessInfo.processInfo.systemUptime
        let fetched: RSSFetchResult
        do {
            fetched = try await service.articlesDetailed(
                sortName: input,
                sortURL: listURL,
                source: source,
                page: 1,
                key: input.isEmpty ? nil : input
            )
        } catch {
            guard !isCancellation(error) else {
                appendCancelled(after: .configuration, to: &report)
                return report
            }
            let stage = failureStage(error, request: .listRequest, parse: .listParse)
            report.steps.append(.init(
                stage: stage,
                status: .failed,
                summary: redactor.message(error.localizedDescription),
                elapsedMilliseconds: elapsed(since: listStart),
                diagnostics: [failureDiagnostic(error, stage: stage)]
            ))
            appendSkipped(after: stage, to: &report, reason: "前一阶段失败")
            return report
        }
        guard !Task.isCancelled else {
            appendCancelled(after: .configuration, to: &report)
            return report
        }
        report.listSource = fetched.body
        let requestOK = (200..<400).contains(fetched.statusCode)
        report.steps.append(.init(
            stage: .listRequest,
            status: requestOK ? .passed : .warning,
            summary: "HTTP \(fetched.statusCode)；\(redactor.url(fetched.finalURL))",
            elapsedMilliseconds: elapsed(since: listStart),
            diagnostics: requestOK ? [] : [
                .init(severity: .warning, code: "rss.list_request.status", message: "HTTP \(fetched.statusCode)", rule: "")
            ]
        ))
        report.articles = fetched.report.result.articles
        let listDiagnostics = fetched.report.diagnostics.isEmpty && report.articles.isEmpty
            ? [.init(severity: .error, code: "rss.list_parse.empty", message: "没有解析到文章", rule: "")]
            : fetched.report.diagnostics
        report.steps.append(.init(
            stage: .listParse,
            status: report.articles.isEmpty ? .failed : (listDiagnostics.isEmpty ? .passed : .warning),
            summary: report.articles.isEmpty ? "没有解析到文章" : "解析到 \(report.articles.count) 篇文章",
            diagnostics: listDiagnostics
        ))
        guard let article = report.articles.first, let rule = source.ruleContent, !rule.isEmpty else {
            report.steps.append(.init(stage: .contentRequest, status: .skipped, summary: "没有样本文章或未配置正文规则", diagnostics: []))
            report.steps.append(.init(stage: .contentParse, status: .skipped, summary: "正文将直接使用描述或网页", diagnostics: []))
            return report
        }
        guard !Task.isCancelled else {
            appendCancelled(after: .listParse, to: &report)
            return report
        }

        let contentStart = ProcessInfo.processInfo.systemUptime
        let content: RSSContentFetchResult
        do {
            content = try await service.contentDetailed(article: article, rule: rule, source: source)
        } catch {
            guard !isCancellation(error) else {
                appendCancelled(after: .listParse, to: &report)
                return report
            }
            let stage = failureStage(error, request: .contentRequest, parse: .contentParse)
            if stage == .contentParse {
                report.steps.append(.init(
                    stage: .contentRequest,
                    status: .passed,
                    summary: "HTTP 请求已完成，正文解析失败",
                    elapsedMilliseconds: elapsed(since: contentStart)
                ))
            }
            report.steps.append(.init(
                stage: stage,
                status: .failed,
                summary: redactor.message(error.localizedDescription),
                elapsedMilliseconds: stage == .contentParse ? 0 : elapsed(since: contentStart),
                diagnostics: [failureDiagnostic(error, stage: stage)]
            ))
            appendSkipped(after: stage, to: &report, reason: "前一阶段失败")
            return report
        }
        guard !Task.isCancelled else {
            appendCancelled(after: .listParse, to: &report)
            return report
        }
        report.contentSource = content.body
        let contentRequestOK = (200..<400).contains(content.statusCode)
        report.steps.append(.init(
            stage: .contentRequest,
            status: contentRequestOK ? .passed : .warning,
            summary: "HTTP \(content.statusCode)；\(redactor.url(content.finalURL))",
            elapsedMilliseconds: elapsed(since: contentStart),
            diagnostics: contentRequestOK ? [] : [
                .init(severity: .warning, code: "rss.content_request.status", message: "HTTP \(content.statusCode)", rule: "")
            ]
        ))
        let cleaned = content.content.trimmingCharacters(in: .whitespacesAndNewlines)
        report.contentCharacterCount = cleaned.count
        report.contentPreview = cleaned.isEmpty ? nil : String(cleaned.prefix(400))
        var contentDiagnostics = content.diagnostics
        if cleaned.isEmpty, contentDiagnostics.isEmpty {
            contentDiagnostics = [.init(severity: .error, code: "rss.content_parse.empty", message: "正文结果为空", rule: "")]
        }
        report.steps.append(.init(
            stage: .contentParse,
            status: cleaned.isEmpty ? .failed : (contentDiagnostics.isEmpty ? .passed : .warning),
            summary: cleaned.isEmpty ? "正文结果为空" : "正文结果 \(cleaned.count) 字",
            diagnostics: contentDiagnostics
        ))
        return report
    }

    private func resolvedListURL(source: RssSource, input: String) -> String {
        if let separator = input.range(of: "::") { return String(input[separator.upperBound...]) }
        if !input.isEmpty, let search = source.searchUrl, !search.isEmpty { return search }
        return source.sourceUrl
    }

    private func elapsed(since started: TimeInterval) -> Int {
        max(Int((ProcessInfo.processInfo.systemUptime - started) * 1_000), 0)
    }

    private func isCancellation(_ error: Error) -> Bool {
        SourceDiagnosticClassifier().category(for: error) == .cancelled
    }

    private func failureStage(_ error: Error, request: RSSDebugStage, parse: RSSDebugStage) -> RSSDebugStage {
        SourceDiagnosticClassifier().category(for: error) == .request ? request : parse
    }

    private func failureDiagnostic(_ error: Error, stage: RSSDebugStage) -> RuleDiagnostic {
        if let ruleError = error as? RuleEngineError { return ruleError.diagnostic }
        return .init(
            severity: .error,
            code: "rss.\(stage.rawValue).failed",
            message: redactor.message(error.localizedDescription),
            rule: ""
        )
    }

    private func appendCancelled(after stage: RSSDebugStage, to report: inout RSSSourceDebugReport) {
        guard let index = RSSDebugStage.allCases.firstIndex(of: stage) else { return }
        let existing = Set(report.steps.map(\.stage))
        for value in RSSDebugStage.allCases.dropFirst(index + 1) where !existing.contains(value) {
            report.steps.append(.init(
                stage: value,
                status: .skipped,
                summary: "调试已取消",
                diagnostics: [
                    .init(severity: .warning, code: "rss.cancelled", message: "调试已取消", rule: "")
                ]
            ))
        }
    }

    private func appendSkipped(after stage: RSSDebugStage, to report: inout RSSSourceDebugReport, reason: String) {
        guard let index = RSSDebugStage.allCases.firstIndex(of: stage) else { return }
        let existing = Set(report.steps.map(\.stage))
        for value in RSSDebugStage.allCases.dropFirst(index + 1) where !existing.contains(value) {
            report.steps.append(.init(stage: value, status: .skipped, summary: reason, diagnostics: []))
        }
    }
}
