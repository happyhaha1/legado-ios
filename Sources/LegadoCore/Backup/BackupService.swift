import Foundation

/// Creates and restores Legado backups.
///
/// Restores are logical, not file-level: the live database file is kept and
/// overwritten through SQLite's online backup API, so open readers/models see
/// the new rows after `BackupRestoreHooks.reloadAfterRestore()` without the
/// app having to close and reopen the database handle.
///
/// Ordering on restore:
/// 1. validate every payload (no writes),
/// 2. `prepareForRestore` (quiesce models),
/// 3. snapshot the live DB into a staging DB,
/// 4. install local files/fonts/background (reversible),
/// 5. apply archived tables to the staging DB,
/// 6. apply replace rules + selected settings (reversible),
/// 7. copy staging -> live DB in one transaction,
/// 8. `reloadAfterRestore`, `finishRestore`.
public final class BackupService: @unchecked Sendable {
    private let paths: BackupPaths
    private let database: LegadoDatabase
    private let databaseURL: URL
    private let replaceRules: any ReplaceRuleRepository
    private let settings: any BackupSettingsPlatform
    private let appVersion: String
    private let limits: BackupLimits
    private let bookNotes: any BookNoteRepository
    private let fileManager: FileManager

    public init(
        paths: BackupPaths = .applicationDefault(),
        database: LegadoDatabase,
        databaseURL: URL? = nil,
        replaceRules: any ReplaceRuleRepository,
        bookNotes: any BookNoteRepository,
        settings: any BackupSettingsPlatform = UserDefaults.standard,
        appVersion: String = BackupService.defaultAppVersion,
        limits: BackupLimits = .standard,
        fileManager: FileManager = .default
    ) {
        self.paths = paths
        self.database = database
        self.databaseURL = databaseURL ?? paths.databaseURL
        self.replaceRules = replaceRules
        self.bookNotes = bookNotes
        self.settings = settings
        self.appVersion = appVersion
        self.limits = limits
        self.fileManager = fileManager
    }

