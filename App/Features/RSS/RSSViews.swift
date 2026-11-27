import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import UIKit
import Photos

struct RSSHomeView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    @State private var searchText = ""
    @State private var selectedGroup: String?
    @State private var showsFiles = false
    @State private var showsTextImport = false
    @State private var pendingDelete: RssSource?
    @State private var queuedPreview: RSSSourceImportPreview?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                shortcutLinks
                readingRecordsLink
                if !availableGroups.isEmpty { groupPicker }
                if filteredSources.isEmpty { emptyState } else { sourceGrid }
                if enabledSources.count < library.sources.count {
                    Text("仅显示已启用的订阅，可在“管理订阅”中启用更多。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(ReadingTheme.canvas)
        .navigationTitle("订阅")
        .searchable(text: $searchText, prompt: "搜索订阅名称或地址")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("导入文件", systemImage: "doc.badge.plus") { showsFiles = true }
                    Button("URL或粘贴JSON", systemImage: "link.badge.plus") { showsTextImport = true }
                    NavigationLink { RSSSourceEditorView() } label: { Label("新建订阅源", systemImage: "plus") }
                } label: {
                    Label("订阅操作", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("rss.menu.actions")
            }
            ToolbarItem(placement: .primaryAction) {
                NavigationLink { RSSSourceManagementView() } label: {
                    Label("管理订阅", systemImage: "slider.horizontal.3")
                }
            }
        }
        .fileImporter(isPresented: $showsFiles, allowedContentTypes: [.json, .text], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { _ = await library.importFiles(urls) }
            case .failure(let error):
                library.errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $showsTextImport, onDismiss: resumeQueuedImport) {
            RSSImportSheet { preview in
                queuedPreview = preview
            }
        }
        .alert("订阅操作失败", isPresented: Binding(
            get: { library.errorMessage != nil },
            set: { if !$0 { library.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { library.errorMessage = nil }
        } message: {
            Text(library.errorMessage ?? "")
        }
        .confirmationDialog("删除订阅", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { source in
            Button("删除「\(source.sourceName)」", role: .destructive) {
                Task { await library.remove(source) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("该订阅及其排序设置将被移除，无法撤销。")
        }
    }

    private func resumeQueuedImport() {
        guard let preview = queuedPreview else { return }
        queuedPreview = nil
        library.pendingImport = preview
    }

    private var enabledSources: [RssSource] { library.sources.filter(\.enabled) }

    private var availableGroups: [String] {
        var seen = Set<String>()
        return enabledSources.flatMap(\.groups).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var filteredSources: [RssSource] {
        enabledSources.filter { source in
            if let group = selectedGroup, !source.groups.contains(group) { return false }
            return searchText.isEmpty
                || source.sourceName.localizedCaseInsensitiveContains(searchText)
                || source.sourceUrl.localizedCaseInsensitiveContains(searchText)
                || source.groups.contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    private var shortcutLinks: some View {
        HStack(spacing: 12) {
            NavigationLink { RuleSubscriptionView() } label: {
                shortcutCard("规则订阅", "自动抓取更新", "bolt.horizontal.circle")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("rss.action.rules")
            NavigationLink { RSSStarListView() } label: {
                shortcutCard("收藏", "\(library.stars.count) 条收藏", "star.circle")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("rss.action.favorites")
        }
    }

    private func shortcutCard(_ title: String, _ subtitle: String, _ icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(ReadingTheme.accent)
                .frame(width: 38, height: 38)
                .background(ReadingTheme.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ReadingTheme.paper, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ReadingTheme.separator))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var readingRecordsLink: some View {
        NavigationLink { RSSRecordListView() } label: {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(ReadingTheme.accent)
                    .accessibilityHidden(true)
                Text("阅读记录").font(.subheadline.weight(.medium)).foregroundStyle(ReadingTheme.ink)
                Spacer(minLength: 8)
                Text("\(library.records.count) 条").font(.caption).foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(ReadingTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(ReadingTheme.separator))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("rss.action.records")
    }

    private var groupPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                groupChip("全部", value: nil)
                ForEach(availableGroups, id: \.self) { group in
                    groupChip(group, value: group)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func groupChip(_ title: String, value: String?) -> some View {
        Button { selectedGroup = value } label: {
            Text(title)
                .font(.subheadline)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .foregroundStyle(selectedGroup == value ? ReadingTheme.onAccent : ReadingTheme.ink)
                .background(
                    selectedGroup == value ? AnyShapeStyle(ReadingTheme.accentFill) : AnyShapeStyle(ReadingTheme.surface),
                    in: Capsule()
                )
                .overlay(Capsule().stroke(ReadingTheme.separator))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedGroup == value ? .isSelected : [])
    }

    private var sourceGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 132), spacing: 12, alignment: .top)], spacing: 12) {
            ForEach(filteredSources) { source in
                sourceCell(source)
            }
        }
    }

    private func sourceCell(_ source: RssSource) -> some View {
        NavigationLink { RSSSourceDestinationView(source: source) } label: {
            VStack(spacing: 8) {
                RSSSourceIconView(source: source, size: 48)
                Text(source.sourceName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(ReadingTheme.ink)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .top)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .top)
            .background(ReadingTheme.paper, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ReadingTheme.separator))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("rss.source." + source.sourceUrl)
        .accessibilityLabel(source.sourceName)
        .contextMenu {
            Button("置顶", systemImage: "arrow.up.to.line") {
                Task { await library.moveToTop(source) }
            }
            NavigationLink { RSSSourceEditorView(source: source) } label: {
                Label("编辑", systemImage: "pencil")
            }
            if let login = source.loginUrl, !login.isEmpty {
                Button("登录", systemImage: "person.crop.circle") {
                    if let url = URL(string: login) { UIApplication.shared.open(url) }
                }
            }
            Button("停用", systemImage: "pause.circle") {
                Task { await library.setEnabled(false, source: source) }
            }
            Button("删除", systemImage: "trash", role: .destructive) {
                pendingDelete = source
            }
        }
    }

    private var emptyState: some View {
        ReadingUnavailableView {
            Label(library.sources.isEmpty ? "没有订阅" : "没有可显示的订阅", systemImage: "dot.radiowaves.left.and.right")
        } description: {
            Text(library.sources.isEmpty
                 ? "尚未导入订阅。可从文件或 URL 导入订阅源，也可以手动新建。"
                 : enabledSources.isEmpty
                 ? "订阅源均已停用，可在“管理订阅”中重新启用。"
                 : "没有匹配的订阅，试试其他关键词或分组。")
        } actions: {
            HStack(spacing: 10) {
                Button("导入文件") { showsFiles = true }
                Button("粘贴或URL导入") { showsTextImport = true }
                NavigationLink("新建订阅源") { RSSSourceEditorView() }
            }
            .readingSecondaryButtonStyle()
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
    }
}

private struct RSSStarListView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    @State private var searchText = ""
    @State private var editingStar: RssStar?
    @State private var confirmsClear = false

    private var filteredStars: [RssStar] {
        library.stars.filter { searchText.isEmpty || $0.title.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            ForEach(filteredStars) { star in
                Group {
                    if let source = library.sources.first(where: { $0.sourceUrl == star.origin }) {
                        NavigationLink { RSSArticleDetailView(article: star.article, source: source) } label: {
                            RSSArticleRow(article: star.article)
                        }
                    } else {
                        RSSArticleRow(article: star.article)
                    }
                }
                .swipeActions(edge: .leading) {
                    Button("编辑", systemImage: "pencil") { editingStar = star }.tint(ReadingTheme.accent)
                }
            }
            .onDelete { offsets in
                let values = offsets.map { filteredStars[$0] }
                Task { for value in values { await library.removeStar(value) } }
            }
        }
        .overlay { if filteredStars.isEmpty { ReadingUnavailableView("没有收藏", systemImage: "star") } }
        .listStyle(.plain)
        .navigationTitle("收藏")
        .searchable(text: $searchText, prompt: "搜索收藏")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !library.stars.isEmpty {
                    Button("清空收藏", systemImage: "trash", role: .destructive) { confirmsClear = true }
                }
            }
        }
        .sheet(item: $editingStar) { value in
            RSSStarEditSheet(star: value, save: { updated in
                Task { await library.saveStar(updated) }
            })
        }
        .confirmationDialog("确定清空全部收藏？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { Task { await library.clearStars() } }
            Button("取消", role: .cancel) {}
        }
    }
}

private struct RSSRecordListView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    @State private var searchText = ""
    @State private var confirmsClear = false

    private var filteredRecords: [RssReadRecord] {
        library.records.filter { searchText.isEmpty || ($0.title ?? "").localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List(filteredRecords) { record in
            if let source = library.sources.first(where: { $0.sourceUrl == record.origin }) {
                NavigationLink { RSSArticleDetailView(article: record.article, source: source) } label: {
                    RSSArticleRow(article: record.article)
                }
            } else {
                RSSArticleRow(article: record.article)
            }
        }
        .overlay { if filteredRecords.isEmpty { ReadingUnavailableView("没有阅读记录", systemImage: "clock") } }
        .listStyle(.plain)
        .navigationTitle("阅读记录")
        .searchable(text: $searchText, prompt: "搜索阅读记录")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !library.records.isEmpty {
                    Button("清空记录", systemImage: "trash", role: .destructive) { confirmsClear = true }
                }
            }
        }
        .confirmationDialog("确定清空全部阅读记录？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { Task { await library.clearRecords() } }
            Button("取消", role: .cancel) {}
        }
    }
}

private struct RSSArticleListView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    let source: RssSource
    @State private var searchKey = ""
    @State private var sorts: [RSSSort] = []
    @State private var selectedSort = 0

    var body: some View {
        VStack(spacing: 0) {
            if sorts.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack { ForEach(Array(sorts.enumerated()), id: \.element.id) { index, sort in
                        Button(sort.name.isEmpty ? "默认" : sort.name) { selectedSort = index; Task { await refresh() } }
                            .readingChoiceButtonStyle(isSelected: selectedSort == index)
                    }}.padding(.horizontal)
                }.padding(.vertical, 6)
            }
            articleCollection
        }
        .overlay { if library.articles.isEmpty, !library.isWorking { ReadingUnavailableView("没有文章", systemImage: "newspaper") } }
        .navigationTitle(source.sourceName)
        .searchable(text: $searchKey, prompt: "源内搜索")
        .onSubmit(of: .search) { Task { await refresh() } }
        .refreshable { await refresh() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button("刷新", systemImage: "arrow.clockwise") { Task { await refresh() } } }
            ToolbarItem(placement: .primaryAction) { NavigationLink { RSSSourceEditorView(source: source) } label: { Label("编辑", systemImage: "pencil") } }
            ToolbarItem(placement: .primaryAction) { NavigationLink { RSSSourceDebugView(source: source) } label: { Label("调试", systemImage: "stethoscope") } }
            ToolbarItem(placement: .bottomBar) {
                Button("加载下一页", systemImage: "arrow.down") {
                    Task { await library.loadMore(source, sortName: activeName, key: searchKey.nilIfEmpty) }
                }.disabled(library.isWorking)
            }
        }
        .task { sorts = await RSSSortResolver().resolve(source); await refresh() }
        .readingTabBarHidden()
    }

    private var activeSort: RSSSort { sorts.indices.contains(selectedSort) ? sorts[selectedSort] : .init(name: "", url: source.sourceUrl) }
    private var activeName: String { searchKey.nilIfEmpty == nil ? activeSort.name : "搜索" }
    private func refresh() async {
        let url = searchKey.nilIfEmpty == nil ? activeSort.url : (source.searchUrl?.nilIfEmpty ?? activeSort.url)
        await library.refresh(source, sortName: activeName, sortURL: url, key: searchKey.nilIfEmpty)
    }

    @ViewBuilder private var articleCollection: some View {
        if source.articleStyle == 0 {
            List(library.articles) { article in
                NavigationLink { RSSArticleDetailView(article: article, source: source) } label: { RSSArticleRow(article: article) }
            }.listStyle(.plain)
        } else {
            ScrollView {
                LazyVGrid(columns: articleColumns, spacing: source.articleStyle == 3 ? 20 : 8) {
                    ForEach(library.articles) { article in
                        NavigationLink { RSSArticleDetailView(article: article, source: source) } label: {
                            RSSArticleCard(article: article, style: source.articleStyle)
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, source.articleStyle == 3 ? 20 : 8).padding(.bottom, 20)
            }.refreshable { await refresh() }
        }
    }

    private var articleColumns: [GridItem] {
        let count = source.articleStyle == 1 ? 1 : (source.articleStyle == 4 ? 3 : 2)
        return Array(repeating: GridItem(.flexible(), spacing: source.articleStyle == 3 ? 20 : 8, alignment: .top), count: count)
    }
}

private struct RSSSourceDestinationView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    @Environment(\.openURL) private var openURL
    let source: RssSource
    @State private var resolvedMode: RSSReadingMode?
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var externalURLText: String?

    private var currentSource: RssSource {
        library.sources.first(where: { $0.sourceUrl == source.sourceUrl }) ?? source
    }

    private var isAvailable: Bool {
        library.sources.contains { $0.sourceUrl == source.sourceUrl }
    }

    var body: some View {
        Group {
            if !isAvailable {
                ReadingUnavailableView("订阅源已删除", systemImage: "newspaper")
            } else if currentSource.singleUrl {
                singleURLBody
            } else if let mode = try? RSSStartPageResolver().resolve(currentSource) {
                RSSStandaloneReaderView(source: currentSource, mode: mode)
            } else {
                RSSArticleListView(source: currentSource)
            }
        }
        .task(id: source.sourceUrl) { await resolveSingleURLIfNeeded() }
    }

    @ViewBuilder
    private var singleURLBody: some View {
        if let mode = resolvedMode {
            RSSStandaloneReaderView(source: currentSource, mode: mode)
        } else if isLoading {
            ProgressView("正在解析订阅地址…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorText {
            retryState(message: errorText, raw: nil)
        } else if let externalURLText {
            retryState(message: "已请求打开外部应用", raw: externalURLText)
        } else {
            ProgressView("正在解析订阅地址…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func retryState(message: String, raw: String?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message)
                .font(.headline)
                .multilineTextAlignment(.center)
            if let raw {
                Text(raw)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }
            HStack(spacing: 12) {
                Button("重试") { Task { await resolveSingleURL(force: true) } }
                    .buttonStyle(.borderedProminent)
                    .tint(ReadingTheme.accent)
                if let raw, let url = URL(string: raw), url.scheme != nil {
                    Button("用其他应用打开") { openURL(url) { _ in } }
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func resolveSingleURLIfNeeded() async {
        guard currentSource.singleUrl,
              resolvedMode == nil,
              errorText == nil,
              externalURLText == nil,
              !isLoading else { return }
        await resolveSingleURL(force: false)
    }

    @MainActor
    private func resolveSingleURL(force: Bool) async {
        if force {
            resolvedMode = nil
            errorText = nil
            externalURLText = nil
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let raw = try await RSSSingleURLResolver().resolve(currentSource)
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
                errorText = "解析到的地址无效：\(raw)"
                return
            }
            if scheme == "http" || scheme == "https" {
                resolvedMode = .web(url: raw)
            } else {
                externalURLText = raw
                openURL(url) { accepted in
                    guard !accepted else { return }
                    Task { @MainActor in errorText = "系统无法打开链接：\(raw)" }
                }
            }
        } catch {
            errorText = error.localizedDescription
        }
    }
}

private struct RSSStandaloneReaderView: View {
    let source: RssSource
    let mode: RSSReadingMode
    @State private var route: RSSNativeRoute?
    var body: some View {
        RSSWebReaderView(mode: mode, source: source, onAction: handle)
            .navigationTitle(source.sourceName).navigationBarTitleDisplayMode(.inline)
            .sheet(item: $route) { route in
                switch route {
                case .photo(let value): RSSPhotoView(value: value, source: source)
                case .search(let value): ReadingNavigationStack { SearchView(initialKeyword: value) }
                case .rss(let article): ReadingNavigationStack { RSSArticleDetailView(article: article, source: source) }
                case .login: ReadingNavigationStack { SourceLoginView(source: source.bookSourceAdapter) }
                case .sort(let value): ReadingNavigationStack { RSSArticleListView(source: value) }
                case .addBook(let value): ReadingNavigationStack { RSSAddBookView(bookURL: value) }
                case .download(let url, let fileName): ReadingNavigationStack { RSSDownloadView(url: url, fileName: fileName, source: source) }
                case .start(let mode): ReadingNavigationStack { RSSStandaloneReaderView(source: source, mode: mode) }
                }
            }
    }
    private func handle(_ action: RSSWebAction) {
        switch action {
        case .showPhoto(let value): route = .photo(value)
        case .searchBook(let key, _): route = .search(key)
        case .addBook(let value): route = .addBook(value)
        case .download(let url, let fileName): route = .download(url: url, fileName: fileName)
        case .open(let name, let url, let title, _):
            switch name.lowercased() {
            case "login": route = .login
            case "search": if let value = title ?? url { route = .search(value) }
            case "sort": var value = source; value.sortUrl = url; route = .sort(value)
            case "rss":
                if let url { route = .rss(.init(origin: source.sourceUrl, sort: "", title: title ?? source.sourceName, link: url)) }
                else if source.singleUrl { route = .start(.web(url: source.sourceUrl)) }
                else if let mode = try? RSSStartPageResolver().resolve(source) { route = .start(mode) }
                else { route = .sort(source) }
            default: if let url, let target = URL(string: url) { UIApplication.shared.open(target) }
            }
        }
    }
}

private struct RSSArticleRow: View {
    let article: RssArticle
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(article.title).font(.headline).foregroundStyle(article.read ? .secondary : .primary)
                if let description = article.description, !description.isEmpty { Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                if let date = article.pubDate, !date.isEmpty { Text(date).font(.caption2).foregroundStyle(.tertiary) }
            }
            Spacer()
            if article.type == 1 { Image(systemName: "photo") }
            else if article.type == 2 { Image(systemName: "play.rectangle") }
        }.padding(.vertical, 3)
    }
}

private struct RSSArticleCard: View {
    let article: RssArticle
    let style: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            articleImage
            Text(article.title)
                .font(style == 1 || style == 3 ? .subheadline.bold() : .caption)
                .foregroundStyle(article.read ? .secondary : .primary)
                .lineLimit(style == 3 ? 9 : 2)
                .padding(.horizontal, style == 1 ? 12 : 6).padding(.top, 10)
            if let date = article.pubDate, !date.isEmpty {
                Text(date).font(.caption2).foregroundStyle(.secondary).lineLimit(style == 3 ? 39 : 1)
                    .padding(.horizontal, style == 1 ? 12 : 6).padding(.top, 8).padding(.bottom, 10)
            } else { Spacer().frame(height: 10) }
        }
        .background(style == 3 ? Color(.secondarySystemBackground) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: style == 3 ? 12 : 0, style: .continuous))
        .overlay { if style == 3 { RoundedRectangle(cornerRadius: 12).stroke(.primary.opacity(0.08)) } }
    }

    @ViewBuilder private var articleImage: some View {
        let height = imageHeight
        if let raw = article.image, let url = URL(string: raw) {
            AsyncImage(url: url) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else if phase.error != nil { placeholder }
                else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }.frame(maxWidth: .infinity).frame(height: height).clipped()
        } else { placeholder.frame(height: height) }
    }

    private var placeholder: some View {
        ZStack { Color(.tertiarySystemFill); Image(systemName: article.type == 2 ? "play.rectangle" : "photo").foregroundStyle(.secondary) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var imageHeight: CGFloat {
        switch style {
        case 1: return 220
        case 2: return 272
        case 4: return 182
        default: return 180
        }
    }
}

private struct RSSArticleDetailView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    let article: RssArticle
    let source: RssSource
    @State private var mode: RSSReadingMode?
    @State private var speechText = ""
    @State private var reloadID = UUID()
    @State private var forceRefresh = false
    @StateObject private var speech = RSSSpeechController()
    @State private var nativeRoute: RSSNativeRoute?

    var body: some View {
        Group {
            if let mode {
                RSSWebReaderView(mode: mode, source: source, onTextChange: { speechText = $0 }, onAction: handleWebAction)
                    .id(reloadID)
            } else {
                ProgressView("正在加载…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("文章")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(library.isStarred(article) ? "取消收藏" : "收藏", systemImage: library.isStarred(article) ? "star.fill" : "star") { Task { await library.toggleStar(article) } }
            }
            ToolbarItem(placement: .primaryAction) {
                if let url = URL(string: article.link) { ReadingShareLink(item: url) }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu("阅读操作", systemImage: "ellipsis.circle") {
                    Button(speech.isSpeaking ? "停止朗读" : "朗读正文", systemImage: speech.isSpeaking ? "stop.fill" : "speaker.wave.2.fill") {
                        speech.isSpeaking ? speech.stop() : speech.speak(speechText)
                    }.disabled(speechText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("刷新", systemImage: "arrow.clockwise") { forceRefresh = true; reloadID = UUID() }
                    if let url = URL(string: article.link) { Link("浏览器打开", destination: url) }
                    if source.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                        NavigationLink { SourceLoginView(source: source.bookSourceAdapter) } label: { Label("源登录", systemImage: "person.badge.key") }
                    }
                    NavigationLink { RSSSourceEditorView(source: source) } label: { Label("编辑源", systemImage: "pencil") }
                    NavigationLink { RSSSourceDebugView(source: source) } label: { Label("调试源", systemImage: "stethoscope") }
                }
            }
        }
        .task(id: "\(article.id):\(reloadID)") {
            mode = nil
            speechText = ""
            speech.stop()
            await library.read(article)
            let loaded = await library.readingMode(for: article, source: source, forceRefresh: forceRefresh)
            guard !Task.isCancelled else { return }
            mode = loaded
        }
        .sheet(item: $nativeRoute) { route in
            switch route {
            case .photo(let value): RSSPhotoView(value: value, source: source)
            case .search(let key): ReadingNavigationStack { SearchView(initialKeyword: key) }
            case .rss(let target): ReadingNavigationStack { RSSArticleDetailView(article: target, source: source) }
            case .login: ReadingNavigationStack { SourceLoginView(source: source.bookSourceAdapter) }
            case .sort(let target): ReadingNavigationStack { RSSArticleListView(source: target) }
            case .addBook(let value): ReadingNavigationStack { RSSAddBookView(bookURL: value) }
            case .download(let url, let fileName): ReadingNavigationStack { RSSDownloadView(url: url, fileName: fileName, source: source) }
            case .start(let value): ReadingNavigationStack { RSSStandaloneReaderView(source: source, mode: value) }
            }
        }
    }

    private func handleWebAction(_ action: RSSWebAction) {
        switch action {
        case .showPhoto(let value): nativeRoute = .photo(value)
        case .searchBook(let key, _): nativeRoute = .search(key)
        case .addBook(let value): nativeRoute = .addBook(value)
        case .open(let name, let url, let title, _):
            switch name.lowercased() {
            case "search": if let key = title ?? url { nativeRoute = .search(key) }
            case "login": nativeRoute = .login
            case "sort":
                var target = source
                if let url {
                    if let title, let data = try? JSONSerialization.data(withJSONObject: [title: url]) { target.sortUrl = String(decoding: data, as: UTF8.self) }
                    else { target.sortUrl = url }
                }
                nativeRoute = .sort(target)
            case "rss":
                if let url { nativeRoute = .rss(.init(origin: source.sourceUrl, sort: "", title: title ?? source.sourceName, link: url)) }
                else if source.singleUrl { nativeRoute = .start(.web(url: source.sourceUrl)) }
                else if let mode = try? RSSStartPageResolver().resolve(source) { nativeRoute = .start(mode) }
                else { nativeRoute = .sort(source) }
            default: if let url, let target = URL(string: url) { UIApplication.shared.open(target) }
            }
        case .download(let url, let fileName): nativeRoute = .download(url: url, fileName: fileName)
        }
    }
}

private enum RSSNativeRoute: Identifiable {
    case photo(String), search(String), rss(RssArticle), login, sort(RssSource), addBook(String), download(url: String, fileName: String), start(RSSReadingMode)
    var id: String {
        switch self {
        case .photo(let value): return "photo:\(value)"
        case .search(let value): return "search:\(value)"
        case .rss(let value): return "rss:\(value.id)"
        case .login: return "login"
        case .sort(let value): return "sort:\(value.sourceUrl):\(value.sortUrl ?? "")"
        case .addBook(let value): return "addBook:\(value)"
        case .download(let url, _): return "download:\(url)"
        case .start(let mode): return "start:\(String(describing: mode))"
        }
    }
}

private struct RSSDownloadView: View {
    @Environment(\.dismiss) private var dismiss
    let url: String
    let fileName: String
    let source: RssSource
    @State private var data = Data()
    @State private var loading = true
    @State private var showsExporter = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 16) {
            if loading { ProgressView("正在下载…") }
            else if let errorMessage { ReadingUnavailableView("下载失败", systemImage: "exclamationmark.arrow.triangle.2.circlepath", description: Text(errorMessage)) }
            else {
                Image(systemName: "doc.badge.arrow.up").font(.system(size: 48)).foregroundStyle(ReadingTheme.accent)
                Text(fileName).font(.headline)
                Text(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)).foregroundStyle(.secondary)
                Button("选择保存位置", systemImage: "folder") { showsExporter = true }.readingProminentButtonStyle()
            }
        }.padding().navigationTitle("文件下载").toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .task(id: url) { await download() }
            .fileExporter(isPresented: $showsExporter, document: RSSBinaryDocument(data: data), contentType: .data, defaultFilename: fileName) { result in if case .failure(let error) = result { errorMessage = error.localizedDescription } }
    }

    private func download() async {
        do {
            guard let target = URL(string: url) else { throw URLError(.badURL) }
            var request = URLRequest(url: target)
            if let headers = try? BookSourceHeaderResolver().resolve(source.bookSourceAdapter) { for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) } }
            let cookie = LegadoCookieStore.shared.cookieHeader(for: url)
            if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
            let (value, response) = try await URLSessionHTTPTransport.shared.download(for: request)
            if let response = response as? HTTPURLResponse, !(200...299).contains(response.statusCode) { throw URLError(.badServerResponse) }
            data = value; loading = false; showsExporter = true
        } catch { errorMessage = error.localizedDescription; loading = false }
    }
}

