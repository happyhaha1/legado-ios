@preconcurrency import WebKit
import SwiftUI
import UIKit

struct SourceLoginView: View {
    let source: BookSource
    @State private var reloadID = UUID()
    @State private var status = "打开登录页后，Cookie 会自动同步给搜索与阅读请求。"
    @State private var isChecking = false
    @State private var invalidLoginURL = false

    @ViewBuilder var body: some View {
        if source.loginUi?.isEmpty == false || source.loginScript != nil {
            SourceCredentialsForm(source: source) { _ in
                SourceLoginCompletion.post(source.id)
            }
        } else {
            webLogin
        }
    }

    private var webLogin: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield.fill").foregroundStyle(ReadingTheme.accent)
                Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                if isChecking { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color(uiColor: .secondarySystemBackground))

            if source.loginUrl != nil, !invalidLoginURL {
                SourceLoginWebView(
                    source: source,
                    reloadID: reloadID,
                    status: $status,
                    isChecking: $isChecking,
                    invalidLoginURL: $invalidLoginURL
                )
            } else {
                ReadingUnavailableView("登录地址无效", systemImage: "link.badge.plus", description: Text(source.loginUrl ?? "书源没有配置登录地址"))
            }
        }
        .navigationTitle("登录 · \(source.bookSourceName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("重新载入", systemImage: "arrow.clockwise") { reloadID = UUID() }
            }
        }
    }
}

@MainActor
enum SourceLoginCompletion {
    /// Posts the login refresh only when no backup restore is swapping runtime state.
    static func post(_ sourceID: String) {
        guard !BackupRuntimeState.isRestoring else { return }
        NotificationCenter.default.post(name: .sourceLoginUpdated, object: sourceID)
    }
}

private struct SourceLoginWebView: UIViewRepresentable {
    let source: BookSource
    let reloadID: UUID
    @Binding var status: String
    @Binding var isChecking: Bool
    @Binding var invalidLoginURL: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(ReadingTheme.canvas)
        webView.scrollView.backgroundColor = UIColor(ReadingTheme.canvas)
        webView.navigationDelegate = context.coordinator
        context.coordinator.openLoginPage(in: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.lastReloadID != reloadID else { return }
        context.coordinator.lastReloadID = reloadID
        webView.reload()
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.finishLogin()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
        var parent: SourceLoginWebView
        private let restoreGeneration = BackupRuntimeState.generation
        private var activeGeneration: String?
        var lastReloadID: UUID
        private var loadingTask: Task<Void, Never>?
        private var cookieSyncTask: Task<Void, Never>?
        private weak var webView: WKWebView?
        private var previousCookies: [HTTPCookie] = []

        init(parent: SourceLoginWebView) {
            self.parent = parent
            lastReloadID = parent.reloadID
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation?) {
            parent.status = "正在打开登录页…"
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
            syncCookies(from: webView)
            guard let script = parent.source.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !script.isEmpty else {
                parent.status = "页面已载入；登录后 Cookie 会自动同步。"
                return
            }
            parent.isChecking = true
            webView.evaluateJavaScript(script) { [weak self] value, error in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.parent.isChecking = false
                    if let error {
                        self.parent.status = "登录检测脚本失败：\(error.localizedDescription)"
                    } else {
                        self.parent.status = Self.truthy(value) ? "书源登录检测已通过" : "页面已载入，尚未检测到登录状态"
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
            parent.status = "登录页加载失败：\(error.localizedDescription)"
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
            parent.status = "登录页加载失败：\(error.localizedDescription)"
        }

        func openLoginPage(in webView: WKWebView) {
            loadingTask = Task {
                let request = try? await LegadoURLBuilder().loginRequest(for: parent.source)
                guard !Task.isCancelled, restoreGeneration == BackupRuntimeState.generation else { return }
                guard let request else { parent.invalidLoginURL = true; return }
                if let userAgent = request.value(forHTTPHeaderField: "User-Agent"), !userAgent.isEmpty {
                    webView.customUserAgent = userAgent
                }
                let urls = [URL(string: parent.source.bookSourceUrl), request.url].compactMap { $0 }
                activeGeneration = BookSourceRuntimeStore.shared.webLoginGeneration(for: parent.source.id)
                let store = webView.configuration.websiteDataStore.httpCookieStore
                if parent.source.enabledCookieJar != false {
                    previousCookies = SourceBrowserCookies(HTTPCookieStorage.shared.cookies ?? [], for: urls).current
                    for cookie in previousCookies { await store.setCookie(cookie) }
                }
                guard !Task.isCancelled, restoreGeneration == BackupRuntimeState.generation else { return }
                self.webView = webView
                store.add(self)
                webView.load(request)
            }
        }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            if let webView { syncCookies(from: webView) }
        }

        func finishLogin() {
            loadingTask?.cancel()
            guard let webView else { return }
            self.webView = nil
            webView.configuration.websiteDataStore.httpCookieStore.remove(self)
            syncCookies(from: webView)
            let finalSync = cookieSyncTask
            let sourceID = parent.source.id
            Task { @MainActor in
                await finalSync?.value
                guard restoreGeneration == BackupRuntimeState.generation else { return }
                SourceLoginCompletion.post(sourceID)
            }
        }

        private func syncCookies(from webView: WKWebView) {
            guard parent.source.enabledCookieJar != false, !BackupRuntimeState.isRestoring else { return }
            let urls = [URL(string: parent.source.bookSourceUrl), webView.url].compactMap { $0 }
            let sourceID = parent.source.id
            let previousSync = cookieSyncTask
            cookieSyncTask = Task {
                await previousSync?.value
                guard !Task.isCancelled else { return }
                let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
                guard !BackupRuntimeState.isRestoring, !Task.isCancelled,
                      restoreGeneration == BackupRuntimeState.generation,
                      activeGeneration == BookSourceRuntimeStore.shared.webLoginGeneration(for: sourceID) else { return }
                let snapshot = SourceBrowserCookies(cookies, for: urls, replacing: previousCookies)
                previousCookies = cookies
                await SourceNetworkPolicy.shared.syncWebLoginCookies(snapshot, sourceID: sourceID)
                activeGeneration = BookSourceRuntimeStore.shared.webLoginGeneration(for: sourceID)
            }
        }

        private static func truthy(_ value: Any?) -> Bool {
            if let value = value as? Bool { return value }
            if let value = value as? NSNumber { return value.boolValue }
            guard let text = value.map(String.init(describing:))?.lowercased() else { return false }
            return !text.isEmpty && !["false", "0", "null", "undefined"].contains(text)
        }
    }
}

final class WKSourceWebViewExecutor: NSObject, SourceWebViewRequestExecuting, @unchecked Sendable {
    @MainActor
    func execute(_ prepared: PreparedRequest, source: BookSource, timeout: TimeInterval) async throws -> HTTPResponse {
        let override = ApplicationSettingsStore.shared.settings.timeoutSeconds
        return try await BackgroundWebViewRequest(prepared: prepared, timeout: override > 0 ? Double(override) : timeout).run()
    }
}

@MainActor
private final class BackgroundWebViewRequest: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    private let prepared: PreparedRequest
    private let timeout: TimeInterval
    private let webView: WKWebView
    private var continuation: CheckedContinuation<HTTPResponse, Error>?
    private var responseStatus = 200
    private var responseHeaders: [String: String] = [:]
    private var completed = false
    private var timeoutTask: Task<Void, Never>?
    private var evaluationTask: Task<Void, Never>?
    private var sourcePattern: NSRegularExpression?
    private var collectingResponse = false
    private var installedCookies: [HTTPCookie] = []
    private var visitedURLs: [URL] = []

