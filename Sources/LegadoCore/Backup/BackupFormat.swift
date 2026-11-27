import Foundation

/// A logical slice of user data that can be included in or excluded from a backup.
public enum BackupScope: String, CaseIterable, Codable, Hashable, Sendable {
    case bookSources
    case bookshelf
    case chapters
    case bookGroups
    case bookmarks
    case readRecords
    case bookNotes
    case rss
    case replaceRules
    case txtTocRules
    case otherRules
    case settings
    case localBooks
    case readerBackground
    case readerFonts

    public var title: String {
        switch self {
        case .bookSources: "书源"
        case .bookshelf: "书架与阅读进度"
        case .chapters: "章节目录"
        case .bookGroups: "书架分组"
        case .bookmarks: "书签"
        case .bookNotes: "书籍笔记"
        case .readRecords: "阅读记录"
        case .rss: "RSS 订阅、收藏与已读"
        case .replaceRules: "净化规则"
        case .txtTocRules: "TXT 目录规则"
        case .otherRules: "朗读、订阅源、键盘与词典规则"
        case .settings: "阅读与界面设置"
        case .localBooks: "本地导入的 TXT / EPUB 文件"
        case .readerBackground: "阅读背景图片"
        case .readerFonts: "导入的阅读字体"
        }
    }

    public var detail: String {
        switch self {
        case .bookSources: "书籍搜索与正文解析规则"
        case .bookshelf: "书名、作者、封面地址与最近阅读位置"
        case .chapters: "已缓存的章节目录（本地书会按新容器重定位）"
        case .bookGroups: "分组名称与排序"
        case .bookmarks: "章节书签"
        case .readRecords: "阅读时长与最后阅读时间"
        case .rss: "订阅源、收藏文章与 RSS 已读记录；不包含抓取到的文章缓存"
        case .bookNotes: "摘录、想法与章节位置；与书签分开保存"
        case .replaceRules: "正文净化规则及启用状态"
        case .txtTocRules: "TXT 章节匹配规则"
        case .otherRules: "HTTP 朗读、规则订阅源、键盘助手"
        case .settings: "阅读排版、主题、翻页等偏好；密钥与凭证除外"
        case .localBooks: "文件保存在备份内，恢复后指向当前 App 容器"
        case .readerBackground: "自定义阅读背景 JPEG"
        case .readerFonts: "字体文件保存在备份内"
        }
    }

    /// Data that is never written into an archive, regardless of the selection.
    public static let alwaysExcluded = [
        "Cookie 与网页登录状态",
        "设备 ID、书架同步设备与登录凭证",
        "服务器 / WebDAV 密码",
        "搜索历史缓存、正文与图片缓存",
        "RSS 抓取到的文章缓存与封面缓存"
    ]
}

/// Which scopes a user chose when creating a backup. `excluded` is stored so
/// that scopes added in later versions default to included.
public struct BackupSelection: Codable, Hashable, Sendable {
    public var excluded: Set<BackupScope>

    public init(excluded: Set<BackupScope> = []) {
        self.excluded = excluded
    }

    public func includes(_ scope: BackupScope) -> Bool {
        !excluded.contains(scope)
    }

    public mutating func set(_ scope: BackupScope, included: Bool) {
        if included { excluded.remove(scope) } else { excluded.insert(scope) }
    }

    public var includedScopes: [BackupScope] {
        BackupScope.allCases.filter(includes)
    }

    public static let all = BackupSelection()
}

/// Physical/logical payload sections of the native archive format.
public enum BackupTable: String, CaseIterable, Codable, Hashable, Sendable {
    case bookSources = "book-sources"
    case books = "books"
    case chapters = "chapters"
    case bookGroups = "book-groups"
    case bookmarks = "bookmarks"
    case readRecords = "read-records"
    case rssSources = "rss-sources"
    case rssStars = "rss-stars"
    case rssReadRecords = "rss-read-records"
    case replaceRules = "replace-rules"
    case txtTocRules = "txt-toc-rules"
    case httpTTS = "http-tts"
    case ruleSubs = "rule-subs"
    case keyboardAssists = "keyboard-assists"
    case settings = "settings"
    case bookNotes = "book-notes"

    public var scope: BackupScope {
        switch self {
        case .bookSources: .bookSources
        case .books: .bookshelf
        case .chapters: .chapters
        case .bookGroups: .bookGroups
        case .bookmarks: .bookmarks
        case .readRecords: .readRecords
        case .bookNotes: .bookNotes
        case .rssSources, .rssStars, .rssReadRecords: .rss
        case .replaceRules: .replaceRules
        case .txtTocRules: .txtTocRules
        case .httpTTS, .ruleSubs, .keyboardAssists: .otherRules
        case .settings: .settings
        }
    }

