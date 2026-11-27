import SwiftUI

@MainActor
private final class CacheManagementModel: ObservableObject {
    @Published private(set) var entries = 0
    @Published private(set) var bytes = 0
    @Published private(set) var isWorking = false
    @Published var errorMessage: String?

    private let cache: ChapterContentCache

    init(cache: ChapterContentCache = .live()) { self.cache = cache }

    func load() async {
        do {
            let statistics = try await cache.statistics()
            entries = statistics.entries
            bytes = statistics.bytes
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func clear() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await cache.removeAll()
            entries = 0
            bytes = 0
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct CacheManagementView: View {
    @StateObject private var model = CacheManagementModel()
    @ObservedObject private var downloads = OfflineDownloadCenter.shared

    private var offlineBytes: Int {
        downloads.tasks.reduce(0) { $0 + $1.downloadedBytes }
    }

    var body: some View {
        List {
            Section("章节正文") {
                ReadingLabeledContent("已缓存章节", value: "\(model.entries)")
                ReadingLabeledContent("占用空间", value: ByteCountFormatter.string(fromByteCount: Int64(model.bytes), countStyle: .file))
                Text("阅读网络章节后自动落盘，预加载数量可配置。缓存上限可在“其他设置 → 网络与缓存设置”调整，超限时优先清理最久未读取的章节。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("离线下载") {
                NavigationLink {
                    OfflineDownloadView(center: downloads)
                } label: {
                    HStack {
                        Label("下载任务", systemImage: "arrow.down.circle")
                        Spacer()
                        Text("\(downloads.tasks.count) 本")
                            .foregroundStyle(.secondary)
                    }
                }
                if downloads.tasks.isEmpty {
                    Text("在书籍详情页选择“缓存接下来 10 章”或“缓存剩余章节”后，下载进度会显示在这里。")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(downloads.tasks) { task in
                        NavigationLink {
                            OfflineDownloadTaskView(bookURL: task.id, center: downloads)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(task.bookName)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text(task.statusDescription)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                ProgressView(value: task.progress)
                                    .tint(task.failedCount > 0 ? .orange : ReadingTheme.accent)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    ReadingLabeledContent("离线正文占用", value: ByteCountFormatter.string(fromByteCount: Int64(offlineBytes), countStyle: .file))
                }
            }
            Section {
                Button("清空章节缓存", systemImage: "trash", role: .destructive) {
                    Task {
                        await model.clear()
                        await downloads.cacheCleared()
                    }
                }
                .disabled(model.entries == 0 || model.isWorking || downloads.isRestoring)
            } footer: {
                Text("清空会删除所有已下载的章节正文，并暂停离线下载任务以便重新选择。")
            }
        }
        .navigationTitle("缓存管理")
        .task { await model.load() }
        .overlay { if model.isWorking { ProgressView() } }
        .alert("缓存操作失败", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("好") { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "未知错误")
        }
    }
}