    public static var defaultAppVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        if let build = info?["CFBundleVersion"] as? String, !build.isEmpty, build != version {
            return "\(version) (\(build))"
        }
        return version
    }

    // MARK: - Local backups

    public func availableLocalBackups() throws -> [LocalBackupEntry] {
        try ensureBackupsDirectory()
        let urls = try fileManager.contentsOfDirectory(
            at: paths.backupsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        return urls
            .filter { ["zip", "json"].contains($0.pathExtension.lowercased()) }
            .compactMap { url -> LocalBackupEntry? in
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      values.isRegularFile == true else { return nil }
                return LocalBackupEntry(
                    url: url,
                    createdAt: values.contentModificationDate ?? Date.distantPast,
                    byteCount: Int64(values.fileSize ?? 0)
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func deleteLocalBackup(_ entry: LocalBackupEntry) throws {
        let directory = paths.backupsDirectory.standardizedFileURL
        let url = entry.url.standardizedFileURL
        guard url.deletingLastPathComponent() == directory else {
            throw BackupError.invalidLocalFile(entry.url.lastPathComponent)
        }
        guard fileManager.fileExists(atPath: url.path) else {
            throw BackupError.fileNotFound(url.path)
        }
        try fileManager.removeItem(at: url)
    }

    public func defaultBackupURL(now: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = "legado-backup-\(formatter.string(from: now))-\(UUID().uuidString.prefix(8))"
        var candidate = paths.backupsDirectory.appendingPathComponent("\(base).zip")
        var index = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = paths.backupsDirectory.appendingPathComponent("\(base)-\(index).zip")
            index += 1
        }
        return candidate
    }

    // MARK: - Backup

    @discardableResult
    public func createBackup(
        selection: BackupSelection = .all,
        to destination: URL? = nil,
        progress: (@Sendable (BackupProgress) -> Void)? = nil
    ) async throws -> URL {
        guard !selection.includedScopes.isEmpty else { throw BackupError.nothingToRestore }
        try ensureBackupsDirectory()
        let archiveURL = destination ?? defaultBackupURL()
        progress?(BackupProgress(phase: .preparing, message: "正在读取数据"))
        // Read every table from one SQLite online-backup snapshot so the
        // archive cannot mix rows from different moments.
        var snapshotDirectory: URL?
        defer {
            if let snapshotDirectory { removeWorkDirectory(snapshotDirectory) }
        }
        let snapshotDatabase: LegadoDatabase
        if fileManager.fileExists(atPath: databaseURL.path) {
            let directory = paths.workDirectory
                .appendingPathComponent("backup-\(UUID().uuidString)", isDirectory: true)
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                let snapshotURL = directory.appendingPathComponent("snapshot.sqlite3")
                try SQLiteBackup.copy(from: databaseURL, to: snapshotURL)
                snapshotDatabase = try LegadoDatabase(url: snapshotURL)
                snapshotDirectory = directory
            } catch {
                throw BackupError.databaseFailure(error.localizedDescription)
            }
        } else {
            snapshotDatabase = database
        }

        var payloads: [String: Data] = [:]
        var counts: [String: Int] = [:]
        var files: [BackupArchiveWriter.FileItem] = []
        var notes: [String] = []

        func encode<T: Encodable>(_ value: T, table: BackupTable, count: Int) throws {
            payloads[table.entryPath] = try BackupJSON.encode(value)
            counts[table.rawValue] = count
        }

        // Books are loaded even when only chapters are selected.
        var rawBooks: [Book] = []
        if selection.includes(.bookshelf) || selection.includes(.chapters) {
            rawBooks = try await snapshotDatabase.loadBooks()
        }

        if selection.includes(.bookSources) {
            let values = try await snapshotDatabase.loadBookSources()
            try encode(values, table: .bookSources, count: values.count)
        }

        if selection.includes(.bookshelf) {
            var books = rawBooks
            for index in books.indices {
                LocalBookRelocation.tokenize(book: &books[index], localBooksDirectory: paths.localBooksDirectory)
            }
            try encode(books, table: .books, count: books.count)
        }

        if selection.includes(.chapters) {
            var chapters: [BookChapter] = []
            for book in rawBooks {
                var list = try await snapshotDatabase.loadChapters(bookURL: book.bookUrl)
                for index in list.indices {
                    LocalBookRelocation.tokenize(chapter: &list[index], localBooksDirectory: paths.localBooksDirectory)
                }
                chapters.append(contentsOf: list)
            }
            try encode(chapters, table: .chapters, count: chapters.count)
        }

        if selection.includes(.bookGroups) {
            let values = try await snapshotDatabase.loadBookGroups()
            try encode(values, table: .bookGroups, count: values.count)
        }
        if selection.includes(.bookmarks) {
            let values = try await snapshotDatabase.loadBookmarks()
            try encode(values, table: .bookmarks, count: values.count)
        }
        if selection.includes(.readRecords) {
            let values = try await snapshotDatabase.loadReadRecords()
            try encode(values, table: .readRecords, count: values.count)
        }

        if selection.includes(.rss) {
            let sources = try await snapshotDatabase.loadRssSources()
            let stars = try await snapshotDatabase.loadRssStars()
            let records = try await snapshotDatabase.loadRssReadRecords()
            try encode(sources, table: .rssSources, count: sources.count)
            try encode(stars, table: .rssStars, count: stars.count)
            try encode(records, table: .rssReadRecords, count: records.count)
        }

        if selection.includes(.replaceRules) {
            let values = try await replaceRules.load()
            try encode(values, table: .replaceRules, count: values.count)
        }
        if selection.includes(.txtTocRules) {
            let values = try await snapshotDatabase.loadTxtTocRules()
            try encode(values, table: .txtTocRules, count: values.count)
        }
        if selection.includes(.otherRules) {
            let httpTTS = try await snapshotDatabase.loadHttpTTS()
            let ruleSubs = try await snapshotDatabase.loadRuleSubs()
            let assists = try await snapshotDatabase.loadKeyboardAssists()
            try encode(httpTTS, table: .httpTTS, count: httpTTS.count)
            try encode(ruleSubs, table: .ruleSubs, count: ruleSubs.count)
            try encode(assists, table: .keyboardAssists, count: assists.count)
        }
        if selection.includes(.bookNotes) {
            var values = try await bookNotes.loadNotes()
            tokenize(notes: &values)
            try encode(values, table: .bookNotes, count: values.count)
        }
        if selection.includes(.settings) {
            let snapshot = BackupSettingsCodec.capture(from: settings)
            notes.append(contentsOf: snapshot.warnings)
            try encode(snapshot, table: .settings, count: snapshot.count)
        }

        progress?(BackupProgress(phase: .collectingData, message: "正在收集本地文件"))
        if selection.includes(.localBooks) {
            files.append(contentsOf: regularFiles(
                in: paths.localBooksDirectory,
                archivePrefix: BackupPaths.Archive.localBooks
            ))
        }
        if selection.includes(.readerBackground),
           fileManager.fileExists(atPath: paths.readerBackgroundURL.path) {
            files.append(BackupArchiveWriter.FileItem(
                archivePath: BackupPaths.Archive.readerBackground,
                sourceURL: paths.readerBackgroundURL
            ))
        }
        if selection.includes(.readerFonts) {
            files.append(contentsOf: regularFiles(
                in: paths.fontsDirectory,
                archivePrefix: BackupPaths.Archive.fonts
            ))
        }
        if let snapshotDirectory, !files.isEmpty {
            do {
                files = try stageFiles(files, in: snapshotDirectory)
            } catch {
                throw BackupError.writeFailure(error.localizedDescription)
            }
        }

        let manifest = BackupManifest(
            appVersion: appVersion,
            schemaVersion: Int(LegadoDatabase.schemaVersion),
            counts: counts,
            includedScopes: selection.includedScopes.map(\.rawValue),
            excludedScopes: BackupScope.allCases.filter { !selection.includes($0) }.map(\.rawValue),
            notes: notes
        )

        progress?(BackupProgress(phase: .writingArchive, message: "正在写入备份"))
        let temporaryURL = archiveURL
            .deletingLastPathComponent()
            .appendingPathComponent(".\(archiveURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            _ = try BackupArchiveWriter.write(
                json: payloads,
                files: files,
                manifest: manifest,
                to: temporaryURL,
                limits: limits,
                progress: { completed, total in
                    progress?(BackupProgress(
                        phase: .writingArchive,
                        completed: completed,
                        total: total,
                        message: "正在写入备份"
                    ))
                }
            )
            try publishArchive(temporaryURL, to: archiveURL)
            progress?(BackupProgress(phase: .finished, message: "备份完成"))
            return archiveURL
        } catch {
            var cleanupFailure: String?
            if fileManager.fileExists(atPath: temporaryURL.path) {
                do {
                    try fileManager.removeItem(at: temporaryURL)
                } catch {
                    cleanupFailure = "临时文件清理失败：\(error.localizedDescription)，文件位于 \(temporaryURL.path)"
                }
            }
            if let cleanupFailure {
                throw BackupError.writeFailure("\(error.localizedDescription)；\(cleanupFailure)")
            }
            if let error = error as? BackupError {
                throw error
            }
            throw BackupError.writeFailure(error.localizedDescription)
        }
    }

    /// Publishes a fully written archive only after every byte succeeded. The
    /// destination (including a previously existing backup at the same path)
    /// is left untouched if `BackupArchiveWriter.write` fails.
    private func publishArchive(_ temporaryURL: URL, to destination: URL) throws {
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(
                destination,
                withItemAt: temporaryURL,
                backupItemName: nil,
                options: []
            )
        } else {
            try fileManager.moveItem(at: temporaryURL, to: destination)
        }
    }

    // MARK: - Preview

    public func preview(archiveURL: URL) throws -> BackupPreview {
        let archiveBytes = try BackupArchiveReader.validateArchiveFile(archiveURL, limits: limits)
        if try isAndroidJSONBackup(archiveURL) {
            let data = try Data(contentsOf: archiveURL, options: [.mappedIfSafe])
            guard Int64(data.count) <= limits.maximumArchiveBytes else {
                throw BackupError.archiveTooLarge(bytes: Int64(data.count), limit: limits.maximumArchiveBytes)
            }
            let result = try AndroidBackupImport.parse(data, appVersion: appVersion)
            var warnings = result.warnings
            warnings.append("将恢复 Android 备份中的书源、书架与规则；本地文件、字体和设置不会导入")
            return BackupPreview(
                kind: .androidJSON,
                archiveURL: archiveURL,
                manifest: result.manifest,
                archiveBytes: archiveBytes,
                warnings: warnings
            )
        }

        let (manifest, bytes) = try BackupArchiveReader.preview(archiveURL, limits: limits)
        return BackupPreview(
            kind: .nativeArchive,
            archiveURL: archiveURL,
            manifest: manifest,
            archiveBytes: bytes,
            warnings: previewWarnings(manifest)
        )
    }

    // MARK: - Restore

    public func restore(
        _ request: BackupRestoreRequest,
        hooks: BackupRestoreHooks,
        progress: (@Sendable (BackupProgress) -> Void)? = nil
    ) async throws -> BackupRestoreReport {
        _ = request.confirmation // type-level acknowledgement of replacement

        progress?(BackupProgress(phase: .preparing, message: "正在校验备份"))
        try Task.checkCancellation()
        let archiveURL = request.archiveURL

        var workDirectory: URL?
        var extracted: ExtractedBackup?
        var tables: [BackupTable: Data] = [:]
        var manifest: BackupManifest
        var warnings: [String] = []
        var preserveWorkDirectory = false
        defer {
            if let workDirectory, !preserveWorkDirectory {
                removeWorkDirectory(workDirectory)
            }
        }

        if try isAndroidJSONBackup(archiveURL) {
            let data = try Data(contentsOf: archiveURL, options: [.mappedIfSafe])
            guard Int64(data.count) <= limits.maximumArchiveBytes else {
                throw BackupError.archiveTooLarge(bytes: Int64(data.count), limit: limits.maximumArchiveBytes)
            }
            let result = try AndroidBackupImport.parse(data, appVersion: appVersion)
            tables = result.tables
            manifest = result.manifest
            warnings = result.warnings
        } else {
            let directory = paths.workDirectory
                .appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
            workDirectory = directory

            progress?(BackupProgress(phase: .readingArchive, message: "正在解压备份"))
            let backup = try BackupArchiveReader.extract(
                archiveURL,
                to: directory,
                limits: limits,
                progress: { completed, total in
                    progress?(BackupProgress(
                        phase: .readingArchive,
                        completed: completed,
                        total: total,
                        message: "正在解压备份"
                    ))
                }
            )
            extracted = backup
            manifest = backup.manifest
            warnings = previewWarnings(manifest)
            for table in BackupTable.allCases {
                if !manifest.includedScopes.isEmpty, !manifest.includes(scope: table.scope) { continue }
                if let data = try backup.data(for: table) {
                    tables[table] = data
                }
            }
            if tables.isEmpty {
                let fileEntries = manifest.entries.contains { $0.kind == .file }
                if manifest.includedScopes.isEmpty, !fileEntries {
                    throw BackupError.nothingToRestore
                }
            }
        }

        let archived = try decodeTables(tables)

        progress?(BackupProgress(phase: .restoringData, message: "正在准备恢复"))
        await hooks.prepareForRestore()

        var fileTransaction: FileTransaction?
        var rulesRollback: [ReplaceRule]?
        var notesRollback: [BookNote]?
        var settingsRollback: [(key: String, value: Any?)] = []
        var restoredTables: [BackupTable] = []
        var restoredFileCount = 0
        var restoredBytes: Int64 = 0
        var restoredSettingsCount = 0
        var dbSwapped = false
        var preserveWorkDirectoryAfterRollback = false

        do {
            try Task.checkCancellation()

            // 1. Staging DB is a snapshot of the live DB so tables that are not
            //    part of the backup (cookies, servers, caches) stay intact.
            let stagingDirectory = workDirectory ?? paths.workDirectory
                .appendingPathComponent("restore-\(UUID().uuidString)", isDirectory: true)
            if workDirectory == nil {
                workDirectory = stagingDirectory
            }
            try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            let stagingURL = stagingDirectory.appendingPathComponent("staging.sqlite3")
            if fileManager.fileExists(atPath: stagingURL.path) {
                try fileManager.removeItem(at: stagingURL)
            }
            do {
                try SQLiteBackup.copy(from: databaseURL, to: stagingURL)
            } catch {
                throw BackupError.databaseFailure(error.localizedDescription)
            }

            // 2. Files first: relocation below checks the new LocalBooks files.
            if let extracted {
                progress?(BackupProgress(phase: .restoringFiles, message: "正在恢复本地文件"))
                let transaction = try FileTransaction(
                    rollbackDirectory: stagingDirectory.appendingPathComponent("file-rollback", isDirectory: true),
                    fileManager: fileManager
                )
                fileTransaction = transaction
                var localBooksRestored = false
                if manifest.includes(scope: .localBooks) {
                    let source = extracted.directory.appendingPathComponent(BackupPaths.Archive.localBooks)
                    let stats = try transaction.replaceDirectory(
                        with: fileManager.fileExists(atPath: source.path) ? source : nil,
                        at: paths.localBooksDirectory
                    )
                    restoredFileCount += stats.count
                    restoredBytes += stats.bytes

                    localBooksRestored = true
                }
                if manifest.includes(scope: .readerBackground) {
                    let source = extracted.directory.appendingPathComponent(BackupPaths.Archive.readerBackground)
                    let stats = try transaction.replaceFile(
                        with: fileManager.fileExists(atPath: source.path) ? source : nil,
                        at: paths.readerBackgroundURL
                    )
                    restoredFileCount += stats.count
                    restoredBytes += stats.bytes

                }
                if manifest.includes(scope: .readerFonts) {
                    let source = extracted.directory.appendingPathComponent(BackupPaths.Archive.fonts)
                    let stats = try transaction.replaceDirectory(
                        with: fileManager.fileExists(atPath: source.path) ? source : nil,
                        at: paths.fontsDirectory
                    )
                    restoredFileCount += stats.count
                    restoredBytes += stats.bytes

                }
                if localBooksRestored {
                    warnings.append(contentsOf: missingLocalBookWarnings(
                        books: archived.books,
                        chapters: archived.chapters,
                        directory: paths.localBooksDirectory
                    ))
                }
                progress?(BackupProgress(phase: .restoringFiles, completed: 1, total: 1, message: "本地文件已恢复"))
            }

            // 3. Apply tables to the staging DB (live DB untouched until step 6).
            let staging = try LegadoDatabase(url: stagingURL)
            do {
                try await apply(archived, to: staging, warnings: &warnings, applied: &restoredTables)
            } catch let error as BackupError {
                throw error
            } catch {
                throw BackupError.databaseFailure(error.localizedDescription)
            }

            // 4. Rules and settings are reversible until the DB swap succeeds.
            if let rules = archived.replaceRules {
                progress?(BackupProgress(phase: .restoringSettings, message: "正在恢复净化规则"))
                let previous = try await replaceRules.load()
                rulesRollback = previous
                try await replaceRules.save(rules)
                restoredTables.append(.replaceRules)
            }
            if var notes = archived.bookNotes {
                progress?(BackupProgress(phase: .restoringSettings, message: "正在恢复书籍笔记"))
                relocate(notes: &notes)
                let previous = try await bookNotes.loadNotes()
                notesRollback = previous
                do {
                    try await bookNotes.saveNotes(notes)
                } catch {
                    throw BackupError.writeFailure(error.localizedDescription)
                }
                restoredTables.append(.bookNotes)
            }
            if let snapshot = archived.settings {
                progress?(BackupProgress(phase: .restoringSettings, message: "正在恢复设置"))
                restoredSettingsCount = snapshot.values.count
                settingsRollback = snapshot.values.keys.sorted().map { key in
                    (key: key, value: settings.object(forKey: key))
                }
                do {
                    try BackupSettingsCodec.apply(snapshot, to: settings)
                } catch {
                    throw BackupError.writeFailure(error.localizedDescription)
                }
                restoredTables.append(.settings)
            }

            try Task.checkCancellation()

            // 5. Single transactional swap into the live DB file.
            progress?(BackupProgress(phase: .restoringData, message: "正在应用数据"))
            do {
                try SQLiteBackup.copy(from: stagingURL, to: databaseURL)
                dbSwapped = true
            } catch {
                throw BackupError.databaseFailure(error.localizedDescription)
            }
            if let fileTransaction {
                do {
                    try fileTransaction.commit()
                } catch {
                    warnings.append("备份已恢复，但清理临时文件失败：\(error.localizedDescription)")
                }
            }

            // 6. Reload models; the DB swap is already committed.
            await hooks.reloadAfterRestore()
            await hooks.finishRestore()
            progress?(BackupProgress(phase: .finished, message: "恢复完成"))

            let report = BackupRestoreReport(
                manifest: manifest,
                restoredTables: sortedTables(restoredTables),
                restoredFileCount: restoredFileCount,
                restoredBytes: restoredBytes,
                restoredSettingsCount: restoredSettingsCount,
                warnings: deduplicated(warnings)
            )
            return report
        } catch {
            let mapped = mapRestoreError(error)
            if dbSwapped {
                // The new database is already live; reload so models are usable
                // even though a post-swap step failed.
                await hooks.reloadAfterRestore()
                await hooks.finishRestore()
                throw mapped
            }
            var rollbackFailures: [String] = []
            if let rulesRollback {
                do { try await replaceRules.save(rulesRollback) } catch {
                    rollbackFailures.append("净化规则：\(error.localizedDescription)")
                }
            }
            if let notesRollback {
                do { try await bookNotes.saveNotes(notesRollback) } catch {
                    rollbackFailures.append("书籍笔记：\(error.localizedDescription)")
                }
            }
            for item in settingsRollback.reversed() {
                settings.setObject(item.value, forKey: item.key)
            }
            if let fileTransaction {
                do {
                    try fileTransaction.rollback()
                } catch {
                    rollbackFailures.append(
                        "本地文件：\(error.localizedDescription)。原文件保存在 \(fileTransaction.recoveryDirectory.path)"
                    )
                    preserveWorkDirectoryAfterRollback = true
                }
            }
            if preserveWorkDirectoryAfterRollback {
                preserveWorkDirectory = true
            }
            // Disk state is back to the pre-restore snapshot. Reload anyway so
            // every model drops its restoring/loading state, then resume writes.
            await hooks.reloadAfterRestore()
            await hooks.finishRestore()
            if rollbackFailures.isEmpty {
                throw mapped
            }
            throw BackupError.rollbackFailed(
                primary: mapped.localizedDescription,
                rollback: rollbackFailures.joined(separator: "；")
            )
        }
    }

    // MARK: - Decoding

    private struct ArchivedTables {
        var bookSources: [BookSource]?
        var books: [Book]?
        var chapters: [BookChapter]?
        var bookGroups: [BookGroup]?
        var bookmarks: [Bookmark]?
        var readRecords: [ReadRecord]?
        var rssSources: [RssSource]?
        var rssStars: [RssStar]?
        var rssReadRecords: [RssReadRecord]?
        var replaceRules: [ReplaceRule]?
        var txtTocRules: [TxtTocRule]?
        var httpTTS: [HttpTTS]?
        var ruleSubs: [RuleSub]?
        var keyboardAssists: [KeyboardAssist]?
        var settings: BackupSettingsSnapshot?
        var bookNotes: [BookNote]?
    }

    private func decodeTables(_ tables: [BackupTable: Data]) throws -> ArchivedTables {
        func decode<T: Decodable>(_ type: T.Type, _ table: BackupTable) throws -> [T]? {
            guard let data = tables[table] else { return nil }
            do {
                return try BackupJSON.decode([T].self, from: data)
            } catch {
                throw BackupError.invalidPayload(path: table.entryPath, reason: error.localizedDescription)
            }
        }

        var result = ArchivedTables()
        result.bookSources = try decode(BookSource.self, .bookSources)
        result.books = try decode(Book.self, .books)
        result.chapters = try decode(BookChapter.self, .chapters)
        result.bookGroups = try decode(BookGroup.self, .bookGroups)
        result.bookmarks = try decode(Bookmark.self, .bookmarks)
        result.readRecords = try decode(ReadRecord.self, .readRecords)
        result.rssSources = try decode(RssSource.self, .rssSources)
        result.rssStars = try decode(RssStar.self, .rssStars)
        result.rssReadRecords = try decode(RssReadRecord.self, .rssReadRecords)
        result.replaceRules = try decode(ReplaceRule.self, .replaceRules)
        result.txtTocRules = try decode(TxtTocRule.self, .txtTocRules)
        result.httpTTS = try decode(HttpTTS.self, .httpTTS)
        result.ruleSubs = try decode(RuleSub.self, .ruleSubs)
        result.keyboardAssists = try decode(KeyboardAssist.self, .keyboardAssists)
        result.bookNotes = try decode(BookNote.self, .bookNotes)

        if let data = tables[.settings] {
            do {
                result.settings = try BackupJSON.decode(BackupSettingsSnapshot.self, from: data)
            } catch {
                throw BackupError.invalidPayload(path: BackupTable.settings.entryPath, reason: error.localizedDescription)
            }
        }
        return result
    }

    // MARK: - Applying tables

    private func apply(
        _ archived: ArchivedTables,
        to staging: LegadoDatabase,
        warnings: inout [String],
        applied: inout [BackupTable]
    ) async throws {
        if let values = archived.bookSources {
            try await staging.replaceBookSources(values)
            applied.append(.bookSources)
        }

        var relocatedBooks: [Book] = []
        if var books = archived.books {
            for index in books.indices {
                LocalBookRelocation.relocate(book: &books[index], localBooksDirectory: paths.localBooksDirectory, warnings: &warnings)
            }
            relocatedBooks = books
            try await staging.replaceBooks(books)
            applied.append(.books)
        }

        if var chapters = archived.chapters {
            for index in chapters.indices {
                LocalBookRelocation.relocate(chapter: &chapters[index], localBooksDirectory: paths.localBooksDirectory, warnings: &warnings)
            }
            var grouped: [String: [BookChapter]] = [:]
            for chapter in chapters {
                grouped[chapter.bookUrl, default: []].append(chapter)
            }
            if archived.books != nil {
                for book in relocatedBooks where grouped[book.bookUrl] == nil {
                    try await staging.removeChapters(bookURL: book.bookUrl)
                }
            }
            for bookURL in grouped.keys.sorted() {
                try await staging.replaceChapters(grouped[bookURL] ?? [], bookURL: bookURL)
            }
            applied.append(.chapters)
        }

        if let values = archived.bookGroups {
            try await staging.replaceBookGroups(values)
            applied.append(.bookGroups)
        }
        if let values = archived.bookmarks {
            try await staging.replaceBookmarks(values)
            applied.append(.bookmarks)
        }
        if let values = archived.readRecords {
            try await staging.replaceReadRecords(values)
            applied.append(.readRecords)
        }
        if let values = archived.rssSources {
            try await staging.replaceRssSources(values)
            applied.append(.rssSources)
        }
        if let values = archived.rssStars {
            try await staging.replaceRssStars(values)
            applied.append(.rssStars)
        }
        if let values = archived.rssReadRecords {
            try await staging.clearRssReadRecords()
            try await staging.appendRssReadRecords(values)
            applied.append(.rssReadRecords)
        }
        if let values = archived.txtTocRules {
            try await staging.replaceTxtTocRules(values)
            applied.append(.txtTocRules)
        }
        if let values = archived.httpTTS {
            try await staging.replaceHttpTTS(values)
            applied.append(.httpTTS)
        }
        if let values = archived.ruleSubs {
            try await staging.replaceRuleSubs(values)
            applied.append(.ruleSubs)
        }
        if let values = archived.keyboardAssists {
            try await staging.replaceKeyboardAssists(values)
            applied.append(.keyboardAssists)
        }
    }

    // MARK: - Helpers

    private func isAndroidJSONBackup(_ url: URL) throws -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { throw BackupError.fileNotFound(url.path) }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw BackupError.unreadableFile(url.path)
        }
        defer { try? handle.close() }
        let prefix = (try? handle.read(upToCount: 4_096)) ?? Data()
        return AndroidBackupImport.looksLikeAndroidBackup(prefix)
    }

    private func previewWarnings(_ manifest: BackupManifest) -> [String] {
        var warnings = manifest.notes
        if manifest.formatVersion < BackupManifest.currentFormatVersion {
            warnings.append("备份由旧版本创建，部分数据可能缺少字段")
        }
        if manifest.platform.lowercased() == "android" {
            warnings.append("Android 备份不含章节目录与本地文件")
        }
        return warnings
    }

    private func missingLocalBookWarnings(
        books: [Book]?,
        chapters: [BookChapter]?,
        directory: URL
    ) -> [String] {
        guard let books, !books.isEmpty else { return [] }
        var warnings: [String] = []
        for var book in books {
            var bookWarnings: [String] = []
            LocalBookRelocation.relocate(book: &book, localBooksDirectory: directory, warnings: &bookWarnings)
            warnings.append(contentsOf: bookWarnings)
        }
        if let chapters {
            for var chapter in chapters {
                var chapterWarnings: [String] = []
                LocalBookRelocation.relocate(chapter: &chapter, localBooksDirectory: directory, warnings: &chapterWarnings)
                warnings.append(contentsOf: chapterWarnings)
            }
        }
        return warnings
    }

    private func regularFiles(in directory: URL, archivePrefix: String) -> [BackupArchiveWriter.FileItem] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var items: [BackupArchiveWriter.FileItem] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey]),
                  values.isRegularFile == true else { continue }
            let relative = url.path.hasPrefix(directory.path + "/")
                ? String(url.path.dropFirst(directory.path.count + 1))
                : url.lastPathComponent
            items.append(BackupArchiveWriter.FileItem(
                archivePath: "\(archivePrefix)/\(relative)",
                sourceURL: url
            ))
        }
        return items.sorted { $0.archivePath < $1.archivePath }
    }

    /// Copies selected source files into the backup work directory so the
    /// archive reads a stable copy instead of live files that may change.
    private func stageFiles(
        _ items: [BackupArchiveWriter.FileItem],
        in directory: URL
    ) throws -> [BackupArchiveWriter.FileItem] {
        var staged: [BackupArchiveWriter.FileItem] = []
        for item in items {
            let destination = directory.appendingPathComponent(item.archivePath)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: item.sourceURL, to: destination)
            staged.append(BackupArchiveWriter.FileItem(
                archivePath: item.archivePath,
                sourceURL: destination
            ))
        }
        return staged
    }

    private func ensureBackupsDirectory() throws {
        do {
            try fileManager.createDirectory(at: paths.backupsDirectory, withIntermediateDirectories: true)
        } catch {
            throw BackupError.writeFailure(error.localizedDescription)
        }
    }

    private func removeWorkDirectory(_ url: URL) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        try? fileManager.removeItem(at: url)
        let parent = url.deletingLastPathComponent()
        if let contents = try? fileManager.contentsOfDirectory(atPath: parent.path), contents.isEmpty {
            try? fileManager.removeItem(at: parent)
        }
    }

    private func sortedTables(_ tables: [BackupTable]) -> [BackupTable] {
        let unique = Set(tables)
        return BackupTable.allCases.filter { unique.contains($0) }
    }

    private func deduplicated(_ warnings: [String]) -> [String] {
        var seen = Set<String>()
        return warnings.filter { seen.insert($0).inserted }
    }

    private func tokenize(notes: inout [BookNote]) {
        for index in notes.indices {
            let url = notes[index].bookUrl
            guard url.lowercased().hasPrefix("file://"),
                  let name = LocalBookURL.fileName(from: url) else { continue }
            notes[index].bookUrl = LocalBookURL.token(forFileName: name)
        }
    }

    private func relocate(notes: inout [BookNote]) {
        for index in notes.indices {
            let url = notes[index].bookUrl
            guard LocalBookURL.isToken(url) || url.lowercased().hasPrefix("file://"),
                  let name = LocalBookURL.fileName(from: url) else { continue }
            notes[index].bookUrl = paths.localBooksDirectory
                .appendingPathComponent(name)
                .absoluteString
        }
    }

    private func mapRestoreError(_ error: Error) -> Error {
        if error is CancellationError { return BackupError.cancelled }
        if let backupError = error as? BackupError { return backupError }
        return BackupError.writeFailure(error.localizedDescription)
    }
}