    /// Tables that live in `legado.sqlite3`. Replace rules and settings are files/defaults.
    public var isDatabaseTable: Bool {
        switch self {
        case .bookNotes: false
        case .replaceRules, .settings: false
        default: true
        }
    }

    public var entryPath: String { "data/\(rawValue).json" }
}

public struct BackupLimits: Sendable, Equatable {
    public var maximumArchiveBytes: Int64
    public var maximumEntryBytes: Int64
    public var maximumExtractedBytes: Int64
    public var maximumEntries: Int
    public var maximumJSONEntryBytes: Int64

    public init(
        maximumArchiveBytes: Int64 = 8 * 1_024 * 1_024 * 1_024,
        maximumEntryBytes: Int64 = 4 * 1_024 * 1_024 * 1_024,
        maximumExtractedBytes: Int64 = 8 * 1_024 * 1_024 * 1_024,
        maximumEntries: Int = 20_000,
        maximumJSONEntryBytes: Int64 = 256 * 1_024 * 1_024
    ) {
        self.maximumArchiveBytes = maximumArchiveBytes
        self.maximumEntryBytes = maximumEntryBytes
        self.maximumExtractedBytes = maximumExtractedBytes
        self.maximumEntries = maximumEntries
        self.maximumJSONEntryBytes = maximumJSONEntryBytes
    }

    public static let standard = BackupLimits()
}

public struct BackupManifest: Codable, Hashable, Sendable {
    public static let formatIdentifier = "legado-ios-backup"
    public static let currentFormatVersion = 1
    public static let manifestPath = "manifest.json"

    public struct Entry: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Hashable, Sendable {
            case json
            case file
        }

        public var path: String
        public var kind: Kind
        public var byteCount: Int64
        public var sha256: String

        public init(path: String, kind: Kind, byteCount: Int64, sha256: String) {
            self.path = path
            self.kind = kind
            self.byteCount = byteCount
            self.sha256 = sha256
        }
    }

    public var format: String
    public var formatVersion: Int
    public var createdAt: Date
    public var appVersion: String
    public var platform: String
    public var schemaVersion: Int
    public var counts: [String: Int]
    public var includedScopes: [String]
    public var excludedScopes: [String]
    public var entries: [Entry]
    public var notes: [String]

    public init(
        format: String = BackupManifest.formatIdentifier,
        formatVersion: Int = BackupManifest.currentFormatVersion,
        createdAt: Date = Date(),
        appVersion: String,
        platform: String = "ios",
        schemaVersion: Int,
        counts: [String: Int] = [:],
        includedScopes: [String] = [],
        excludedScopes: [String] = [],
        entries: [Entry] = [],
        notes: [String] = []
    ) {
        self.format = format
        self.formatVersion = formatVersion
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.platform = platform
        self.schemaVersion = schemaVersion
        self.counts = counts
        self.includedScopes = includedScopes
        self.excludedScopes = excludedScopes
        self.entries = entries
        self.notes = notes
    }

    public func includes(scope: BackupScope) -> Bool {
        includedScopes.contains(scope.rawValue)
    }

    public func entryPaths() -> Set<String> {
        Set(entries.map(\.path))
    }
}

public enum BackupPreviewKind: String, Sendable, Hashable {
    case nativeArchive
    case androidJSON
}

public struct BackupPreview: Sendable, Hashable {
    public var kind: BackupPreviewKind
    public var archiveURL: URL
    public var manifest: BackupManifest
    public var archiveBytes: Int64
    public var warnings: [String]

    public init(kind: BackupPreviewKind, archiveURL: URL, manifest: BackupManifest, archiveBytes: Int64, warnings: [String]) {
        self.kind = kind
        self.archiveURL = archiveURL
        self.manifest = manifest
        self.archiveBytes = archiveBytes
        self.warnings = warnings
    }

    public var isNativeFormat: Bool { kind == .nativeArchive }
}

public struct BackupProgress: Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable {
        case preparing
        case collectingData
        case writingArchive
        case readingArchive
        case restoringData
        case restoringFiles
        case restoringSettings
        case finished
    }

    public var phase: Phase
    public var completed: Int64
    public var total: Int64
    public var message: String

    public init(phase: Phase, completed: Int64 = 0, total: Int64 = 0, message: String = "") {
        self.phase = phase
        self.completed = completed
        self.total = total
        self.message = message
    }

    public var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, max(0, Double(completed) / Double(total)))
    }
}

public struct BackupRestoreReport: Sendable, Hashable {
    public var manifest: BackupManifest
    public var restoredTables: [BackupTable]
    public var restoredFileCount: Int
    public var restoredBytes: Int64
    public var restoredSettingsCount: Int
    public var warnings: [String]

