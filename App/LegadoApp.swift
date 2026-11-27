import SwiftUI

@main
struct LegadoApp: App {
    @UIApplicationDelegateAdaptor(LegadoAppDelegate.self) private var appDelegate
    @StateObject private var sourceLibrary: SourceLibraryModel
    @StateObject private var bookLibrary: BookLibraryModel
    @StateObject private var replaceRuleLibrary: ReplaceRuleLibraryModel
    @StateObject private var readingActivity: ReadingActivityModel
    @StateObject private var rssLibrary: RSSLibraryModel
    @StateObject private var ruleSubscriptions: RuleSubscriptionModel

    init() {
        AppDiagnostics.shared.start()
        SourceWebViewExecutorRegistry.shared.register(WKSourceWebViewExecutor())
        let demo = ProcessInfo.processInfo.arguments.contains("-uiDemo")
        _sourceLibrary = StateObject(wrappedValue: demo
            ? SourceLibraryModel.demo(sources: DemoContent.sources)
            : SourceLibraryModel.live())
        _bookLibrary = StateObject(wrappedValue: demo
            ? BookLibraryModel.demo(books: DemoContent.books)
            : BookLibraryModel.live())
        _replaceRuleLibrary = StateObject(wrappedValue: demo
            ? ReplaceRuleLibraryModel.demo()
            : ReplaceRuleLibraryModel.live())
        _readingActivity = StateObject(wrappedValue: demo
            ? ReadingActivityModel.demo(bookmarks: DemoContent.bookmarks, records: DemoContent.readRecords)
            : ReadingActivityModel.live())
        _rssLibrary = StateObject(wrappedValue: RSSLibraryModel.live())
        _ruleSubscriptions = StateObject(wrappedValue: RuleSubscriptionModel())
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(sourceLibrary)
                .environmentObject(bookLibrary)
                .environmentObject(replaceRuleLibrary)
                .environmentObject(readingActivity)
                .environmentObject(rssLibrary)
                .environmentObject(ruleSubscriptions)
                .environment(\.openURL, OpenURLAction { url in
                    guard ["legado", "yuedu"].contains(url.scheme?.lowercased() ?? "") else { return .systemAction }
                    Task { await handleImport(url) }
                    return .handled
                })
                .task {
                    await sourceLibrary.load()
                    if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "-uiAutomationImportURL"),
                       ProcessInfo.processInfo.arguments.indices.contains(index + 1),
                       let url = URL(string: ProcessInfo.processInfo.arguments[index + 1]) {
                        await handleImport(url)
                        if ProcessInfo.processInfo.arguments.contains("-uiAutomation") {
                            sourceLibrary.notice = nil
                        }
                    }
                    await bookLibrary.load()
                    await replaceRuleLibrary.load()
                    await readingActivity.load()
                    await rssLibrary.load()
                    await ruleSubscriptions.load()
                    if UserDefaults.standard.bool(forKey: "auto_refresh") {
                        await bookLibrary.checkForUpdates(sources: sourceLibrary.sources, onlyRead: UserDefaults.standard.bool(forKey: "onlyUpdateRead"))
                    }
                    await ruleSubscriptions.checkAutomaticUpdates(bookSources: sourceLibrary, rssSources: rssLibrary, replaceRules: replaceRuleLibrary)
                }
                .onOpenURL { url in
                    Task {
                        if url.isFileURL && url.pathExtension.lowercased() == "epub" {
                            let file = LocalBookImportFile(url: url)
                            await bookLibrary.load()
                            await bookLibrary.importPickedLocalFiles([file])
                            sourceLibrary.notice = .init(kind: bookLibrary.errorMessage == nil ? .success : .error,
                                                         title: bookLibrary.errorMessage == nil ? "EPUB 已加入书架" : "导入失败",
                                                         detail: bookLibrary.errorMessage ?? url.lastPathComponent)
                            return
                        }
                        await handleImport(url)
                    }
                }
        }
    }

    @MainActor
    private func handleImport(_ url: URL) async {
        await sourceLibrary.load()
        await rssLibrary.load()
        if RuleImportInput.isDeepLink(url, for: "rssSource") {
            if !(await rssLibrary.importText(url.absoluteString)) {
                sourceLibrary.notice = .init(kind: .error, title: "订阅源导入失败", detail: rssLibrary.errorMessage ?? "无法读取订阅源")
            }
            return
        }
        if RuleImportInput.isDeepLink(url, for: "replaceRule") {
            await replaceRuleLibrary.load()
            await replaceRuleLibrary.importText(url.absoluteString)
            if let notice = replaceRuleLibrary.notice {
                sourceLibrary.notice = .init(kind: notice.kind == .error ? .error : .success, title: notice.title, detail: notice.detail)
                replaceRuleLibrary.notice = nil
            }
            return
        }
        let path = url.path.lowercased()
        let automatic = url.isFileURL || ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            || (url.host?.lowercased() == "import" && ["/auto", "/importonline"].contains(path))
        guard automatic else { await sourceLibrary.handleDeepLink(url); return }
        do {
            let input: String
            if url.isFileURL { input = String(decoding: try SourceImportFile(url: url).read(), as: UTF8.self) }
            else { input = url.absoluteString }
            var budget = 100
            let (kind, entries) = try await resolveImportDocument(input, depth: 0, visited: [], budget: &budget)
            let data = try JSONSerialization.data(withJSONObject: entries.map(\.foundationObject))
            let json = String(decoding: data, as: UTF8.self)
            switch kind {
            case .bookSource: await sourceLibrary.previewText(json)
            case .rssSource:
                if !(await rssLibrary.importText(json)) {
                    throw BookSourceImportError.invalidDocument(rssLibrary.errorMessage ?? "无法读取订阅源")
                }
            case .replaceRule:
                await replaceRuleLibrary.load()
                await replaceRuleLibrary.importText(json)
                if let notice = replaceRuleLibrary.notice {
                    sourceLibrary.notice = .init(kind: notice.kind == .error ? .error : .success, title: notice.title, detail: notice.detail)
                    replaceRuleLibrary.notice = nil
                }
            }
        } catch {
            sourceLibrary.notice = .init(kind: .error, title: "导入失败", detail: error.localizedDescription)
        }
    }

    @MainActor
    private func resolveImportDocument(_ input: String, depth: Int, visited: Set<String>, budget: inout Int) async throws -> (RuleImportDocumentKind, [JSONValue]) {
        guard depth < 8 else { throw BookSourceImportError.invalidDocument("订阅清单嵌套过深") }
        let parsed = try RuleImportInput.parse(input)
        var visited = visited
        var data: Data
        switch parsed {
        case .json(let json): data = Data(json.utf8)
        case .remote(let url, _):
            guard budget > 0, visited.insert(url.absoluteString).inserted else {
                throw BookSourceImportError.invalidDocument("订阅清单出现循环链接或超过 100 个链接")
            }
            budget -= 1
            let response = try await URLSessionHTTPTransport.shared.data(for: parsed.request()!)
            guard (200...299).contains(response.statusCode) else {
                throw BookSourceImportError.invalidDocument("服务器返回 HTTP \(response.statusCode)")
            }
            data = response.data
        }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
        let document = try JSONValue.decode(data: data)
        if case .array(let links)? = document["sourceUrls"] {
            guard !links.isEmpty else { throw BookSourceImportError.invalidDocument("订阅清单为空") }
            var collected: [JSONValue] = []
            var kind: RuleImportDocumentKind?
            for link in links {
                guard case .string(let value) = link else { throw BookSourceImportError.invalidDocument("订阅清单必须是链接数组") }
                let (nextKind, entries) = try await resolveImportDocument(value, depth: depth + 1, visited: visited, budget: &budget)
                guard kind == nil || kind == nextKind else { throw BookSourceImportError.invalidDocument("请分开导入不同类型的配置") }
                kind = nextKind
                collected += entries
            }
            return (kind!, collected)
        }
        let kind = try RuleImportDocumentKind.detect(data)
        if case .array(let entries) = document { return (kind, entries) }
        return (kind, [document])
    }
}

final class LegadoAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ReaderScreenOrientation.supportedOrientations(for: window)
    }
}
