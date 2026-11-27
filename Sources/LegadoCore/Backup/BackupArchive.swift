import Foundation
import CryptoKit
import ZIPFoundation

/// Writes the native backup archive: `manifest.json` plus JSON payloads and
/// binary files. The manifest is the last entry and carries SHA-256 digests,
/// sizes and the format version needed by validation on restore.
enum BackupArchiveWriter {
    struct FileItem {
        var archivePath: String
        var sourceURL: URL

        init(archivePath: String, sourceURL: URL) {
            self.archivePath = archivePath
            self.sourceURL = sourceURL
        }
    }

    static func write(
        json: [String: Data],
        files: [FileItem],
        manifest: BackupManifest,
        to archiveURL: URL,
        limits: BackupLimits = .standard,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> BackupManifest {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: archiveURL.path) {
            try fileManager.removeItem(at: archiveURL)
        }

        var entries: [BackupManifest.Entry] = []
        var total: Int64 = 0
        var collected: [(path: String, data: Data?, url: URL?, size: Int64, digest: String)] = []

        for path in json.keys.sorted() {
            guard let data = json[path] else { continue }
            guard Int64(data.count) <= limits.maximumEntryBytes else {
                throw BackupError.entryTooLarge(path: path, bytes: Int64(data.count), limit: limits.maximumEntryBytes)
            }
            let digest = sha256(data)
            entries.append(.init(path: path, kind: .json, byteCount: Int64(data.count), sha256: digest))
            collected.append((path, data, nil, Int64(data.count), digest))
            total += Int64(data.count)
        }

        for item in files.sorted(by: { $0.archivePath < $1.archivePath }) {
            guard fileManager.fileExists(atPath: item.sourceURL.path) else {
                throw BackupError.fileNotFound(item.sourceURL.path)
            }
            let attributes = try fileManager.attributesOfItem(atPath: item.sourceURL.path)
            let size = Int64((attributes[.size] as? NSNumber)?.int64Value ?? 0)
            guard size <= limits.maximumEntryBytes else {
                throw BackupError.entryTooLarge(path: item.archivePath, bytes: size, limit: limits.maximumEntryBytes)
            }
            let digest = try sha256(file: item.sourceURL)
            entries.append(.init(path: item.archivePath, kind: .file, byteCount: size, sha256: digest))
            collected.append((item.archivePath, nil, item.sourceURL, size, digest))
            total += size
        }

        var manifest = manifest
        manifest.entries = entries.sorted { $0.path < $1.path }
        let manifestData = try BackupJSON.encode(manifest)
        let manifestDigest = sha256(manifestData)

        guard let archive = try? Archive(url: archiveURL, accessMode: .create) else {
            throw BackupError.writeFailure("无法创建 ZIP 归档")
        }

        var completed: Int64 = 0
        for item in collected {
            try Task.checkCancellation()
            let provider: Provider
            if let data = item.data {
                provider = dataProvider(data)
            } else if let url = item.url {
                provider = try fileProvider(url)
            } else {
                continue
            }
            try archive.addEntry(
                with: item.path,
                type: .file,
                uncompressedSize: item.size,
                modificationDate: Date(),
                permissions: 0o644,
                compressionMethod: item.data == nil ? .none : .deflate,
                provider: provider
            )
            completed += item.size
            progress?(completed, total + Int64(manifestData.count))
        }
        try Task.checkCancellation()

        try archive.addEntry(
            with: BackupManifest.manifestPath,
            type: .file,
            uncompressedSize: Int64(manifestData.count),
            modificationDate: Date(),
            permissions: 0o644,
            compressionMethod: .deflate,
            provider: dataProvider(manifestData)
        )
        _ = manifestDigest
        progress?(total + Int64(manifestData.count), total + Int64(manifestData.count))
        return manifest
    }

    private static func dataProvider(_ data: Data) -> Provider {
        { position, size in
            let start = Int(position)
            guard start >= 0, start < data.count, size > 0 else { return Data() }
            let end = min(data.count, start + size)
            return data.subdata(in: start..<end)
        }
    }

