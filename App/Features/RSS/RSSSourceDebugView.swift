import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class RSSSourceDebugModel: ObservableObject {
    @Published var input = ""
    @Published var running = false
    @Published var report: RSSSourceDebugReport?
    private let debugger = RSSSourceDebugger()
    private var task: Task<Void, Never>?
    private var runID = UUID()

    func run(_ source: RssSource) {
        task?.cancel()
        let id = UUID()
        runID = id
        running = true
        report = nil
        task = Task { [debugger, input] in
            let result = await debugger.run(source: source, input: input)
            guard runID == id else { return }
            report = result
            running = false
            task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        runID = UUID()
        running = false
    }

    deinit { task?.cancel() }
}

struct RSSSourceDebugView: View {
    let source: RssSource
    @StateObject private var model = RSSSourceDebugModel()
    @State private var rawTitle = ""
    @State private var rawText: String?
    @State private var exportFormat: SourceDiagnosticFormat?
    @State private var exportDocument: SourceDiagnosticFileDocument?
    @State private var exportFilename = ""
    @State private var isExporting = false
    @State private var exportError: String?

    var body: some View {
        List {
            Section("调试输入") {
                Text(source.sourceName).font(.headline)
                TextField("关键词，或 分类::地址", text: $model.input)
                    .textInputAutocapitalization(.never).disableAutocorrection(true)
                    .onSubmit { model.run(source) }
                Button { model.run(source) } label: { Label(model.running ? "正在调试…" : "运行完整链路", systemImage: "play.fill") }
                    .disabled(model.running)
            }
            if model.running {
                Section {
                    HStack { ProgressView(); Text("正在请求并解析列表与正文") }
                    Button("停止调试", role: .destructive) { model.cancel() }
                }
            }
            if let report = model.report {
                Section(reportTitle(report)) {
                    if !report.passed, let category = report.firstFailureCategory {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(category.title, systemImage: category.systemImage)
                                .font(.subheadline.bold())
                            Text(recoveryHint(report, category: category))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(summaryLine(report))
                        .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                    ForEach(report.steps) { step in
                        DisclosureGroup {
                            if step.diagnostics.isEmpty { Text("无规则诊断").foregroundStyle(.secondary) }
                            ForEach(step.diagnostics) { item in
                                VStack(alignment: .leading) {
                                    Text(item.message)
                                    Text(item.code).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            if let category = step.diagnosticCategory {
                                Label(category.recoveryHint(stageTitle: step.stage.title), systemImage: "lightbulb")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(step.stage.title)
                                    Text(step.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    HStack(spacing: 8) {
                                        if let category = step.diagnosticCategory {
                                            Text(category.title).font(.caption2.bold()).foregroundStyle(color(step.status))
                                        }
                                        if step.elapsedMilliseconds > 0 {
                                            Text("\(step.elapsedMilliseconds) ms")
                                                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                                        }
                                    }
                                }
                            } icon: {
                                Image(systemName: icon(step.status)).foregroundStyle(color(step.status))
                            }
                        }
                    }
                }
                if !report.articles.isEmpty {
                    Section("文章样本") { ForEach(report.articles.prefix(10)) { Text($0.title) } }
                }
                if let preview = report.contentPreview { Section("正文样本") { Text(preview).textSelection(.enabled) } }
            }
        }
        .navigationTitle("订阅源调试")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("查看源码", systemImage: "doc.plaintext") {
                    Button("列表源码") { rawTitle = "列表源码"; rawText = model.report?.listSource }.disabled(model.report?.listSource == nil)
                    Button("正文源码") { rawTitle = "正文源码"; rawText = model.report?.contentSource }.disabled(model.report?.contentSource == nil)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        export(.json)
                    } label: {
                        Label(SourceDiagnosticFormat.json.title, systemImage: "curlybraces")
                    }
                    Button {
                        export(.text)
                    } label: {
                        Label(SourceDiagnosticFormat.text.title, systemImage: "doc.plaintext")
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("导出调试报告")
                .disabled(model.report == nil)
            }
        }
        .sheet(isPresented: Binding(get: { rawText != nil }, set: { if !$0 { rawText = nil } })) {
            ReadingNavigationStack { ScrollView { Text(rawText ?? "").font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }.navigationTitle(rawTitle).toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { rawText = nil } } } }
        }
        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: exportFormat == .json ? .json : .plainText,
            defaultFilename: exportFilename
        ) { _ in
            exportDocument = nil
            exportFormat = nil
        }
        .alert("无法导出报告", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("好", role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    private func export(_ format: SourceDiagnosticFormat) {
        guard let report = model.report else { return }
        let exporter = SourceDiagnosticExporter()
        let diagnostic = exporter.report(for: report, source: source)
        do {
            let text = try exporter.export(diagnostic, format: format)
            exportDocument = SourceDiagnosticFileDocument(text: text)
            exportFilename = SourceDiagnosticExporter.filename(
                kind: .rssSource,
                sourceName: diagnostic.sourceName,
                format: format,
                date: diagnostic.generatedAt
            )
            exportFormat = format
            isExporting = true
        } catch {
            exportError = error.localizedDescription
        }
    }

    private func reportTitle(_ report: RSSSourceDebugReport) -> String {
        if report.cancelled { return "调试已取消" }
        return report.passed ? "调试通过" : "发现兼容问题"
    }

    private func summaryLine(_ report: RSSSourceDebugReport) -> String {
        var line = "总耗时 \(report.elapsedMilliseconds) ms"
        if report.contentCharacterCount > 0 { line += " · 正文 \(report.contentCharacterCount) 字" }
        if report.cancelled { line += " · 已停止" }
        return line
    }

    private func recoveryHint(_ report: RSSSourceDebugReport, category: SourceDiagnosticCategory) -> String {
        guard let step = report.steps.first(where: { $0.diagnosticCategory == category }) else {
            return category.recoveryHint(stageTitle: "该")
        }
        return category.recoveryHint(stageTitle: step.stage.title)
    }

    private func icon(_ status: SourceDebugStatus) -> String { switch status { case .passed: "checkmark.circle.fill"; case .warning: "exclamationmark.triangle.fill"; case .failed: "xmark.circle.fill"; case .skipped: "forward.end.circle" } }
    private func color(_ status: SourceDebugStatus) -> Color { switch status { case .passed: .green; case .warning: .orange; case .failed: .red; case .skipped: .secondary } }
}