private struct RSSBinaryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { .init(regularFileWithContents: data) }
}

private struct RSSPhotoToolbar: ViewModifier {
    let canSave: Bool
    let save: () -> Void
    let close: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("保存到照片", systemImage: "square.and.arrow.down", action: save).disabled(!canSave)
                }.sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: close).buttonStyle(.plain)
                }.sharedBackgroundVisibility(.hidden)
            }
        } else {
            content.toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("保存到照片", systemImage: "square.and.arrow.down", action: save).disabled(!canSave)
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成", action: close) }
            }
        }
    }
}

struct RSSPhotoView: View {
    @Environment(\.dismiss) private var dismiss
    let value: String
    let source: RssSource
    @State private var image: UIImage?
    @State private var loading = true
    @State private var message: String?
    var body: some View {
        ReadingNavigationStack {
            GeometryReader { proxy in
                ScrollView([.horizontal, .vertical]) {
                    Group {
                        if let image { Image(uiImage: image).resizable().scaledToFit() }
                        else if loading { ProgressView() }
                        else { ReadingUnavailableView("图片加载失败", systemImage: "photo.badge.exclamationmark") }
                    }.frame(minWidth: proxy.size.width, minHeight: proxy.size.height)
                }
                .background(.black)
                .environment(\.colorScheme, .dark)
                .tint(.white)
            }
            .navigationTitle(source.sourceName).navigationBarTitleDisplayMode(.inline)
            .readingNavigationBarBackground()
            .modifier(RSSPhotoToolbar(canSave: image != nil, save: save, close: { dismiss() }))
            .task(id: value) { await load() }
            .alert("图片", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) { Button("好") { message = nil } } message: { Text(message ?? "") }
        }
        .readingTabBarHidden()
    }