    private static func fileProvider(_ url: URL) throws -> Provider {
        let handle = try FileHandle(forReadingFrom: url)
        return { position, size in
            try handle.seek(toOffset: UInt64(max(0, position)))
            return try handle.read(upToCount: size) ?? Data()
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(file url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw BackupError.unreadableFile(url.path)
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Fully extracted and verified archive, kept in a caller-provided work directory.
struct ExtractedBackup {
    var manifest: BackupManifest
    var directory: URL
    var entries: [BackupManifest.Entry]
    var archiveBytes: Int64

    func data(for path: String) throws -> Data? {
        guard entries.contains(where: { $0.path == path }) else { return nil }
        let url = directory.appendingPathComponent(path)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return data
    }

    func data(for table: BackupTable) throws -> Data? {
        try data(for: table.entryPath)
    }

    func fileURL(_ path: String) -> URL {
        directory.appendingPathComponent(path)
    }
}

enum BackupArchiveReader {
    /// Reads only `manifest.json` for the restore preview.
    static func preview(_ archiveURL: URL, limits: BackupLimits = .standard) throws -> (BackupManifest, Int64) {
        let archiveBytes = try validateArchiveFile(archiveURL, limits: limits)
        guard let archive = try? Archive(url: archiveURL, accessMode: .read) else {
            throw BackupError.notAnArchive
        }
        guard let entry = archive[BackupManifest.manifestPath] else {
            throw BackupError.missingManifest
        }
        guard entry.uncompressedSize <= UInt64(limits.maximumJSONEntryBytes) else {
            throw BackupError.entryTooLarge(
                path: BackupManifest.manifestPath,
                bytes: Int64(entry.uncompressedSize),
                limit: limits.maximumJSONEntryBytes
            )
        }
        var data = Data()
        _ = try archive.extract(entry) { data.append($0) }
        let manifest = try decodeManifest(data)
        try validate(manifest: manifest, limits: limits)
        return (manifest, archiveBytes)
    }

    static func extract(
        _ archiveURL: URL,
        to workDirectory: URL,
        limits: BackupLimits = .standard,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) throws -> ExtractedBackup {
        let archiveBytes = try validateArchiveFile(archiveURL, limits: limits)
        guard let archive = try? Archive(url: archiveURL, accessMode: .read) else {
            throw BackupError.notAnArchive
        }

        var entries: [Entry] = []
        var seen = Set<String>()
        var total: Int64 = 0
        for entry in archive {
            try Task.checkCancellation()
            try validatePath(entry.path)
            guard seen.insert(entry.path).inserted else {
                throw BackupError.duplicateEntry(entry.path)
            }
            guard entry.type == .file else {
                throw BackupError.corruptArchive("包含不支持的条目类型：\(entry.path)")
            }
            guard entries.count < limits.maximumEntries else {
                throw BackupError.tooManyEntries(entries.count + 1)
            }
            let size = Int64(entry.uncompressedSize)
            guard size <= limits.maximumEntryBytes else {
                throw BackupError.entryTooLarge(path: entry.path, bytes: size, limit: limits.maximumEntryBytes)
            }
            total += size
            guard total <= limits.maximumExtractedBytes else {
                throw BackupError.archiveTooLarge(bytes: total, limit: limits.maximumExtractedBytes)
            }
            entries.append(entry)
        }
        guard let manifestEntry = entries.first(where: { $0.path == BackupManifest.manifestPath }) else {
            throw BackupError.missingManifest
        }
        guard Int64(manifestEntry.uncompressedSize) <= limits.maximumJSONEntryBytes else {
            throw BackupError.entryTooLarge(
                path: BackupManifest.manifestPath,
                bytes: Int64(manifestEntry.uncompressedSize),
                limit: limits.maximumJSONEntryBytes
            )
        }

        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: workDirectory.path) {
            try fileManager.removeItem(at: workDirectory)
        }
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)

        var manifestData = Data()
        _ = try archive.extract(manifestEntry) { manifestData.append($0) }
        let manifest = try decodeManifest(manifestData)
        try validate(manifest: manifest, limits: limits)

        let manifestPaths = Set(manifest.entries.map(\.path))
        let archivePaths = Set(entries.map(\.path)).subtracting([BackupManifest.manifestPath])
        if let extra = archivePaths.subtracting(manifestPaths).sorted().first {
            throw BackupError.corruptArchive("manifest 未列出的条目：\(extra)")
        }
        if let missing = manifestPaths.subtracting(archivePaths).sorted().first {
            throw BackupError.missingEntry(missing)
        }

        let entryByPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
        var completed: Int64 = 0
        for expected in manifest.entries.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            guard let entry = entryByPath[expected.path] else { throw BackupError.missingEntry(expected.path) }
            guard Int64(entry.uncompressedSize) == expected.byteCount else {
                throw BackupError.corruptArchive("条目大小不一致：\(expected.path)")
            }
            try validatePath(expected.path)
            let destination = workDirectory.appendingPathComponent(expected.path)
            try ensureInside(destination, root: workDirectory)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            do {
                _ = try archive.extract(entry, to: destination)
            } catch {
                throw BackupError.corruptArchive("解压 \(expected.path) 失败：\(error.localizedDescription)")
            }
            let attributes = try fileManager.attributesOfItem(atPath: destination.path)
            let actualSize = Int64((attributes[.size] as? NSNumber)?.int64Value ?? -1)
            guard actualSize == expected.byteCount else {
                throw BackupError.corruptArchive("解压大小不一致：\(expected.path)")
            }
            let digest = try BackupArchiveWriter.sha256(file: destination)
            guard digest == expected.sha256 else {
                throw BackupError.checksumMismatch(expected.path)
            }
            completed += expected.byteCount
            progress?(completed, max(total, 1))
        }

        return ExtractedBackup(manifest: manifest, directory: workDirectory, entries: manifest.entries, archiveBytes: archiveBytes)
    }

    // MARK: Validation helpers

    static func validateArchiveFile(_ url: URL, limits: BackupLimits) throws -> Int64 {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { throw BackupError.fileNotFound(url.path) }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            throw BackupError.unreadableFile(url.path)
        }
        guard (attributes[.type] as? FileAttributeType) == .typeRegular else {
            throw BackupError.notAnArchive
        }
        let size = Int64((attributes[.size] as? NSNumber)?.int64Value ?? 0)
        guard size > 0 else { throw BackupError.notABackup }
        guard size <= limits.maximumArchiveBytes else {
            throw BackupError.archiveTooLarge(bytes: size, limit: limits.maximumArchiveBytes)
        }
        return size
    }

