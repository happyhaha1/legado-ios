import Foundation
import Testing
@testable import LegadoCore

private final class MemorySettings: BackupSettingsPlatform {
    var values: [String: Any]
    init(_ values: [String: Any]) { self.values = values }
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func setObject(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    func removeObject(forKey defaultName: String) { values[defaultName] = nil }
    func dictionaryRepresentation() -> [String: Any] { values }
}

private actor HookLog {
    private(set) var events: [String] = []
    func append(_ event: String) { events.append(event) }
}

struct BackupFormatTests {
    @Test func archiveRoundTripVerifiesEveryPayload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let source = root.appendingPathComponent("cover.bin")
        let bytes = Data("local-file".utf8)
        try bytes.write(to: source)
        let json = try BackupJSON.encode([BookSource(bookSourceUrl: "https://a", bookSourceName: "A")])
        let manifest = BackupManifest(appVersion: "test", schemaVersion: Int(LegadoDatabase.schemaVersion))
        let archive = root.appendingPathComponent("backup.zip")
        _ = try BackupArchiveWriter.write(
            json: [BackupTable.bookSources.entryPath: json],
            files: [.init(archivePath: BackupPaths.Archive.localBooks + "/cover.bin", sourceURL: source)],
            manifest: manifest,
            to: archive,
            limits: .standard
        )

        let preview = try BackupArchiveReader.preview(archive, limits: .standard)
        #expect(preview.0.format == BackupManifest.formatIdentifier)
        #expect(preview.0.entries.count == 2)
        #expect(preview.1 > 0)

        let extracted = try BackupArchiveReader.extract(
            archive,
            to: root.appendingPathComponent("out"),
            limits: .standard
        )
        #expect(try extracted.data(for: .bookSources) == json)
        let fileURL = try #require(extracted.fileURL(BackupPaths.Archive.localBooks + "/cover.bin"))
        #expect(try Data(contentsOf: fileURL) == bytes)
    }

    @Test func settingsCaptureSkipsSecretsAndRestoresValues() throws {
        let settings = MemorySettings([
            "reader.fontSize": 42,
            "reader.backgroundImage": "paper",
            "S.hidden.password": "token-value",
            "session.legado.backup.webdav.configuration.v1": "secret"
        ])
        let snapshot = BackupSettingsCodec.capture(from: settings)
        #expect(snapshot.values["reader.fontSize"] != nil)
        #expect(snapshot.values["reader.backgroundImage"] != nil)
        #expect(snapshot.values["S.hidden.password"] == nil)
        #expect(snapshot.values["session.legado.backup.webdav.configuration.v1"] == nil)
        #expect(snapshot.count == 2)

        settings.values["reader.fontSize"] = 12
        settings.values["reader.backgroundImage"] = nil
        try BackupSettingsCodec.apply(snapshot, to: settings)
        #expect(settings.values["reader.fontSize"] as? Int == 42)
        #expect(settings.values["reader.backgroundImage"] as? String == "paper")
    }

    @Test func androidJSONImportMapsKnownListsAndWarnsAboutSecrets() throws {
        let sources = try JSONSerialization.jsonObject(
            with: BackupJSON.encode([BookSource(bookSourceUrl: "https://a", bookSourceName: "A")])
        )
        let books = try JSONSerialization.jsonObject(
            with: BackupJSON.encode([Book(bookUrl: "book", name: "书")])
        )
        let root: [String: Any] = [
            "bookSourceList": sources,
            "bookList": books,
            "serverList": [["name": "webdav", "password": "x"]]
        ]
        let data = try JSONSerialization.data(withJSONObject: root)
        #expect(AndroidBackupImport.looksLikeAndroidBackup(data))
        #expect(!AndroidBackupImport.looksLikeAndroidBackup(Data([0x50, 0x4B, 0x03, 0x04])))

        let result = try AndroidBackupImport.parse(data, appVersion: "test")
        #expect(result.counts[BackupTable.bookSources.rawValue] == 1)
        #expect(result.counts[BackupTable.books.rawValue] == 1)
        #expect(result.manifest.platform == "android")
        #expect(result.warnings.contains { $0.contains("不导入凭证") })
    }
}

struct BackupServiceTests {
    @Test func backupRestoreRoundTripsTablesFilesNotesRulesAndSettings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BackupPaths(rootDirectory: root)
        try FileManager.default.createDirectory(at: paths.localBooksDirectory, withIntermediateDirectories: true)
        let localBook = paths.localBooksDirectory.appendingPathComponent("local.txt")
        try Data("hello".utf8).write(to: localBook)