    private func load() async {
        do {
            let data: Data
            if value.lowercased().hasPrefix("data:"), let comma = value.firstIndex(of: ",") {
                let metadata = value[..<comma].lowercased()
                let payload = String(value[value.index(after: comma)...])
                data = metadata.contains(";base64") ? (Data(base64Encoded: payload) ?? Data()) : Data((payload.removingPercentEncoding ?? payload).utf8)
            } else {
                guard let url = URL(string: value) else { throw URLError(.badURL) }
                var request = URLRequest(url: url)
                if let headers = try? BookSourceHeaderResolver().resolve(source.bookSourceAdapter) { for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) } }
                let cookie = LegadoCookieStore.shared.cookieHeader(for: value)
                if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
                (data, _) = try await URLSessionHTTPTransport.shared.download(for: request)
            }
            guard let decoded = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
            image = decoded; loading = false
        } catch { loading = false; message = "加载图片失败：\(error.localizedDescription)" }
    }

    private func save() {
        guard let image else { return }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { DispatchQueue.main.async { message = "没有照片写入权限" }; return }
            PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: image) } completionHandler: { success, error in
                DispatchQueue.main.async { message = success ? "保存成功" : "保存失败：\(error?.localizedDescription ?? "未知错误")" }
            }
        }
    }
}

