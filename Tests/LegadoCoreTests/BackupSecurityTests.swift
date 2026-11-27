import Foundation
import Testing
import ZIPFoundation
@testable import LegadoCore

// MARK: - Archive attack tests

struct BackupArchiveSecurityTests {
    @Test func rejectsTamperedPayloadChecksumBeforeTouchingDisk() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let original = try BackupJSON.encode([Book(bookUrl: "book", name: "原书")])
        var tampered = original
        #expect(tampered.count > 2)
        tampered[tampered.count - 2] = tampered[tampered.count - 2] ^ 0x01
        let manifest = makeManifest(entries: [makeEntry(path: BackupTable.books.entryPath, data: original)])
        let archiveURL = root.appendingPathComponent("tampered.zip")
        try writeArchive(archiveURL, entries: [(BackupTable.books.entryPath, tampered)], manifest: manifest)

        do {
            _ = try BackupArchiveReader.extract(
                archiveURL,
                to: root.appendingPathComponent("out"),
                limits: .standard
            )
            Issue.record("tampered payload must be rejected")
        } catch let error as BackupError {
            #expect(error == .checksumMismatch(BackupTable.books.entryPath))
        }
    }

    @Test func rejectsPathTraversalEntry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let entryPath = "data/../../escape.json"
        let archiveURL = root.appendingPathComponent("traversal.zip")
        try writeArchive(archiveURL, entries: [(entryPath, Data("{}".utf8))], manifest: makeManifest())
        let work = root.appendingPathComponent("out")

        do {
            _ = try BackupArchiveReader.extract(archiveURL, to: work, limits: .standard)
            Issue.record("traversal entry must be rejected")
        } catch let error as BackupError {
            #expect(error == .unsafePath(entryPath))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.json").path))
    }

    @Test func rejectsDuplicateEntries() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let path = "data/book-sources.json"
        let archiveURL = root.appendingPathComponent("duplicate.zip")
        try writeArchive(
            archiveURL,
            entries: [(path, Data("[]".utf8)), (path, Data("[]".utf8))],
            manifest: makeManifest()
        )

        do {
            _ = try BackupArchiveReader.extract(
                archiveURL,
                to: root.appendingPathComponent("out"),
                limits: .standard
            )
            Issue.record("duplicate entry must be rejected")
        } catch let error as BackupError {
            #expect(error == .duplicateEntry(path))
        }
    }

    @Test func rejectsOversizedArchiveAndEntryLimits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let payload = try BackupJSON.encode([Book(bookUrl: "book", name: String(repeating: "长", count: 128))])
        let archiveURL = root.appendingPathComponent("oversize.zip")
        try writeArchive(
            archiveURL,
            entries: [(BackupTable.books.entryPath, payload)],
            manifest: makeManifest(entries: [makeEntry(path: BackupTable.books.entryPath, data: payload)])
        )

        do {
            _ = try BackupArchiveReader.preview(archiveURL, limits: BackupLimits(maximumArchiveBytes: 1))
            Issue.record("oversized archive must be rejected")
        } catch let error as BackupError {
            guard case .archiveTooLarge(_, let limit) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(limit == 1)
        }

        do {
            _ = try BackupArchiveReader.preview(archiveURL, limits: BackupLimits(maximumJSONEntryBytes: 16))
            Issue.record("oversized manifest entry must be rejected")
        } catch let error as BackupError {
            guard case .entryTooLarge(let path, _, let limit) = error else {
                Issue.record("unexpected error \(error)")
                return
            }
            #expect(path == BackupManifest.manifestPath)
            #expect(limit == 16)
        }
    }
}

// MARK: - Restore remains inert until validation passes

private final class SecurityMemorySettings: BackupSettingsPlatform {
    var values: [String: Any]
    init(_ values: [String: Any]) { self.values = values }
    func object(forKey defaultName: String) -> Any? { values[defaultName] }
    func setObject(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    func removeObject(forKey defaultName: String) { values[defaultName] = nil }
    func dictionaryRepresentation() -> [String: Any] { values }
}

private actor SecurityHookLog {
    private(set) var events: [String] = []
    func append(_ event: String) { events.append(event) }
}

struct BackupRestoreValidationIsolationTests {
    @Test func tamperedArchiveLeavesLiveDatabaseSettingsNotesRulesAndFilesUntouched() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BackupPaths(rootDirectory: root)
        try FileManager.default.createDirectory(at: paths.localBooksDirectory, withIntermediateDirectories: true)
        let localFile = paths.localBooksDirectory.appendingPathComponent("local.txt")
        try Data("原文件".utf8).write(to: localFile)

        let database = try LegadoDatabase(url: paths.databaseURL)
        let rules = InMemoryReplaceRuleRepository()
        let notes = InMemoryBookNoteRepository(notes: [BookNote(bookUrl: localFile.absoluteString, quote: "原摘录")])
        let settings = SecurityMemorySettings(["reader.fontSize": 55])
        let service = BackupService(
            paths: paths,
            database: database,
            replaceRules: rules,
            bookNotes: notes,
            settings: settings,
            appVersion: "test"
        )