    public init(
        manifest: BackupManifest,
        restoredTables: [BackupTable],
        restoredFileCount: Int,
        restoredBytes: Int64,
        restoredSettingsCount: Int,
        warnings: [String]
    ) {
        self.manifest = manifest
        self.restoredTables = restoredTables
        self.restoredFileCount = restoredFileCount
        self.restoredBytes = restoredBytes
        self.restoredSettingsCount = restoredSettingsCount
        self.warnings = warnings
    }
}

/// Type-level explicit confirmation. A restore cannot be started without it.
public struct RestoreConfirmation: Sendable, Hashable {
    public enum Mode: String, Sendable, Hashable {
        case replaceAllData
    }

    public let mode: Mode

    private init(mode: Mode) { self.mode = mode }

    /// Acknowledgement that the current shelf, sources, rules, bookmarks,
    /// records, selected settings and selected local files will be replaced.
    public static let replaceAllData = RestoreConfirmation(mode: .replaceAllData)
}

public struct BackupRestoreRequest: Sendable, Hashable {
    public var archiveURL: URL
    public var confirmation: RestoreConfirmation

    public init(archiveURL: URL, confirmation: RestoreConfirmation) {
        self.archiveURL = archiveURL
        self.confirmation = confirmation
    }
}

public struct LocalBackupEntry: Sendable, Hashable, Identifiable {
    public var url: URL
    public var createdAt: Date
    public var byteCount: Int64

    public var id: URL { url }
    public var name: String { url.lastPathComponent }

    public init(url: URL, createdAt: Date, byteCount: Int64) {
        self.url = url
        self.createdAt = createdAt
        self.byteCount = byteCount
    }
}

public enum BackupError: Error, LocalizedError, Equatable, Sendable {
    case fileNotFound(String)
    case unreadableFile(String)
    case notAnArchive
    case notABackup
    case unsupportedFormat(String)
    case unsupportedVersion(Int)
    case corruptArchive(String)
    case unsafePath(String)
    case duplicateEntry(String)
    case missingManifest
    case missingEntry(String)
    case entryTooLarge(path: String, bytes: Int64, limit: Int64)
    case archiveTooLarge(bytes: Int64, limit: Int64)
    case tooManyEntries(Int)
    case checksumMismatch(String)
    case invalidPayload(path: String, reason: String)
    case confirmationRequired
    case writeFailure(String)
    case databaseFailure(String)
    case rollbackFailed(primary: String, rollback: String)
    case cancelled
    case invalidLocalFile(String)
    case unsupportedAndroidBackup(String)
    case nothingToRestore

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path): "找不到文件：\(path)"
        case .unreadableFile(let path): "无法读取文件：\(path)"
        case .notAnArchive: "所选文件不是 ZIP 备份"
        case .notABackup: "所选文件不是阅读备份，或缺少 manifest.json"
        case .unsupportedFormat(let format): "不支持的备份格式：\(format)"
        case .unsupportedVersion(let version): "备份版本 \(version) 高于当前 App 支持的版本"
        case .corruptArchive(let detail): "备份文件已损坏：\(detail)"
        case .unsafePath(let path): "备份包含不安全的路径：\(path)"
        case .duplicateEntry(let path): "备份包含重复条目：\(path)"
        case .missingManifest: "备份缺少 manifest.json"
        case .missingEntry(let path): "备份缺少条目：\(path)"
        case .entryTooLarge(let path, let bytes, let limit):
            "备份条目 \(path) 解压后为 \(bytes) 字节，超过 \(limit) 字节上限"
        case .archiveTooLarge(let bytes, let limit): "备份大小 \(bytes) 字节超过 \(limit) 字节上限"
        case .tooManyEntries(let count): "备份包含 \(count) 个条目，超过上限"
        case .checksumMismatch(let path): "备份条目校验失败：\(path)"
        case .invalidPayload(let path, let reason): "无法解析备份数据 \(path)：\(reason)"
        case .confirmationRequired: "需要确认覆盖当前数据后才能恢复"
        case .writeFailure(let detail): "写入备份失败：\(detail)"
        case .databaseFailure(let detail): "数据库操作失败：\(detail)"
        case .rollbackFailed(let primary, let rollback):
            "\(primary)。回滚也失败：\(rollback)。请从本地备份重新恢复或重启 App。"
        case .cancelled: "操作已取消"
        case .invalidLocalFile(let name): "备份中的本地书文件无效：\(name)"
        case .unsupportedAndroidBackup(let detail): "无法识别 Android 备份 JSON：\(detail)"
        case .nothingToRestore: "备份中没有可恢复的数据"
        }
    }
}

enum BackupJSON {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder().decode(type, from: data)
    }
}