    static func validatePath(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count <= 1_024 else { throw BackupError.unsafePath(path) }
        guard !path.hasPrefix("/"), !path.hasPrefix("\\"), !path.contains("\\"), !path.contains("\0") else {
            throw BackupError.unsafePath(path)
        }
        guard !path.contains("://") else { throw BackupError.unsafePath(path) }
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw BackupError.unsafePath(path)
            }
        }
    }

    private static func ensureInside(_ url: URL, root: URL) throws {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") else {
            throw BackupError.unsafePath(url.lastPathComponent)
        }
    }

    static func decodeManifest(_ data: Data) throws -> BackupManifest {
        let stripped = data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(data.dropFirst(3)) : data
        do {
            return try BackupJSON.decode(BackupManifest.self, from: stripped)
        } catch {
            throw BackupError.notABackup
        }
    }

    static func validate(manifest: BackupManifest, limits: BackupLimits) throws {
        guard manifest.format == BackupManifest.formatIdentifier else {
            throw BackupError.unsupportedFormat(manifest.format)
        }
        guard manifest.formatVersion >= 1 else {
            throw BackupError.unsupportedFormat("\(manifest.formatVersion)")
        }
        guard manifest.formatVersion <= BackupManifest.currentFormatVersion else {
            throw BackupError.unsupportedVersion(manifest.formatVersion)
        }
        guard manifest.entries.count <= limits.maximumEntries else {
            throw BackupError.tooManyEntries(manifest.entries.count)
        }
        var paths = Set<String>()
        for entry in manifest.entries {
            try validatePath(entry.path)
            guard paths.insert(entry.path).inserted else { throw BackupError.duplicateEntry(entry.path) }
            guard entry.byteCount >= 0 else { throw BackupError.corruptArchive("条目大小为负数：\(entry.path)") }
            guard entry.byteCount <= limits.maximumEntryBytes else {
                throw BackupError.entryTooLarge(path: entry.path, bytes: entry.byteCount, limit: limits.maximumEntryBytes)
            }
            guard entry.sha256.count == 64, entry.sha256.allSatisfy({ $0.isHexDigit }) else {
                throw BackupError.corruptArchive("条目校验值无效：\(entry.path)")
            }
        }
    }
}