@MainActor
private final class RSSSpeechController: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var isSpeaking = false
    private let synthesizer = AVSpeechSynthesizer()

    override init() { super.init(); synthesizer.delegate = self }
    func speak(_ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        synthesizer.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: value)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        synthesizer.speak(utterance)
        isSpeaking = true
    }
    func stop() { synthesizer.stopSpeaking(at: .immediate); isSpeaking = false }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { Task { @MainActor in self.isSpeaking = false } }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { Task { @MainActor in self.isSpeaking = false } }
}

private struct RSSImportSheet: View {
    @EnvironmentObject private var library: RSSLibraryModel
    @Environment(\.dismiss) private var dismiss
    let onStaged: (RSSSourceImportPreview) -> Void
    @State private var text = ""
    @State private var isSubmitting = false
    @State private var errorText: String?

    init(onStaged: @escaping (RSSSourceImportPreview) -> Void) {
        self.onStaged = onStaged
    }

    var body: some View {
        ReadingNavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .font(.system(.body, design: .monospaced))
                    .padding()
                Text("支持粘贴 URL、JSON 数组或订阅内容。解析后可确认要导入的候选订阅。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 10)
            }
            .overlay { if isSubmitting { ProgressView().controlSize(.large) } }
            .navigationTitle("导入订阅源")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认导入") { Task { await submit() } }
                        .accessibilityIdentifier("rss.import.entry.confirm")
                        .disabled(isSubmitting || trimmedText.isEmpty)
                }
            }
            .alert("导入失败", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("好", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
        }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    private func submit() async {
        isSubmitting = true
        defer { isSubmitting = false }
        guard await library.importText(text) else {
            errorText = library.errorMessage ?? "未能解析订阅内容，请检查后重试。"
            library.errorMessage = nil
            return
        }
        if let preview = library.pendingImport {
            onStaged(preview)
            library.pendingImport = nil
        }
        dismiss()
    }
}

