import Foundation
import SwiftUI

/// State and operations behind ``BackupRestoreView``.
///
/// The service performs all archive/database work off the main actor; this
/// model only publishes results and keeps the WebDAV UI state. Restores run in
/// an unstructured task owned by the model so `onRestored` is delivered even
/// when the settings screen is popped by the post-restore root reload.
@MainActor
final class BackupRestoreModel: ObservableObject {
    @Published var selection = BackupSelection.all
    @Published var backups: [LocalBackupEntry] = []
    @Published var isWorking = false
    @Published var progress: BackupProgress?
    @Published var statusMessage: String?
    @Published var errorMessage: String?
    @Published var preview: BackupPreview?
    @Published var report: BackupRestoreReport?

    @Published var webDAVURL = ""
    @Published var webDAVUsername = ""
    @Published var webDAVPassword = ""
    @Published var webDAVDirectory = "Legado"
    @Published var webDAVAutoUpload = false
    @Published var webDAVFiles: [WebDAVRemoteFile] = []
    @Published var isWebDAVWorking = false
    @Published var webDAVMessage: String?

    let hooks: BackupRestoreHooks

    private let paths: BackupPaths
    private let service: BackupService?
    private let serviceError: String?
    private let webDAVClient: WebDAVClient
    private let configurationStore: WebDAVConfigurationStore
    private let credentialStore: any WebDAVCredentialStore
    private let onRestored: (@MainActor (BackupRestoreReport) -> Void)?
    private var workTask: Task<Void, Never>?

    init(
        hooks: BackupRestoreHooks,
        paths: BackupPaths = .applicationDefault(),
        service: BackupService? = nil,
        webDAVClient: WebDAVClient = WebDAVClient(),
        configurationStore: WebDAVConfigurationStore = WebDAVConfigurationStore(),
        credentialStore: any WebDAVCredentialStore = KeychainWebDAVCredentialStore(),
        onRestored: (@MainActor (BackupRestoreReport) -> Void)? = nil
    ) {
        self.hooks = hooks
        self.paths = paths
        self.webDAVClient = webDAVClient
        self.configurationStore = configurationStore
        self.credentialStore = credentialStore
        self.onRestored = onRestored

        if let service {
            self.service = service
            self.serviceError = nil
        } else if let database = try? LegadoDatabase(url: paths.databaseURL) {
            self.service = BackupService(
                paths: paths,
                database: database,
                replaceRules: FileReplaceRuleRepository(fileURL: paths.replaceRulesURL),
                bookNotes: FileBookNoteRepository(
                    fileURL: paths.rootDirectory.appendingPathComponent("book-notes.json")
                )
            )
            self.serviceError = nil
        } else {
            self.service = nil
            self.serviceError = "无法打开书目数据库，备份功能暂不可用。"
        }

        loadWebDAVConfiguration()
        reloadBackups()
    }

    // MARK: - Local backups