// MARK: - File transaction

/// Moves existing files/directories aside before installing restored payloads
/// so a failed restore can put the previous state back.
final class FileTransaction {
    struct Stats {
        var count: Int
        var bytes: Int64
    }

    private struct Action {
        var target: URL
        var backup: URL?
    }

    private let fileManager: FileManager
    private let rollbackDirectory: URL
    private var actions: [Action] = []

    var recoveryDirectory: URL { rollbackDirectory }

    init(rollbackDirectory: URL, fileManager: FileManager = .default) throws {
        self.rollbackDirectory = rollbackDirectory
        self.fileManager = fileManager
        try fileManager.createDirectory(at: rollbackDirectory, withIntermediateDirectories: true)
    }

    func replaceDirectory(with source: URL?, at target: URL) throws -> Stats {
        let stats = source.map { measure($0) } ?? Stats(count: 0, bytes: 0)
        let backup = try backupExisting(target)
        // Register before installing: a failed move/copy can leave a partial
        // target behind, and rollback must remove it and restore the backup.
        actions.append(Action(target: target, backup: backup))
        do {
            if let source {
                try move(source, to: target)
            } else {
                try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            }
        } catch {
            throw BackupError.writeFailure(error.localizedDescription)
        }
        return stats
    }

    func replaceFile(with source: URL?, at target: URL) throws -> Stats {
        let stats: Stats
        if let source {
            let attributes = try? fileManager.attributesOfItem(atPath: source.path)
            stats = Stats(count: 1, bytes: Int64((attributes?[.size] as? NSNumber)?.int64Value ?? 0))
        } else {
            stats = Stats(count: 0, bytes: 0)
        }
        let backup = try backupExisting(target)
        actions.append(Action(target: target, backup: backup))
        do {
            if let source {
                try move(source, to: target)
            }
        } catch {
            throw BackupError.writeFailure(error.localizedDescription)
        }
        return stats
    }