        let database = try LegadoDatabase(url: paths.databaseURL)
        let rules = InMemoryReplaceRuleRepository()
        let notes = InMemoryBookNoteRepository(notes: [
            BookNote(bookUrl: localBook.absoluteString, bookName: "本地", chapterIndex: 1, quote: "摘录")
        ])
        let settings = MemorySettings(["reader.fontSize": 33])
        let service = BackupService(
            paths: paths,
            database: database,
            replaceRules: rules,
            bookNotes: notes,
            settings: settings,
            appVersion: "test"
        )

        let book = Book(bookUrl: localBook.absoluteString, name: "本地", author: "作者")
        try await database.replaceBooks([book])
        try await database.replaceChapters(
            [BookChapter(url: "1", title: "一", bookUrl: book.bookUrl, index: 0)],
            bookURL: book.bookUrl
        )
        try await database.replaceBookGroups([BookGroup(groupId: 5, groupName: "分组")])
        try await rules.save([ReplaceRule(id: 1, name: "净化", pattern: "a", replacement: "b")])

        let selection = BackupSelection(excluded: Set(BackupScope.allCases).subtracting([
            .bookshelf, .chapters, .bookGroups, .replaceRules, .bookNotes, .settings, .localBooks
        ]))
        let archive = try await service.createBackup(
            selection: selection,
            to: paths.backupsDirectory.appendingPathComponent("roundtrip.zip")
        )
        let preview = try service.preview(archiveURL: archive)
        #expect(preview.manifest.includes(scope: .bookNotes))
        #expect(preview.manifest.includes(scope: .localBooks))

        try await database.replaceBooks([])
        try await database.replaceBookGroups([])
        try await database.replaceChapters([], bookURL: "other")
        try await rules.save([])
        try await notes.saveNotes([])
        settings.values["reader.fontSize"] = 10
        try FileManager.default.removeItem(at: localBook)

        let hooks = HookLog()
        let restored = try await service.restore(
            BackupRestoreRequest(archiveURL: archive, confirmation: .replaceAllData),
            hooks: BackupRestoreHooks(
                prepareForRestore: { await hooks.append("prepare") },
                reloadAfterRestore: { await hooks.append("reload") },
                finishRestore: { await hooks.append("finish") }
            )
        )
        #expect(restored.restoredTables.contains(.bookNotes))
        #expect(restored.restoredFileCount == 1)
        let hookEvents = await hooks.events
        #expect(hookEvents == ["prepare", "reload", "finish"])