    func reloadBackups() {
        guard let service else {
            errorMessage = serviceError
            return
        }
        do {
            backups = try service.availableLocalBackups()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func createBackup() {
        guard !isWorking else { return }
        guard let service else {
            errorMessage = serviceError
            return
        }
        isWorking = true
        statusMessage = nil
        errorMessage = nil
        progress = BackupProgress(phase: .preparing, message: "正在准备备份")
        progressTask(service: service)
    }

    private func progressTask(service: BackupService) {
        let selection = self.selection
        let progress = progressHandler()
        workTask = Task { [self] in
            do {
                let url = try await service.createBackup(selection: selection, progress: progress)
                statusMessage = "备份已保存：\(url.lastPathComponent)"
                reloadBackups()
                await autoUploadIfNeeded(url)
            } catch {
                errorMessage = errorText(error)
            }
            isWorking = false
            self.progress = nil
        }
    }

    func deleteBackup(_ entry: LocalBackupEntry) {
        guard let service else { return }
        do {
            try service.deleteLocalBackup(entry)
            reloadBackups()
            statusMessage = "已删除 \(entry.name)"
        } catch {
            errorMessage = errorText(error)
        }
    }

    func previewBackup(at url: URL) {
        guard let service else {
            errorMessage = serviceError
            return
        }
        do {
            preview = try service.preview(archiveURL: url)
            errorMessage = nil
        } catch {
            errorMessage = errorText(error)
        }
    }

    func importBackup(from url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        do {
            try FileManager.default.createDirectory(at: paths.backupsDirectory, withIntermediateDirectories: true)
            let destination = uniqueDestination(for: url.lastPathComponent)
            try FileManager.default.copyItem(at: url, to: destination)
            reloadBackups()
            previewBackup(at: destination)
        } catch {
            errorMessage = "无法导入文件：\(error.localizedDescription)"
        }
    }

    func startRestore() {
        guard let preview else { return }
        guard let service else {
            errorMessage = serviceError
            return
        }
        guard !isWorking else { return }
        let request = BackupRestoreRequest(
            archiveURL: preview.archiveURL,
            confirmation: .replaceAllData
        )
        isWorking = true
        errorMessage = nil
        statusMessage = nil
        progress = BackupProgress(phase: .preparing, message: "正在准备恢复")
        let hooks = self.hooks
        let progress = progressHandler()
        workTask = Task { [self] in
            do {
                let result = try await service.restore(request, hooks: hooks, progress: progress)
                report = result
                self.preview = nil
                statusMessage = "恢复完成：\(result.restoredTables.count) 张表、\(result.restoredFileCount) 个文件"
                reloadBackups()
                onRestored?(result)
            } catch {
                errorMessage = errorText(error)
            }
            isWorking = false
            self.progress = nil
        }
    }

    func dismissPreview() {
        preview = nil
    }

    func dismissReport() {
        report = nil
    }

    func dismissError() {
        errorMessage = nil
    }

    // MARK: - WebDAV

    private var configuration: WebDAVConfiguration {
        WebDAVConfiguration(
            urlString: webDAVURL,
            username: webDAVUsername,
            remoteDirectory: webDAVDirectory,
            autoUpload: webDAVAutoUpload
        )
    }
    func loadWebDAVConfiguration() {
        guard let stored = configurationStore.configuration else { return }
        webDAVURL = stored.urlString
        webDAVUsername = stored.username
        webDAVDirectory = stored.remoteDirectory
        webDAVAutoUpload = stored.autoUpload
        if let password = try? credentialStore.password(for: stored) {
            webDAVPassword = password ?? ""
        }
    }

    @discardableResult
    func saveWebDAVConfiguration() -> WebDAVConfiguration? {
        do {
            let normalized = try configuration.normalized()
            try configurationStore.save(normalized)
            if !webDAVPassword.isEmpty {
                try credentialStore.setPassword(webDAVPassword, for: normalized)
            }
            return normalized
        } catch {
            webDAVMessage = errorText(error)
            return nil
        }
    }

    func testWebDAVConnection() {
        guard !isWebDAVWorking, let configuration = saveWebDAVConfiguration() else { return }
        isWebDAVWorking = true
        webDAVMessage = nil
        let password = webDAVPassword.isEmpty
            ? (try? credentialStore.password(for: configuration)) ?? nil
            : webDAVPassword
        Task { [self] in
            do {
                _ = try await webDAVClient.testConnection(configuration: configuration, password: password)
                webDAVMessage = "连接成功"
                isWebDAVWorking = false
                listWebDAV(configuration: configuration, password: password)
            } catch {
                webDAVMessage = errorText(error)
                isWebDAVWorking = false
            }
        }
    }

    func listWebDAV() {
        guard !isWebDAVWorking, let configuration = saveWebDAVConfiguration() else { return }
        let password = webDAVPassword.isEmpty
            ? (try? credentialStore.password(for: configuration)) ?? nil
            : webDAVPassword
        listWebDAV(configuration: configuration, password: password)
    }

    private func listWebDAV(configuration: WebDAVConfiguration, password: String?) {
        isWebDAVWorking = true
        Task { [self] in
            do {
                webDAVFiles = try await webDAVClient.list(configuration: configuration, password: password)
                    .filter { !$0.name.isEmpty && $0.name != "/" && $0.size != nil }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                webDAVMessage = webDAVFiles.isEmpty ? "服务器上没有文件" : "已刷新"
            } catch {
                webDAVMessage = errorText(error)
            }
            isWebDAVWorking = false
        }
    }

    func uploadBackup(_ entry: LocalBackupEntry) {
        guard !isWebDAVWorking, let configuration = saveWebDAVConfiguration() else { return }
        let password = webDAVPassword.isEmpty
            ? (try? credentialStore.password(for: configuration)) ?? nil
            : webDAVPassword
        guard let password, !password.isEmpty else {
            webDAVMessage = "请先填写 WebDAV 密码"
            return
        }
        isWebDAVWorking = true
        Task { [self] in
            do {
                let remote = try await webDAVClient.upload(
                    entry.url,
                    configuration: configuration,
                    password: password
                )
                webDAVMessage = "已上传 \(remote.name)"
                do {
                    webDAVFiles = try await webDAVClient.list(configuration: configuration, password: password)
                } catch {
                    // Upload succeeded; leave the previous listing in place.
                }
            } catch {
                webDAVMessage = errorText(error)
            }
            isWebDAVWorking = false
        }
    }

    func downloadRemote(_ file: WebDAVRemoteFile) {
        guard !isWebDAVWorking, let configuration = saveWebDAVConfiguration() else { return }
        let password = webDAVPassword.isEmpty
            ? (try? credentialStore.password(for: configuration)) ?? nil
            : webDAVPassword
        let name = sanitizedFileName(file.name)
        guard !name.isEmpty else {
            webDAVMessage = "服务器文件名无效"
            return
        }
        isWebDAVWorking = true
        Task { [self] in
            do {
                try FileManager.default.createDirectory(at: paths.backupsDirectory, withIntermediateDirectories: true)
                let destination = uniqueDestination(for: name)
                try await webDAVClient.download(
                    file,
                    configuration: configuration,
                    password: password,
                    to: destination
                )
                webDAVMessage = "已下载 \(destination.lastPathComponent)"
                reloadBackups()
                previewBackup(at: destination)
            } catch {
                webDAVMessage = errorText(error)
            }
            isWebDAVWorking = false
        }
    }

    func deleteRemote(_ file: WebDAVRemoteFile) {
        guard !isWebDAVWorking, let configuration = saveWebDAVConfiguration() else { return }
        let password = webDAVPassword.isEmpty
            ? (try? credentialStore.password(for: configuration)) ?? nil
            : webDAVPassword
        isWebDAVWorking = true
        Task { [self] in
            do {
                try await webDAVClient.delete(file, configuration: configuration, password: password)
                webDAVFiles.removeAll { $0.id == file.id }
                webDAVMessage = "已删除 \(file.name)"
            } catch {
                webDAVMessage = errorText(error)
            }
            isWebDAVWorking = false
        }
    }

    // MARK: - Helpers

    private func autoUploadIfNeeded(_ url: URL) async {
        guard let configuration = configurationStore.configuration, configuration.autoUpload else { return }
        guard let password = (try? credentialStore.password(for: configuration)) ?? nil, !password.isEmpty else {
            statusMessage = "备份已保存，但自动上传需要先在 WebDAV 中填写密码。"
            return
        }
        do {
            let remote = try await webDAVClient.upload(url, configuration: configuration, password: password)
            statusMessage = "备份已保存并上传：\(remote.name)"
        } catch {
            statusMessage = "备份已保存，但上传失败：\(error.localizedDescription)"
        }
    }

    private func progressHandler() -> @Sendable (BackupProgress) -> Void {
        { [weak self] value in
            Task { @MainActor [weak self] in
                self?.progress = value
            }
        }
    }

    private func uniqueDestination(for fileName: String) -> URL {
        let name = sanitizedFileName(fileName)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = paths.backupsDirectory.appendingPathComponent(name)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            candidate = paths.backupsDirectory.appendingPathComponent("\(base)-\(index)\(suffix)")
            index += 1
        }
        return candidate
    }

    private func sanitizedFileName(_ name: String) -> String {
        let last = (name as NSString).lastPathComponent
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..",
              !trimmed.contains("/"), !trimmed.contains("\\"), !trimmed.contains("\0") else {
            return ""
        }
        return trimmed
    }

    private func errorText(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