        try await database.replaceBooks([Book(bookUrl: localFile.absoluteString, name: "备份书")])
        try await rules.save([ReplaceRule(id: 1, name: "备份规则", pattern: "a", replacement: "b")])
        let scopes: Set<BackupScope> = [.bookshelf, .localBooks, .bookNotes, .replaceRules, .settings]
        let archiveURL = try await service.createBackup(
            selection: BackupSelection(excluded: Set(BackupScope.allCases).subtracting(scopes)),
            to: paths.backupsDirectory.appendingPathComponent("tampered.zip")
        )

        // Change every piece of live state after the backup was written.
        try await database.replaceBooks([Book(bookUrl: "live", name: "现书")])
        try await rules.save([ReplaceRule(id: 2, name: "现规则", pattern: "c", replacement: "d")])
        try await notes.saveNotes([BookNote(bookUrl: "live", quote: "现摘录")])
        settings.values["reader.fontSize"] = 99
        try Data("已修改".utf8).write(to: localFile)

        // Tamper the archived books payload without changing its size.
        do {
            let archive = try Archive(url: archiveURL, accessMode: .update)
            let entry = try #require(archive[BackupTable.books.entryPath])
            var original = Data()
            _ = try archive.extract(entry) { original.append($0) }
            #expect(original.count > 2)
            var tampered = original
            tampered[tampered.count - 2] = tampered[tampered.count - 2] ^ 0x01
            try archive.remove(entry)
            try archive.addEntry(
                with: BackupTable.books.entryPath,
                type: .file,
                uncompressedSize: Int64(tampered.count),
                permissions: 0o644,
                compressionMethod: .deflate
            ) { position, size in
                let start = Int(position)
                guard start >= 0, start < tampered.count, size > 0 else { return Data() }
                return tampered.subdata(in: start..<min(tampered.count, start + size))
            }
        }

        let hooks = SecurityHookLog()
        do {
            _ = try await service.restore(
                BackupRestoreRequest(archiveURL: archiveURL, confirmation: .replaceAllData),
                hooks: BackupRestoreHooks(
                    prepareForRestore: { await hooks.append("prepare") },
                    reloadAfterRestore: { await hooks.append("reload") },
                    finishRestore: { await hooks.append("finish") }
                )
            )
            Issue.record("tampered archive must not restore")
        } catch let error as BackupError {
            #expect(error == .checksumMismatch(BackupTable.books.entryPath))
        }
        let events = await hooks.events
        #expect(events.isEmpty)

        let liveBooks = try await database.loadBooks()
        let liveRules = try await rules.load()
        let liveNotes = try await notes.loadNotes()
        #expect(liveBooks.map(\.name) == ["现书"])
        #expect(liveRules.map(\.name) == ["现规则"])
        #expect(liveNotes.map(\.quote) == ["现摘录"])
        #expect(settings.values["reader.fontSize"] as? Int == 99)
        #expect(try Data(contentsOf: localFile) == Data("已修改".utf8))
    }
}

// MARK: - WebDAV transport-level behavior

private actor ScriptedWebDAVTransport: HTTPTransport {
    private var responses: [HTTPResponse]
    private(set) var requests: [URLRequest] = []

    init(responses: [HTTPResponse]) { self.responses = responses }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { throw URLError(.badServerResponse) }
        return responses.removeFirst()
    }
}

struct BackupWebDAVTests {
    private let configuration = WebDAVConfiguration(
        urlString: "https://dav.example.com",
        username: "alice",
        remoteDirectory: "Legado"
    )

