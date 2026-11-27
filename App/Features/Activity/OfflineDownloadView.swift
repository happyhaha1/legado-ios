import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// Entry point of the download queue: one row per book, swipe to pause or
/// delete, tap for per-chapter detail.
struct OfflineDownloadView: View {
    @ObservedObject var center: OfflineDownloadCenter
    @State private var pendingRemoval: OfflineDownloadTask?

    @MainActor
    init(center: OfflineDownloadCenter = .shared) {
        _center = ObservedObject(wrappedValue: center)
    }

    private var totalCached: Int {
        center.tasks.reduce(0) { $0 + $1.cachedCount }
    }

    private var totalBytes: Int {
        center.tasks.reduce(0) { $0 + $1.downloadedBytes }
    }

    var body: some View {
        Group {
            if center.tasks.isEmpty {
                if center.isReady {
                    ReadingIllustratedEmptyState(
                        artwork: "BookshelfEmptyArtwork",
                        title: "还没有离线下载",
                        message: "在书籍详情页选择“缓存接下来 10 章”或“缓存剩余章节”，章节会按顺序下载并保存在本机",
                        bottomBalance: 96
                    ) {
                        EmptyView()
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                List {
                    Section {
                        ReadingLabeledContent("下载任务", value: "\(center.tasks.count) 本")
                        ReadingLabeledContent("已缓存章节", value: "\(totalCached) 章")
                        ReadingLabeledContent("占用空间", value: ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file))
                    } footer: {
                        Text("已下载的章节正文保存在本机，断网时可直接阅读。任务在下次启动后会自动继续。")
                    }
                    Section("任务") {
                        ForEach(center.tasks) { task in
                            NavigationLink {
                                OfflineDownloadTaskView(bookURL: task.id, center: center)
                            } label: {
                                OfflineDownloadRow(task: task)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("删除", role: .destructive) { pendingRemoval = task }
                                if task.isPaused {
                                    Button("继续") { Task { await center.resume(task) } }
                                        .tint(ReadingTheme.accent)
                                } else {
                                    Button("暂停") { Task { await center.pause(task) } }
                                        .tint(.orange)
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .readingScrollContentBackgroundHidden()
            }
        }
        .navigationTitle("离线下载")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(false)
        .background(ReadingTheme.canvas)
        .alert("删除离线下载", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        )) {
            Button("取消", role: .cancel) { pendingRemoval = nil }
            Button("删除", role: .destructive) {
                guard let task = pendingRemoval else { return }
                pendingRemoval = nil
                Task { await center.remove(task) }
            }
        } message: {
            Text("将同时删除“\(pendingRemoval?.bookName ?? "")”已经下载的章节正文，确定继续吗？")
        }
    }
}

private struct OfflineDownloadRow: View {
    let task: OfflineDownloadTask

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: task.isPaused ? "pause.circle" : (task.isFinished ? "checkmark.circle" : "arrow.down.circle"))
                .font(.system(size: 22))
                .foregroundStyle(task.isFinished ? ReadingTheme.toggleTint : (task.isPaused ? Color.orange : ReadingTheme.accent))
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 5) {
                Text(task.bookName)
                    .font(.headline)
                    .lineLimit(1)
                Text(task.author.isEmpty ? task.statusDescription : "\(task.author) · \(task.statusDescription)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                ProgressView(value: task.progress)
                    .tint(task.failedCount > 0 ? .orange : ReadingTheme.accent)
            }
            Spacer(minLength: 4)
            Text("\(Int((task.progress * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

/// Per-book chapter list with live state, pause/resume, retry and cleanup.
struct OfflineDownloadTaskView: View {
    let bookURL: String
    @ObservedObject var center: OfflineDownloadCenter
    @State private var confirmsRemoval = false

    private var task: OfflineDownloadTask? {
        center.task(for: bookURL)
    }

    var body: some View {
        Group {
            if let task {
                content(task)
            } else {
                ReadingIllustratedEmptyState(
                    artwork: "BookshelfEmptyArtwork",
                    title: "任务已移除",
                    message: "这个离线下载任务不存在，或已经被删除",
                    bottomBalance: 96
                ) {
                    EmptyView()
                }
            }
        }
        .navigationTitle(task?.bookName ?? "离线下载")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(false)
        .background(ReadingTheme.canvas)
        .task { await center.reconcile(bookURL: bookURL) }
        .alert("删除离线下载", isPresented: $confirmsRemoval) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                guard let task else { return }
                Task { await center.remove(task) }
            }
        } message: {
            Text("将同时删除已经下载的章节正文，确定继续吗？")
        }
    }

    private func content(_ task: OfflineDownloadTask) -> some View {
        List {
            Section {
                ReadingLabeledContent("进度", value: "\(task.cachedCount)/\(task.totalCount) 章")
                ReadingLabeledContent("已下载", value: task.formattedBytes)
                if task.failedCount > 0 {
                    ReadingLabeledContent("失败", value: "\(task.failedCount) 章")
                }
                ReadingLabeledContent("状态", value: task.statusDescription)
                if let message = task.firstFailureMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                ProgressView(value: task.progress)
                    .tint(task.failedCount > 0 ? .orange : ReadingTheme.accent)
            }
            Section("章节") {
                ForEach(task.chapters) { record in
                    chapterRow(record)
                }
            }
        }
        .listStyle(.insetGrouped)
        .readingScrollContentBackgroundHidden()
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("下载选项", systemImage: "ellipsis") {
                    if task.isPaused {
                        Button("继续下载", systemImage: "play.fill") {
                            Task { await center.resume(task) }
                        }
                    } else if !task.isFinished {
                        Button("暂停下载", systemImage: "pause.fill") {
                            Task { await center.pause(task) }
                        }
                    }
                    if task.failedCount > 0 {
                        Button("重试失败章节", systemImage: "arrow.clockwise") {
                            Task { await center.retryFailed(task) }
                        }
                    }
                    Button("重新检查缓存", systemImage: "checkmark.circle") {
                        Task { await center.reconcile(bookURL: task.id) }
                    }
                    Divider()
                    Button("删除下载与缓存", systemImage: "trash", role: .destructive) {
                        confirmsRemoval = true
                    }
                }
            }
        }
    }

    private func chapterRow(_ record: OfflineDownloadChapter) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol(for: record.state))
                .font(.system(size: 13))
                .foregroundStyle(color(for: record.state))
                .frame(width: 18)
                .padding(.top, 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.chapter.title)
                    .font(.subheadline)
                    .lineLimit(2)
                if record.state == .failed, let message = record.errorMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                } else if record.state == .cached, record.bytes > 0 {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(record.bytes), countStyle: .file))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text(record.state == .downloading ? "正在下载" : "等待下载")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 1)
    }

    private func symbol(for state: OfflineDownloadChapterState) -> String {
        switch state {
        case .queued: return "clock"
        case .downloading: return "arrow.down.circle"
        case .cached: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private func color(for state: OfflineDownloadChapterState) -> Color {
        switch state {
        case .queued: return .secondary
        case .downloading: return ReadingTheme.accent
        case .cached: return ReadingTheme.toggleTint
        case .failed: return .red
        }
    }
}
