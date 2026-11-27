import SwiftUI
import UniformTypeIdentifiers

/// Manual backup, restore, and WebDAV sync screen.
///
/// Restores always ask for an explicit overwrite confirmation; the actual
/// database/file replacement happens in ``BackupService`` and the app-level
/// hooks reload every screen afterwards.
struct BackupRestoreView: View {
    @StateObject private var model: BackupRestoreModel
    @State private var isImporting = false
    @State private var pendingDeletion: LocalBackupEntry?
    @State private var pendingRemoteDeletion: WebDAVRemoteFile?
    private enum ActiveSheet: String, Identifiable {
        case preview
        case report
        var id: String { rawValue }
    }

    @State private var activeSheet: ActiveSheet?

    init(
        hooks: BackupRestoreHooks,
        onRestored: (@MainActor (BackupRestoreReport) -> Void)? = nil
    ) {
        _model = StateObject(wrappedValue: BackupRestoreModel(hooks: hooks, onRestored: onRestored))
    }

    var body: some View {
        Form {
            if let message = model.errorMessage {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundColor(.red)
                        .font(.callout)
                }
            }

            scopeSection
            backupSection
            localBackupsSection
            importSection
            webDAVSection
        }
        .navigationTitle("备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(model.isWorking)
        .overlay { if model.isWorking { progressOverlay } }
        .onAppear { model.reloadBackups() }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.zip, .json, .data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first { model.importBackup(from: url) }
            case .failure(let error):
                model.errorMessage = "无法打开文件：\(error.localizedDescription)"
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .preview:
                if let preview = model.preview {
                    BackupPreviewSheet(
                        preview: preview,
                        onRestore: {
                            model.startRestore()
                            activeSheet = nil
                        },
                        onCancel: {
                            model.dismissPreview()
                            activeSheet = nil
                        }
                    )
                }
            case .report:
                if let report = model.report {
                    RestoreReportSheet(report: report, onClose: {
                        model.dismissReport()
                        activeSheet = nil
                    })
                }
            }
        }
        .onReceive(model.$preview) { preview in
            if preview != nil, activeSheet == nil { activeSheet = .preview }
        }
        .onReceive(model.$report) { report in
            if report != nil { activeSheet = .report }
        }
        .confirmationDialog(
            "删除本地备份？",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let entry = pendingDeletion {
                Button("删除 \(entry.name)", role: .destructive) {
                    model.deleteBackup(entry)
                    pendingDeletion = nil
                }
            }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: {
            Text("仅删除备份文件，不会影响当前书架和设置。")
        }
        .confirmationDialog(
            "删除云端备份？",
            isPresented: Binding(
                get: { pendingRemoteDeletion != nil },
                set: { if !$0 { pendingRemoteDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let file = pendingRemoteDeletion {
                Button("删除 \(file.name)", role: .destructive) {
                    model.deleteRemote(file)
                    pendingRemoteDeletion = nil
                }
            }
            Button("取消", role: .cancel) { pendingRemoteDeletion = nil }
        } message: {
            Text("会直接从 WebDAV 服务器删除该文件，无法撤销。")
        }
    }

    // MARK: - Sections

    private var scopeSection: some View {
        Section {
            HStack {
                Text("备份内容")
                Spacer()
                Button("全选") { model.selection = .all }
                    .font(.footnote)
                Button("全不选") { model.selection = BackupSelection(excluded: Set(BackupScope.allCases)) }
                    .font(.footnote)
            }
            ForEach(BackupScope.allCases, id: \.self) { scope in
                Toggle(isOn: Binding(
                    get: { model.selection.includes(scope) },
                    set: { model.selection.set(scope, included: $0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(scope.title)
                        Text(scope.detail)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        } header: {
            Text("选择要包含的数据")
        } footer: {
            Text("无论选择如何，以下内容都不会写入备份：\n" + BackupScope.alwaysExcluded.joined(separator: "\n"))
        }
    }

    private var backupSection: some View {
        Section {
            Button {
                model.createBackup()
            } label: {
                Label("立即备份", systemImage: "arrow.down.doc")
            }
            if let message = model.statusMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("创建备份")
        } footer: {
            Text("备份会保存为 ZIP 文件，包含 manifest.json 与校验和；可在本机保留或上传到 WebDAV。")
        }
    }

    private var localBackupsSection: some View {
        Section {
            if model.backups.isEmpty {
                Text("还没有本地备份")
                    .foregroundColor(.secondary)
            }
            ForEach(model.backups) { entry in
                BackupRow(
                    entry: entry,
                    onRestore: {
                        model.previewBackup(at: entry.url)
                        if model.preview != nil { activeSheet = .preview }
                    },
                    onDelete: { pendingDeletion = entry }
                )
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        pendingDeletion = entry
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("本地备份")
        } footer: {
            Text("恢复前会先校验备份完整性和版本；恢复会覆盖当前书架、书源、规则、书签、笔记、阅读记录及所选设置。")
        }
    }

    private var importSection: some View {
        Section {
            Button {
                isImporting = true
            } label: {
                Label("从文件导入", systemImage: "square.and.arrow.down")
            }
        } header: {
            Text("导入")
        } footer: {
            Text("支持本 App 的 ZIP 备份，也支持 Android 版阅读导出的 JSON 备份（书籍、书源、分组、书签、阅读记录、RSS、规则与部分设置）。")
        }
    }

    private var webDAVSection: some View {
        Section {
            NavigationLink {
                WebDAVBackupView(model: model)
            } label: {
                Label("WebDAV 云备份", systemImage: "cloud")
            }
            if let message = model.webDAVMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("云端")
        } footer: {
            Text("WebDAV 密码保存在钥匙串中，不写入备份文件；可手动上传/下载，也可在每次备份后自动上传。")
        }
    }

    private var progressOverlay: some View {
        VStack(spacing: 10) {
            Text(model.progress?.message ?? "正在处理…")
                .font(.callout)
            if let fraction = model.progress?.fraction {
                ProgressView(value: fraction)
                    .frame(width: 220)
            } else {
                ProgressView()
            }
        }
        .padding(20)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }


}
private struct InfoRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
            Spacer(minLength: 8)
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - Rows

private struct BackupRow: View {
    let entry: LocalBackupEntry
    let onRestore: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(entry.name)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
            Text("\(entry.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(ByteCountFormatter.string(fromByteCount: entry.byteCount, countStyle: .file))")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack(spacing: 16) {
                Button("恢复", action: onRestore)
                    .buttonStyle(.borderless)
                ReadingShareLink(item: entry.url) {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
                Spacer()
                Button(role: .destructive, action: onDelete) {
                    Label("删除", systemImage: "trash")
                }
                .buttonStyle(.borderless)
            }
            .font(.footnote)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Preview

private struct BackupPreviewSheet: View {
    let preview: BackupPreview
    let onRestore: () -> Void
    let onCancel: () -> Void

    @State private var confirming = false

    var body: some View {
        NavigationView {
            List {
                Section("备份信息") {
                    InfoRow(title: "来源", value: preview.kind == .androidJSON ? "Android 阅读备份" : "Legado iOS 备份")
                    InfoRow(title: "创建时间", value: preview.manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                    InfoRow(title: "App 版本", value: preview.manifest.appVersion)
                    InfoRow(title: "文件大小", value: ByteCountFormatter.string(fromByteCount: preview.archiveBytes, countStyle: .file))
                }
                Section("包含内容") {
                    ForEach(preview.manifest.includedScopes, id: \.self) { raw in
                        if let scope = BackupScope(rawValue: raw) {
                            Text(scope.title)
                        } else {
                            Text(raw)
                        }
                    }
                    ForEach(countRows, id: \.0) { item in
                        InfoRow(title: countTitle(item.0), value: "\(item.1)")
                    }
                }
                if !preview.warnings.isEmpty {
                    Section("提示") {
                        ForEach(preview.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "info.circle")
                                .font(.footnote)
                        }
                    }
                }
                Section {
                    Button(role: .destructive) {
                        confirming = true
                    } label: {
                        Label("覆盖并恢复", systemImage: "arrow.counterclockwise")
                    }
                } footer: {
                    Text("恢复会先写入临时数据库，成功后再替换当前数据；失败时会尽量回滚本地文件、规则与设置。")
                }
            }
            .navigationTitle("备份预览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
            .confirmationDialog(
                "恢复会覆盖当前数据",
                isPresented: $confirming,
                titleVisibility: .visible
            ) {
                Button("覆盖并恢复", role: .destructive, action: onRestore)
                Button("取消", role: .cancel) {}
            } message: {
                Text("当前书架、书源、规则、书签、笔记、阅读记录与所选设置会被备份中的内容替换。建议先创建一个当前备份。")
            }
        }
    }

    private var countRows: [(String, Int)] {
        preview.manifest.counts.sorted { $0.key < $1.key }
    }

    private func countTitle(_ key: String) -> String {
        switch key {
        case "book-sources": "书源"
        case "books": "书籍"
        case "chapters": "章节"
        case "book-groups": "分组"
        case "bookmarks": "书签"
        case "read-records": "阅读记录"
        case "book-notes": "笔记"
        case "rss-sources": "RSS 订阅源"
        case "rss-stars": "RSS 收藏"
        case "rss-read-records": "RSS 已读"
        case "replace-rules": "净化规则"
        case "txt-toc-rules": "TXT 目录规则"
        case "http-tts": "HTTP 朗读"
        case "rule-subs": "规则订阅源"
        case "keyboard-assists": "键盘助手"
        case "settings": "设置项"
        default: key
        }
    }
}

// MARK: - Report

private struct RestoreReportSheet: View {
    let report: BackupRestoreReport
    let onClose: () -> Void

    var body: some View {
        NavigationView {
            List {
                Section("恢复结果") {
                    InfoRow(title: "来源创建时间", value: report.manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                    InfoRow(title: "恢复数据表", value: "\(report.restoredTables.count) 张")
                    InfoRow(title: "恢复文件", value: "\(report.restoredFileCount) 个")
                    InfoRow(title: "文件大小", value: ByteCountFormatter.string(fromByteCount: report.restoredBytes, countStyle: .file))
                    InfoRow(title: "设置项", value: "\(report.restoredSettingsCount) 项")
                }
                Section("已恢复") {
                    ForEach(report.restoredTables.map(\.rawValue).sorted(), id: \.self) { raw in
                        Text(raw)
                    }
                }
                if !report.warnings.isEmpty {
                    Section("注意") {
                        ForEach(report.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.circle")
                                .font(.footnote)
                        }
                    }
                }
            }
            .navigationTitle("恢复完成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("好", action: onClose)
                }
            }
        }
    }
}

// MARK: - WebDAV

private struct WebDAVBackupView: View {
    @ObservedObject var model: BackupRestoreModel
    @State private var pendingRemoteDeletion: WebDAVRemoteFile?

    var body: some View {
        Form {
            Section {
                TextField("https://example.com/dav", text: $model.webDAVURL)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .disabled(model.isWebDAVWorking)
                TextField("用户名", text: $model.webDAVUsername)
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    .disabled(model.isWebDAVWorking)
                SecureField("密码", text: $model.webDAVPassword)
                    .textContentType(.password)
                    .disabled(model.isWebDAVWorking)
                TextField("远程目录", text: $model.webDAVDirectory)
                    .autocorrectionDisabled()
                    .disabled(model.isWebDAVWorking)
                Toggle("备份后自动上传", isOn: $model.webDAVAutoUpload)
                    .disabled(model.isWebDAVWorking)
            } header: {
                Text("服务器")
            } footer: {
                Text("密码仅保存在本机钥匙串。远程目录不存在时会自动创建，例如 Legado 或 Legado/backup。")
            }

            Section {
                Button {
                    if model.saveWebDAVConfiguration() != nil {
                        model.webDAVMessage = "已保存"
                    }
                } label: {
                    Label("保存配置", systemImage: "checkmark.circle")
                }
                Button {
                    model.testWebDAVConnection()
                } label: {
                    Label("测试连接并刷新", systemImage: "antenna.radiowaves.left.and.right")
                }
                if let message = model.webDAVMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }

            Section {
                if model.webDAVFiles.isEmpty {
                    Text("还没有远程备份，先上传一个本地备份。")
                        .foregroundColor(.secondary)
                }
                ForEach(model.webDAVFiles) { file in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(file.name)
                            .font(.subheadline)
                            .lineLimit(1)
                        if let size = file.size {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        HStack(spacing: 18) {
                            Button("下载并预览") { model.downloadRemote(file) }
                            Button(role: .destructive) {
                                pendingRemoteDeletion = file
                            } label: {
                                Text("删除")
                            }
                        }
                        .font(.footnote)
                        .buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("远程备份")
            }

            Section("上传本地备份") {
                if model.backups.isEmpty {
                    Text("没有可上传的本地备份")
                        .foregroundColor(.secondary)
                }
                ForEach(model.backups) { entry in
                    Button {
                        model.uploadBackup(entry)
                    } label: {
                        HStack {
                            Text(entry.name)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "arrow.up.circle")
                        }
                    }
                }
            }
        }
        .navigationTitle("WebDAV 云备份")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(model.isWebDAVWorking)
        .overlay {
            if model.isWebDAVWorking {
                ProgressView("正在连接…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .confirmationDialog(
            "删除云端备份？",
            isPresented: Binding(
                get: { pendingRemoteDeletion != nil },
                set: { if !$0 { pendingRemoteDeletion = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let file = pendingRemoteDeletion {
                Button("删除 \(file.name)", role: .destructive) {
                    model.deleteRemote(file)
                    pendingRemoteDeletion = nil
                }
            }
            Button("取消", role: .cancel) { pendingRemoteDeletion = nil }
        }
    }
}