    init(prepared: PreparedRequest, timeout: TimeInterval) {
        self.prepared = prepared
        self.timeout = timeout
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = prepared.headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
        super.init()
        webView.navigationDelegate = self
        if prepared.sourceRegex != nil {
            configuration.userContentController.addUserScript(.init(source: Self.resourceObserver,
                injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
    }

    func run() async throws -> HTTPResponse {
        try Task.checkCancellation()
        if let pattern = prepared.sourceRegex { sourcePattern = try NSRegularExpression(pattern: pattern) }
        if sourcePattern != nil { webView.configuration.userContentController.add(self, name: "legadoResource") }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                installRequestCookies { [weak self] in self?.startLoading() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(.failure(CancellationError())) }
        }
    }

    private func startLoading() {
        guard !completed else { return }
        timeoutTask = Task { [weak self] in
            let seconds = min(max(self?.timeout ?? 30, 1), 300)
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            let error: Error
            if let pattern = prepared.sourceRegex {
                error = RuleEngineError.invalidInput(rule: pattern, expected: "WebView 在超时前未找到匹配的可观察资源地址")
            } else { error = URLError(.timedOut) }
            finish(.failure(error))
        }
        if let html = prepared.webViewHTML {
            webView.loadHTMLString(html, baseURL: prepared.url)
        } else {
            webView.load(prepared.urlRequest(timeout: timeout, handleCookies: true))
        }
    }

    private func installRequestCookies(completion: @escaping () -> Void) {
        var cookies = prepared.webViewCookies
        if let header = prepared.headers.first(where: { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame })?.value,
           let host = prepared.url.host {
            let scopedNames = Set(cookies.map(\.name))
            for part in header.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2 else { continue }
                let name = pair[0].trimmingCharacters(in: .whitespaces)
                guard !scopedNames.contains(name), let cookie = HTTPCookie(properties: [
                    .name: name,
                    .value: pair[1],
                    .domain: host,
                    .path: "/",
                    .secure: prepared.url.scheme == "https" ? "TRUE" : "FALSE"
                ]) else { continue }
                cookies.append(cookie)
            }
        }
        guard !cookies.isEmpty else { completion(); return }
        installedCookies = cookies
        let group = DispatchGroup()
        for cookie in cookies {
            group.enter()
            webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { group.leave() }
        }
        group.notify(queue: .main, execute: completion)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void
    ) {
        if let response = navigationResponse.response as? HTTPURLResponse {
            responseStatus = response.statusCode
            responseHeaders = response.allHeaderFields.reduce(into: [:]) { result, entry in
                result[String(describing: entry.key)] = String(describing: entry.value)
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
        evaluationTask?.cancel()
        evaluationTask = Task { [weak self] in
            guard let self else { return }
            do {
                let defaultDelay = prepared.webJavaScript == nil ? 900 : 0
                let delay = 100 + min(max(prepared.webViewDelayMilliseconds, defaultDelay), 300_000)
                try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                guard !completed else { return }
                if sourcePattern != nil {
                    // Resource sniffing has priority over script output; the
                    // script may start a media/fetch request after load.
                    if let script = prepared.webJavaScript, !script.isEmpty {
                        _ = try await webView.evaluateJavaScript(script)
                    }
                    return
                }
                let script = prepared.webJavaScript.flatMap { $0.isEmpty ? nil : $0 }
                    ?? "document.documentElement.outerHTML"
                for attempt in 0...31 {
                    try Task.checkCancellation()
                    guard !completed else { return }
                    let value = try await webView.evaluateJavaScript(script)
                    if let value, !(value is NSNull) {
                        let body: String
                        if let string = value as? String { body = string }
                        else {
                            body = String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]), as: UTF8.self)
                        }
                        await deliver(body)
                        return
                    }
                    guard attempt < 31 else { throw URLError(.timedOut) }
                    try await Task.sleep(nanoseconds: UInt64(min(attempt + 1, 5) * 200) * 1_000_000)
                }
            } catch {
                guard !Task.isCancelled else { return }
                finish(.failure(error))
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let address = message.body as? String else { return }
        observeResource(address)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation?) {
        if let url = webView.url, !visitedURLs.contains(url) { visitedURLs.append(url) }
        if prepared.webViewHTML == nil, let address = webView.url?.absoluteString { observeResource(address) }
    }

    private func observeResource(_ address: String) {
        guard !completed, !collectingResponse, let pattern = sourcePattern else { return }
        let range = NSRange(address.startIndex..., in: address)
        guard pattern.firstMatch(in: address, range: range)?.range == range else { return }
        collectingResponse = true
        Task { [weak self] in await self?.deliver(address) }
    }

    private func deliver(_ body: String) async {
        guard !completed else { return }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        guard !completed else { return }
        let webViewCookies = SourceBrowserCookies(cookies, for: [prepared.url] + visitedURLs,
                                                  replacing: installedCookies)
        finish(.success(.init(data: Data(body.utf8), statusCode: responseStatus, headers: responseHeaders,
                              finalURL: webView.url ?? prepared.url, requestedCharset: "utf-8",
                              webViewCookies: webViewCookies)))
    }

    // Public WK APIs do not expose every network request. Observe browser
    // resource timing, dispatched fetch/XHR, and media load events, including
    // frames. Native HLS segments, service-worker internals and DRM traffic
    // cannot be promised; a missing match fails explicitly at the deadline.
    private static let resourceObserver = #"""
    (() => {
        const send = value => {
            try { if (value) window.webkit.messageHandlers.legadoResource.postMessage(new URL(String(value), document.baseURI).href); } catch (_) {}
        };
        try {
            new PerformanceObserver(list => list.getEntries().forEach(entry => send(entry.name))).observe({type:'resource', buffered:true});
        } catch (_) {}
        const originalFetch = window.fetch;
        if (originalFetch) window.fetch = function(input, init) {
            const result = originalFetch.apply(this, arguments);
            send(typeof input === 'string' || input instanceof URL ? input : input.url);
            return result;
        };
        const open = XMLHttpRequest.prototype.open, transmit = XMLHttpRequest.prototype.send;
        const addresses = new WeakMap();
        XMLHttpRequest.prototype.open = function(method, url) { const result = open.apply(this, arguments); addresses.set(this, url); return result; };
        XMLHttpRequest.prototype.send = function() { const result = transmit.apply(this, arguments); send(addresses.get(this)); return result; };
        document.addEventListener('loadstart', event => {
            if (event.target instanceof HTMLMediaElement) send(event.target.currentSrc || event.target.src);
        }, true);
        window.addEventListener('load', () => performance.getEntriesByType('resource').forEach(entry => send(entry.name)));
    })();
    """#

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation?, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        finish(.failure(error))
    }

    private func finish(_ result: Result<HTTPResponse, Error>) {
        guard !completed else { return }
        completed = true
        timeoutTask?.cancel()
        evaluationTask?.cancel()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "legadoResource")
        webView.navigationDelegate = nil
        webView.stopLoading()
        continuation?.resume(with: result)
        continuation = nil
    }
}

private extension WKHTTPCookieStore {
    func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            getAllCookies { continuation.resume(returning: $0) }
        }
    }
}