        let books = try await database.loadBooks()
        #expect(books.count == 1)
        #expect(books.first?.bookUrl.hasPrefix("file://") == true)
        let groups = try await database.loadBookGroups()
        #expect(groups.count == 1)
        let chapters = try await database.loadChapters(bookURL: books[0].bookUrl)
        #expect(chapters.count == 1)
        let loadedNotes = try await notes.loadNotes()
        #expect(loadedNotes.count == 1)
        #expect(loadedNotes.first?.quote == "摘录")
        let loadedRules = try await rules.load()
        #expect(loadedRules.map(\.name) == ["净化"])
        #expect(settings.values["reader.fontSize"] as? Int == 33)
        #expect(try Data(contentsOf: localBook) == Data("hello".utf8))
    }

    @Test func restoreFailureRollsBackAndStillReloadsAndFinishes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BackupPaths(rootDirectory: root)
        let database = try LegadoDatabase(url: paths.databaseURL)
        let rules = ToggleReplaceRules()
        let notes = InMemoryBookNoteRepository(notes: [BookNote(bookUrl: "book", quote: "旧")])
        let settings = MemorySettings(["reader.fontSize": 20])
        let service = BackupService(
            paths: paths,
            database: database,
            replaceRules: rules,
            bookNotes: notes,
            settings: settings,
            appVersion: "test"
        )
        try await database.replaceBooks([Book(bookUrl: "book", name: "旧书")])
        let archive = try await service.createBackup(
            selection: BackupSelection(excluded: Set(BackupScope.allCases).subtracting([.bookshelf, .replaceRules])),
            to: paths.backupsDirectory.appendingPathComponent("failure.zip")
        )

        try await database.replaceBooks([Book(bookUrl: "live", name: "现书")])
        await rules.failNextSave()
        let hooks = HookLog()
        do {
            _ = try await service.restore(
                BackupRestoreRequest(archiveURL: archive, confirmation: .replaceAllData),
                hooks: BackupRestoreHooks(
                    prepareForRestore: { await hooks.append("prepare") },
                    reloadAfterRestore: { await hooks.append("reload") },
                    finishRestore: { await hooks.append("finish") }
                )
            )
            Issue.record("restore should have failed")
        } catch {}
        let failureEvents = await hooks.events
        #expect(failureEvents == ["prepare", "reload", "finish"])
        let liveBooks = try await database.loadBooks()
        #expect(liveBooks.map(\.name) == ["现书"])
    }
    @Test func failedPartialFileInstallRestoresPreviousFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let target = root.appendingPathComponent("reader-background.jpg")
        try Data("old-image".utf8).write(to: target)
        let source = root.appendingPathComponent("new-image.jpg")
        try Data("new-image".utf8).write(to: source)

        let fileManager = PartialInstallFileManager()
        fileManager.failingSource = source
        let transaction = try FileTransaction(
            rollbackDirectory: root.appendingPathComponent("rollback"),
            fileManager: fileManager
        )

        do {
            _ = try transaction.replaceFile(with: source, at: target)
            Issue.record("installation should fail")
        } catch {}

        // The failed move left a partial target behind. Rollback must remove it
        // and put the previous file back, not silently keep the partial bytes.
        #expect(FileManager.default.fileExists(atPath: target.path))
        #expect(try Data(contentsOf: target) == Data("partial".utf8))
        try transaction.rollback()
        #expect(try Data(contentsOf: target) == Data("old-image".utf8))
    }

    @Test func failedRollbackKeepsOriginalFileInRecoveryDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let target = root.appendingPathComponent("reader-background.jpg")
        try Data("old-image".utf8).write(to: target)
        let source = root.appendingPathComponent("new-image.jpg")
        try Data("new-image".utf8).write(to: source)

        let fileManager = AlwaysFailTargetFileManager()
        fileManager.failingTarget = target
        let transaction = try FileTransaction(
            rollbackDirectory: root.appendingPathComponent("rollback"),
            fileManager: fileManager
        )

        do {
            _ = try transaction.replaceFile(with: source, at: target)
        } catch {}
        do {
            try transaction.rollback()
            Issue.record("rollback should fail")
        } catch {}

        let recovery = transaction.recoveryDirectory
            .appendingPathComponent("item-0-reader-background.jpg")
        #expect(try Data(contentsOf: recovery) == Data("old-image".utf8))
    }

    @Test func failedRestoreRestoresFilesWhenNoFileFlagWasApplied() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BackupPaths(rootDirectory: root)
        try FileManager.default.createDirectory(at: paths.localBooksDirectory, withIntermediateDirectories: true)
        try Data("archived-local".utf8)
            .write(to: paths.localBooksDirectory.appendingPathComponent("archived.txt"))
        try Data("archived-bg".utf8).write(to: paths.readerBackgroundURL)

        let database = try LegadoDatabase(url: paths.databaseURL)
        let rules = ToggleReplaceRules()
        let notes = InMemoryBookNoteRepository()
        let settings = MemorySettings([:])
        let service = BackupService(
            paths: paths,
            database: database,
            replaceRules: rules,
            bookNotes: notes,
            settings: settings,
            appVersion: "test"
        )
        let selection = BackupSelection(excluded: Set(BackupScope.allCases).subtracting([
            .bookshelf, .replaceRules, .localBooks, .readerBackground
        ]))
        let archive = try await service.createBackup(
            selection: selection,
            to: paths.backupsDirectory.appendingPathComponent("files.zip")
        )

        try FileManager.default.removeItem(at: paths.localBooksDirectory)
        try FileManager.default.createDirectory(at: paths.localBooksDirectory, withIntermediateDirectories: true)
        try Data("live-local".utf8)
            .write(to: paths.localBooksDirectory.appendingPathComponent("live.txt"))
        try Data("live-bg".utf8).write(to: paths.readerBackgroundURL)
        await rules.failNextSave()

        do {
            _ = try await service.restore(
                BackupRestoreRequest(archiveURL: archive, confirmation: .replaceAllData),
                hooks: BackupRestoreHooks()
            )
            Issue.record("restore should fail after files were installed")
        } catch {}

        let localFiles = try FileManager.default.contentsOfDirectory(
            atPath: paths.localBooksDirectory.path
        )
        #expect(localFiles == ["live.txt"])
        #expect(try Data(contentsOf: paths.readerBackgroundURL) == Data("live-bg".utf8))
    }

    @Test func failedFileRollbackPreservesRecoveryDirectoryAndPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BackupPaths(rootDirectory: root)
        try FileManager.default.createDirectory(at: paths.localBooksDirectory, withIntermediateDirectories: true)
        try Data("archived-local".utf8)
            .write(to: paths.localBooksDirectory.appendingPathComponent("archived.txt"))

        let database = try LegadoDatabase(url: paths.databaseURL)
        let fileManager = AlwaysFailTargetFileManager()
        fileManager.failingTarget = paths.localBooksDirectory
        let service = BackupService(
            paths: paths,
            database: database,
            replaceRules: InMemoryReplaceRuleRepository(),
            bookNotes: InMemoryBookNoteRepository(),
            settings: MemorySettings([:]),
            appVersion: "test",
            fileManager: fileManager
        )
        let archive = try await service.createBackup(
            selection: BackupSelection(excluded: Set(BackupScope.allCases).subtracting([.localBooks])),
            to: paths.backupsDirectory.appendingPathComponent("recovery.zip")
        )

        try FileManager.default.removeItem(at: paths.localBooksDirectory)
        try FileManager.default.createDirectory(at: paths.localBooksDirectory, withIntermediateDirectories: true)
        try Data("live-local".utf8)
            .write(to: paths.localBooksDirectory.appendingPathComponent("live.txt"))

        do {
            _ = try await service.restore(
                BackupRestoreRequest(archiveURL: archive, confirmation: .replaceAllData),
                hooks: BackupRestoreHooks()
            )
            Issue.record("restore should fail while installing local books")
        } catch let error as BackupError {
            guard case .rollbackFailed(_, let rollback) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(rollback.contains("原文件保存在"))
            let path = rollback
                .components(separatedBy: "原文件保存在 ")
                .last?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let recovery = try #require(path.map { URL(fileURLWithPath: $0) })
            #expect(FileManager.default.fileExists(atPath: recovery.path))

            var restoredOldData = false
            let enumerator = FileManager.default.enumerator(
                at: recovery,
                includingPropertiesForKeys: nil
            )
            while let url = enumerator?.nextObject() as? URL {
                if (try? Data(contentsOf: url)) == Data("live-local".utf8) {
                    restoredOldData = true
                    break
                }
            }
            #expect(restoredOldData)
        }
    }
    @Test func failedBackupKeepsExistingDestinationAndLeavesNoTemporaryArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BackupPaths(rootDirectory: root)
        try FileManager.default.createDirectory(at: paths.localBooksDirectory, withIntermediateDirectories: true)
        let localBook = paths.localBooksDirectory.appendingPathComponent("local.txt")
        try Data("local".utf8).write(to: localBook)

        let database = try LegadoDatabase(url: paths.databaseURL)
        let fileManager = FailingCopyFileManager()
        fileManager.failingSource = localBook
        let service = BackupService(
            paths: paths,
            database: database,
            replaceRules: InMemoryReplaceRuleRepository(),
            bookNotes: InMemoryBookNoteRepository(),
            settings: MemorySettings([:]),
            appVersion: "test",
            fileManager: fileManager
        )
        try FileManager.default.createDirectory(at: paths.backupsDirectory, withIntermediateDirectories: true)
        let destination = paths.backupsDirectory.appendingPathComponent("existing.zip")
        let previous = Data("previous-backup".utf8)
        try previous.write(to: destination)

        do {
            _ = try await service.createBackup(
                selection: BackupSelection(excluded: Set(BackupScope.allCases).subtracting([.localBooks])),
                to: destination
            )
            Issue.record("backup should fail while staging local files")
        } catch {}

        #expect(try Data(contentsOf: destination) == previous)
        let backups = try FileManager.default.contentsOfDirectory(atPath: paths.backupsDirectory.path)
        #expect(backups == ["existing.zip"])
    }
}

private actor ToggleReplaceRules: ReplaceRuleRepository {
    private var shouldFail = false
    func failNextSave() { shouldFail = true }
    func load() async -> [ReplaceRule] { [] }
    func save(_ rules: [ReplaceRule]) async throws {
        if shouldFail {
            shouldFail = false
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

private final class PartialInstallFileManager: FileManager {
    var failingSource: URL?

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if let failingSource,
           srcURL.standardizedFileURL == failingSource.standardizedFileURL {
            try Data("partial".utf8).write(to: dstURL)
            throw CocoaError(.fileWriteUnknown)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

private final class AlwaysFailTargetFileManager: FileManager {
    var failingTarget: URL?

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if let failingTarget,
           dstURL.standardizedFileURL == failingTarget.standardizedFileURL {
            try Data("partial".utf8).write(to: dstURL)
            throw CocoaError(.fileWriteUnknown)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

private final class FailingCopyFileManager: FileManager {
    var failingSource: URL?

    override func copyItem(at srcURL: URL, to dstURL: URL) throws {
        if let failingSource,
           srcURL.standardizedFileURL == failingSource.standardizedFileURL {
            throw CocoaError(.fileWriteUnknown)
        }
        try super.copyItem(at: srcURL, to: dstURL)
    }
}