private struct RSSSourceIconView: View {
    let source: RssSource
    let size: CGFloat

    var body: some View {
        Group {
            if let url = iconURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFit()
                    default:
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .accessibilityHidden(true)
    }

    private var iconURL: URL? {
        let raw = source.sourceIcon.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if let absolute = URL(string: raw),
           let scheme = absolute.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return absolute
        }
        return URL(string: raw, relativeTo: URL(string: source.sourceUrl))?.absoluteURL
    }

    private var fallback: some View {
        Image(systemName: "dot.radiowaves.left.and.right")
            .font(.system(size: size * 0.55, weight: .medium))
            .foregroundStyle(ReadingTheme.accent)
            .frame(width: size, height: size)
            .background(ReadingTheme.accentSoft, in: RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

private struct RSSExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(sources: [RssSource]) {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        data = (try? encoder.encode(sources)) ?? Data("[]".utf8)
    }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct RSSStarEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var value: RssStar
    let save: (RssStar) -> Void
    init(star: RssStar, save: @escaping (RssStar) -> Void) { _value = State(initialValue: star); self.save = save }
    var body: some View {
        ReadingNavigationStack {
            Form {
                TextField("标题", text: $value.title)
                TextField("分组", text: $value.group)
                ReadingLabeledContent("链接", value: value.link).textSelection(.enabled)
            }.navigationTitle("编辑收藏").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save(value); dismiss() }.disabled(value.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
            }
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

struct RSSSourceManagementView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    @State private var searchText = ""
    @State private var selectedGroup: String?
    @State private var isSelecting = false
    @State private var selection = Set<String>()
    @State private var showsGroupManager = false
    @State private var showsGroupAssign = false
    @State private var showsExport = false
    @State private var confirmsBatchDelete = false
    @State private var pendingDelete: RssSource?

    private var groups: [String] {
        var seen = Set<String>()
        return library.sources.flatMap(\.groups).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var filteredSources: [RssSource] {
        library.sources.filter { source in
            if let group = selectedGroup, !source.groups.contains(group) { return false }
            return searchText.isEmpty
                || source.sourceName.localizedCaseInsensitiveContains(searchText)
                || source.sourceUrl.localizedCaseInsensitiveContains(searchText)
                || source.groups.contains { $0.localizedCaseInsensitiveContains(searchText) }
        }
    }

    private var selectedSources: [RssSource] {
        library.sources.filter { selection.contains($0.sourceUrl) }
    }

    var body: some View {
        List {
            if !groups.isEmpty { groupFilterRow }
            Section {
                ForEach(filteredSources) { source in
                    managementRow(source)
                }
                .onDelete(perform: deleteAt)
                .onMove(perform: move)
            } header: {
                Text("\(filteredSources.count) 个订阅")
            } footer: {
                Text("共 \(library.sources.count) 个订阅，\(library.sources.filter(\.enabled).count) 个已启用。")
            }
        }
        .listStyle(.plain)
        .searchable(text: $searchText, prompt: "搜索订阅名称、地址或分组")
        .navigationTitle("订阅源管理")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(isSelecting ? "完成" : "选择") {
                    withAnimation {
                        isSelecting.toggle()
                        selection.removeAll()
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                if !isSelecting { EditButton() }
            }
            ToolbarItem(placement: .primaryAction) {
                if !isSelecting {
                    Menu {
                        NavigationLink { RSSSourceEditorView() } label: {
                            Label("新建订阅源", systemImage: "plus")
                        }
                        Button("分组管理", systemImage: "folder") { showsGroupManager = true }
                    } label: {
                        Label("更多", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting { batchBar }
        }
        .sheet(isPresented: $showsGroupManager) { RSSSubscriptionGroupManagerView() }
        .sheet(isPresented: $showsGroupAssign) {
            RSSGroupAssignSheet(count: selection.count, groups: groups) { name, append in
                showsGroupAssign = false
                let sources = selectedSources
                Task { await library.setGroup(name, sources: sources, append: append) }
            }
        }
        .fileExporter(
            isPresented: $showsExport,
            document: RSSExportDocument(sources: selectedSources),
            contentType: .json,
            defaultFilename: "subscriptions"
        ) { result in
            if case .failure(let error) = result { library.errorMessage = error.localizedDescription }
        }
        .alert("订阅操作失败", isPresented: Binding(
            get: { library.errorMessage != nil },
            set: { if !$0 { library.errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { library.errorMessage = nil }
        } message: {
            Text(library.errorMessage ?? "")
        }
        .confirmationDialog("删除订阅", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { source in
            Button("删除「\(source.sourceName)」", role: .destructive) {
                Task { await library.remove(source) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("该订阅及其排序设置将被移除，无法撤销。")
        }
        .confirmationDialog("删除所选订阅？", isPresented: $confirmsBatchDelete, titleVisibility: .visible) {
            Button("删除 \(selection.count) 个订阅", role: .destructive) { batchDelete() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后无法恢复。")
        }
    }

    private var groupFilterRow: some View {
        Section {
            Menu {
                Button("全部分组") { selectedGroup = nil }
                ForEach(groups, id: \.self) { group in
                    Button(group) { selectedGroup = group }
                }
            } label: {
                HStack {
                    Label("分组筛选", systemImage: "line.3.horizontal.decrease.circle")
                    Spacer()
                    Text(selectedGroup ?? "全部").foregroundStyle(.secondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    @ViewBuilder
    private func managementRow(_ source: RssSource) -> some View {
        let current = library.sources.first(where: { $0.sourceUrl == source.sourceUrl }) ?? source
        if isSelecting {
            Button { toggle(current) } label: {
                HStack(spacing: 12) {
                    Image(systemName: selection.contains(current.sourceUrl) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selection.contains(current.sourceUrl) ? ReadingTheme.accent : .secondary)
                        .accessibilityHidden(true)
                    rowContent(current)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("rss.manage.source." + current.sourceUrl)
        } else {
            HStack(spacing: 12) {
                NavigationLink { RSSSourceEditorView(source: current) } label: { rowContent(current) }
                Toggle("启用", isOn: enabledBinding(for: current))
                    .labelsHidden()
            }
            .swipeActions {
                Button("删除", role: .destructive) { pendingDelete = current }
            }
            .contextMenu {
                Button("置顶", systemImage: "arrow.up.to.line") {
                    Task { await library.moveToTop(current) }
                }
                NavigationLink { RSSSourceEditorView(source: current) } label: {
                    Label("编辑", systemImage: "pencil")
                }
                Button("删除", systemImage: "trash", role: .destructive) { pendingDelete = current }
            }
        }
    }

    private func rowContent(_ source: RssSource) -> some View {
        HStack(spacing: 10) {
            RSSSourceIconView(source: source, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.sourceName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(ReadingTheme.ink)
                    .lineLimit(1)
                Text(source.groups.isEmpty ? "未分组" : source.groups.joined(separator: " / "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(source.sourceUrl)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !source.enabled {
                Text("停用").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(source.sourceName)
    }

    private func enabledBinding(for source: RssSource) -> Binding<Bool> {
        Binding(
            get: { library.sources.first(where: { $0.sourceUrl == source.sourceUrl })?.enabled ?? source.enabled },
            set: { value in Task { await library.setEnabled(value, source: source) } }
        )
    }

    private var batchBar: some View {
        VStack(spacing: 10) {
            HStack {
                Text("已选择 \(selection.count) 项").font(.subheadline.weight(.medium))
                Spacer()
                Button(selection.count == library.sources.count ? "取消全选" : "全选") { toggleSelectAll() }
                    .font(.subheadline)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button("启用") { applyEnabled(true) }
                    Button("停用") { applyEnabled(false) }
                    Button("分组") { showsGroupAssign = true }
                    Button("导出") { showsExport = true }
                    Button("删除", role: .destructive) { confirmsBatchDelete = true }
                }
                .buttonStyle(.bordered)
                .disabled(selection.isEmpty)
            }
        }
        .padding(12)
        .background(.regularMaterial)
    }

    private func toggle(_ source: RssSource) {
        if selection.contains(source.sourceUrl) {
            selection.remove(source.sourceUrl)
        } else {
            selection.insert(source.sourceUrl)
        }
    }

    private func toggleSelectAll() {
        if selection.count == library.sources.count {
            selection.removeAll()
        } else {
            selection = Set(library.sources.map(\.sourceUrl))
        }
    }

    private func applyEnabled(_ enabled: Bool) {
        let sources = selectedSources
        Task { await library.setEnabled(enabled, sources: sources) }
    }

    private func deleteAt(_ offsets: IndexSet) {
        if let first = offsets.first, filteredSources.indices.contains(first) {
            pendingDelete = filteredSources[first]
        }
    }

    private func move(from source: IndexSet, to destination: Int) {
        guard searchText.isEmpty, selectedGroup == nil else { return }
        Task { await library.moveSources(from: source, to: destination) }
    }

    private func batchDelete() {
        let sources = selectedSources
        selection.removeAll()
        isSelecting = false
        Task { await library.remove(sources: sources) }
    }
}

private struct RSSGroupAssignSheet: View {
    @Environment(\.dismiss) private var dismiss
    let count: Int
    let groups: [String]
    let onApply: (String, Bool) -> Void
    @State private var name = ""
    @State private var append = true

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section("已选择 \(count) 个订阅") {
                    TextField("分组名称（多个用逗号分隔）", text: $name)
                    Toggle("附加到原分组", isOn: $append)
                }
                if !groups.isEmpty {
                    Section("已有分组") {
                        ForEach(groups, id: \.self) { group in
                            Button { name = group } label: {
                                HStack {
                                    Label(group, systemImage: "folder")
                                    Spacer()
                                    if name == group {
                                        Image(systemName: "checkmark").foregroundStyle(ReadingTheme.accent)
                                    }
                                }
                            }
                            .foregroundStyle(ReadingTheme.ink)
                        }
                    }
                }
            }
            .navigationTitle("批量分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("应用") {
                        onApply(trimmedName, append)
                        dismiss()
                    }
                    .disabled(trimmedName.isEmpty || count == 0)
                }
            }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct RSSSubscriptionGroupManagerView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    @Environment(\.dismiss) private var dismiss
    @State private var renaming: String?
    @State private var renamedValue = ""
    @State private var pendingDelete: String?

    private var groups: [String] {
        var seen = Set<String>()
        return library.sources.flatMap(\.groups).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func sources(in group: String) -> [RssSource] {
        library.sources.filter { $0.groups.contains(group) }
    }

    var body: some View {
        ReadingNavigationStack {
            List {
                Section {
                    if groups.isEmpty {
                        Text("还没有分组。可在订阅编辑页填写分组。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(groups, id: \.self) { group in
                        HStack {
                            Label(group, systemImage: "folder.fill")
                            Spacer()
                            Text("\(sources(in: group).count) 个订阅")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Menu {
                                Button("重命名", systemImage: "pencil") {
                                    renaming = group
                                    renamedValue = group
                                }
                                Button("删除分组", systemImage: "trash", role: .destructive) {
                                    pendingDelete = group
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("\(group)分组操作")
                        }
                    }
                } header: {
                    Text("订阅分组")
                } footer: {
                    Text("删除分组只会移除订阅上的分组标记，不会删除订阅。")
                }
            }
            .navigationTitle("分组管理")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .alert("重命名分组", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("分组名称", text: $renamedValue)
                Button("取消", role: .cancel) { renaming = nil }
                Button("保存") {
                    if let old = renaming { rename(old, to: renamedValue) }
                    renaming = nil
                }
            }
            .confirmationDialog("删除分组", isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ), presenting: pendingDelete) { group in
                Button("删除「\(group)」", role: .destructive) {
                    deleteGroup(group)
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            } message: { group in
                Text("将从订阅中移除「\(group)」分组标记，不会删除订阅。")
            }
        }
    }

    private func rename(_ old: String, to raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != old else { return }
        let affected = sources(in: old)
        Task {
            for source in affected {
                var updated = source.groups.map { $0 == old ? value : $0 }
                var seen = Set<String>()
                updated = updated.filter { seen.insert($0).inserted }
                await library.setGroup(updated.joined(separator: ","), sources: [source], append: false)
            }
        }
    }

    private func deleteGroup(_ group: String) {
        let affected = sources(in: group)
        Task {
            for source in affected {
                let remaining = source.groups.filter { $0 != group }
                await library.setGroup(remaining.joined(separator: ","), sources: [source], append: false)
            }
        }
    }
}

struct RSSImportConfirmationView: View {
    @EnvironmentObject private var library: RSSLibraryModel
    let preview: RSSSourceImportPreview
    @State private var selectedURLs = Set<String>()
    @State private var defaultSelectedURLs = Set<String>()
    @State private var didApplyDefaultSelection = false
    @State private var options = RSSSourceImportOptions()
    @State private var isSubmitting = false
    @State private var errorText: String?

    init(preview: RSSSourceImportPreview) {
        self.preview = preview
    }

    private var existingGroupNames: [String] {
        var seen = Set<String>()
        return library.sources.flatMap(\.groups).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private var existingURLs: Set<String> {
        Set(library.sources.map(\.sourceUrl))
    }

    private func applyDefaultSelectionIfNeeded() {
        guard !didApplyDefaultSelection else { return }
        didApplyDefaultSelection = true
        let flags = RSSSourceImporter().defaultSelection(incoming: preview.sources, existing: library.sources)
        let defaults = zip(preview.sources, flags).compactMap { source, selected in
            selected ? source.sourceUrl : nil
        }
        defaultSelectedURLs = Set(defaults)
        selectedURLs = Set(defaults)
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    HStack(spacing: 18) {
                        Button("全选") {
                            selectedURLs = Set(preview.sources.map(\.sourceUrl))
                        }
                        .accessibilityIdentifier("rss.import.selectAll")
                        Button("不选") {
                            selectedURLs.removeAll()
                        }
                        .accessibilityIdentifier("rss.import.selectNone")
                    }
                    .buttonStyle(.borderless)
                    ForEach(preview.sources) { source in
                        previewRow(source)
                    }
                } header: {
                    Text("\(selectedURLs.count) / \(preview.sources.count) 个订阅源")
                } footer: {
                    Text("未勾选的订阅不会导入。相同地址的订阅源会根据下方设置更新。")
                }

                Section("导入设置") {
                    Toggle("保留源名称", isOn: $options.keepName)
                    Toggle("保留分组", isOn: $options.keepGroup)
                    Toggle("保留启用状态", isOn: $options.keepEnabled)
                    TextField("追加分组", text: $options.group)
                    Toggle("附加到已有分组", isOn: $options.appendGroup)
                        .disabled(trimmedGroup.isEmpty)
                    if !trimmedGroup.isEmpty && !existingGroupNames.isEmpty {
                        Text("已有分组：\(existingGroupNames.joined(separator: "、"))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onAppear { applyDefaultSelectionIfNeeded() }
            .navigationTitle("导入订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        library.pendingImport = nil
                    }
                    .accessibilityIdentifier("rss.import.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSubmitting {
                        ProgressView()
                    } else {
                        Button("导入") {
                            Task { await confirm() }
                        }
                        .disabled(selectedURLs.isEmpty)
                        .accessibilityIdentifier("rss.import.confirm")
                    }
                }
            }
            .alert("导入失败", isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            )) {
                Button("好", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
        }
    }

    private var trimmedGroup: String {
        options.group.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func previewRow(_ source: RssSource) -> some View {
        Button { toggle(source) } label: {
            HStack(spacing: 10) {
                RSSSourceIconView(source: source, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.sourceName)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(ReadingTheme.ink)
                        .lineLimit(2)
                    Text(source.groups.isEmpty ? "未分组" : source.groups.joined(separator: " / "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(source.sourceUrl)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(rowStatus(source))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(rowStatusColor(source))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(rowStatusColor(source).opacity(0.12), in: Capsule())
                Image(systemName: selectedURLs.contains(source.sourceUrl) ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selectedURLs.contains(source.sourceUrl) ? ReadingTheme.accent : .secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("rss.import.preview." + source.sourceUrl)
    }

    private func rowStatus(_ source: RssSource) -> String {
        if !existingURLs.contains(source.sourceUrl) { return "新建" }
        return defaultSelectedURLs.contains(source.sourceUrl) ? "更新" : "已存在"
    }

    private func rowStatusColor(_ source: RssSource) -> Color {
        switch rowStatus(source) {
        case "新建": return ReadingTheme.accent
        case "更新": return .orange
        default: return .secondary
        }
    }
    private func toggle(_ source: RssSource) {
        if selectedURLs.contains(source.sourceUrl) {
            selectedURLs.remove(source.sourceUrl)
        } else {
            selectedURLs.insert(source.sourceUrl)
        }
    }

    @MainActor
    private func confirm() async {
        guard !isSubmitting else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        let imported = await library.confirmImport(selectedURLs: selectedURLs, options: options)
        if !imported {
            errorText = library.errorMessage ?? "导入失败，请检查订阅内容后重试。"
        }
    }
}