    @Test func listsMultistatusAndDecodesEscapedFileNames() async throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response>
            <d:href>/Legado/</d:href>
            <d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat>
          </d:response>
          <d:response>
            <d:href>/Legado/backup%202026-01-01.zip</d:href>
            <d:propstat><d:prop>
              <d:displayname></d:displayname>
              <d:getcontentlength>12</d:getcontentlength>
              <d:getlastmodified>Wed, 01 Jan 2026 10:20:30 GMT</d:getlastmodified>
              <d:resourcetype/>
            </d:prop></d:propstat>
          </d:response>
          <d:response>
            <d:href>/Legado/%E4%B9%A6%E5%90%8D.zip</d:href>
            <d:propstat><d:prop>
              <d:displayname>书名.zip</d:displayname>
              <d:getcontentlength>34</d:getcontentlength>
              <d:getlastmodified>Thu, 02 Jan 2026 08:00:00 GMT</d:getlastmodified>
              <d:resourcetype/>
            </d:prop></d:propstat>
          </d:response>
        </d:multistatus>
        """
        let transport = ScriptedWebDAVTransport(responses: [
            HTTPResponse(
                data: Data(xml.utf8),
                statusCode: 207,
                headers: [:],
                finalURL: URL(string: "https://dav.example.com/Legado")!
            )
        ])
        let files = try await WebDAVClient(transport: transport).list(
            configuration: configuration,
            password: "secret"
        )
        let requests = await transport.requests
        #expect(requests.count == 1)
        #expect(requests[0].httpMethod == "PROPFIND")
        #expect(requests[0].value(forHTTPHeaderField: "Depth") == "1")
        let expected = "Basic " + Data("alice:secret".utf8).base64EncodedString()
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == expected)

        #expect(files.count == 2)
        let backup = try #require(files.first { $0.name == "backup 2026-01-01.zip" })
        #expect(backup.relativePath == "backup 2026-01-01.zip")
        #expect(backup.size == 12)
        let book = try #require(files.first { $0.name == "书名.zip" })
        #expect(book.relativePath == "书名.zip")
        #expect(book.size == 34)
    }

    @Test func unauthorizedListingPreservesBasicAuthAndDepth() async throws {
        let transport = ScriptedWebDAVTransport(responses: [
            HTTPResponse(
                data: Data(),
                statusCode: 401,
                headers: [:],
                finalURL: URL(string: "https://dav.example.com/Legado")!
            )
        ])
        do {
            _ = try await WebDAVClient(transport: transport).list(
                configuration: configuration,
                password: "secret"
            )
            Issue.record("401 must surface as unauthorized")
        } catch let error as WebDAVError {
            #expect(error == .unauthorized(status: 401))
        }

        let firstRequest = await transport.requests.first
        let request = try #require(firstRequest)
        #expect(request.httpMethod == "PROPFIND")
        #expect(request.value(forHTTPHeaderField: "Depth") == "1")
        let expected = "Basic " + Data("alice:secret".utf8).base64EncodedString()
        #expect(request.value(forHTTPHeaderField: "Authorization") == expected)
    }

    @Test func uploadEscapesFileNameAndSendsPUTBody() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let localFile = root.appendingPathComponent("a b#c.zip")
        let payload = Data("zip-payload".utf8)
        try payload.write(to: localFile)

        let transport = ScriptedWebDAVTransport(responses: [
            HTTPResponse(
                data: Data(),
                statusCode: 201,
                headers: [:],
                finalURL: URL(string: "https://dav.example.com/Legado")!
            ),
            HTTPResponse(
                data: Data(),
                statusCode: 200,
                headers: [:],
                finalURL: URL(string: "https://dav.example.com/Legado")!
            )
        ])
        let remote = try await WebDAVClient(transport: transport).upload(
            localFile,
            configuration: configuration,
            password: "secret"
        )
        #expect(remote.name == "a b#c.zip")

        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests[0].httpMethod == "MKCOL")
        #expect(requests[1].httpMethod == "PUT")
        let uploadURL = try #require(requests[1].url?.absoluteString)
        #expect(uploadURL.contains("a%20b%23c.zip"))
        #expect(!uploadURL.contains("a b"))
        #expect(requests[1].httpBody == payload)
    }

    @Test func directoryURLPercentEncodesDirectoryAndFileNameComponents() throws {
        let client = WebDAVClient()
        let url = try client.directoryURL(
            WebDAVConfiguration(
                urlString: "https://dav.example.com",
                username: "alice",
                remoteDirectory: "备份 #1"
            ),
            extraComponents: ["a b#c.zip"]
        )
        let absolute = url.absoluteString
        #expect(absolute.contains("%E5%A4%87%E4%BB%BD%20%231"))
        #expect(absolute.contains("a%20b%23c.zip"))
        #expect(!absolute.contains("a b"))
    }
}

// MARK: - Helpers

private func makeEntry(path: String, data: Data) -> BackupManifest.Entry {
    .init(
        path: path,
        kind: .json,
        byteCount: Int64(data.count),
        sha256: BackupArchiveWriter.sha256(data)
    )
}

private func makeManifest(entries: [BackupManifest.Entry] = []) -> BackupManifest {
    BackupManifest(
        appVersion: "test",
        schemaVersion: Int(LegadoDatabase.schemaVersion),
        entries: entries
    )
}

private func writeArchive(_ url: URL, entries: [(String, Data)], manifest: BackupManifest) throws {
    try? FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let archive = try Archive(url: url, accessMode: .create)
    for (path, data) in entries {
        try archive.addEntry(
            with: path,
            type: .file,
            uncompressedSize: Int64(data.count),
            modificationDate: Date(),
            permissions: 0o644,
            compressionMethod: .deflate
        ) { position, size in
            let start = Int(position)
            guard start >= 0, start < data.count, size > 0 else { return Data() }
            return data.subdata(in: start..<min(data.count, start + size))
        }
    }
    let manifestData = try BackupJSON.encode(manifest)
    try archive.addEntry(
        with: BackupManifest.manifestPath,
        type: .file,
        uncompressedSize: Int64(manifestData.count),
        modificationDate: Date(),
        permissions: 0o644,
        compressionMethod: .deflate
    ) { position, size in
        let start = Int(position)
        guard start >= 0, start < manifestData.count, size > 0 else { return Data() }
        return manifestData.subdata(in: start..<min(manifestData.count, start + size))
    }
}