    func rollback() throws {
        var failures: [String] = []
        for action in actions.reversed() {
            if fileManager.fileExists(atPath: action.target.path) {
                do { try fileManager.removeItem(at: action.target) } catch {
                    failures.append("\(action.target.lastPathComponent)：\(error.localizedDescription)")
                    continue
                }
            }
            if let backup = action.backup {
                do { try fileManager.moveItem(at: backup, to: action.target) } catch {
                    failures.append("\(action.target.lastPathComponent)：\(error.localizedDescription)")
                }
            }
        }
        actions.removeAll()
        if !failures.isEmpty {
            throw BackupError.writeFailure(failures.joined(separator: "；"))
        }
    }

    func commit() throws {
        actions.removeAll()
        if fileManager.fileExists(atPath: rollbackDirectory.path) {
            try fileManager.removeItem(at: rollbackDirectory)
        }
    }

    private func backupExisting(_ target: URL) throws -> URL? {
        guard fileManager.fileExists(atPath: target.path) else { return nil }
        let backup = rollbackDirectory.appendingPathComponent("item-\(actions.count)-\(target.lastPathComponent)")
        do {
            try fileManager.moveItem(at: target, to: backup)
        } catch {
            throw BackupError.writeFailure(error.localizedDescription)
        }
        return backup
    }

    private func move(_ source: URL, to target: URL) throws {
        try fileManager.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if fileManager.fileExists(atPath: target.path) {
            try fileManager.removeItem(at: target)
        }
        do {
            try fileManager.moveItem(at: source, to: target)
        } catch {
            // Cross-volume fallback (work directory normally shares the volume).
            try fileManager.copyItem(at: source, to: target)
            try? fileManager.removeItem(at: source)
        }
    }

    private func measure(_ url: URL) -> Stats {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return Stats(count: 0, bytes: 0)
        }
        if !isDirectory.boolValue {
            let attributes = try? fileManager.attributesOfItem(atPath: url.path)
            return Stats(count: 1, bytes: Int64((attributes?[.size] as? NSNumber)?.int64Value ?? 0))
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return Stats(count: 0, bytes: 0) }
        var count = 0
        var bytes: Int64 = 0
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            count += 1
            bytes += Int64(values.fileSize ?? 0)
        }
        return Stats(count: count, bytes: bytes)
    }
}
