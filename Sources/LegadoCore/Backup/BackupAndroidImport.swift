import Foundation

/// Importer for Android Legado's JSON backup (`backup*.json`).
///
/// Android exports the same model field names used by this app's `Codable`
/// models, so every supported list is decoded leniently, re-encoded to the
/// native table payload shape and restored through the normal pipeline.
/// Device-bound data (servers/login info) and Android-only caches are skipped.
enum AndroidBackupImport {
    struct Result {
        var tables: [BackupTable: Data]
        var counts: [String: Int]
        var warnings: [String]
        var manifest: BackupManifest
        var scopes: [BackupScope]
    }

    struct TableSpec {
        var keys: [String]
        var table: BackupTable
        var decode: (Data) throws -> Any
    }

    static let knownRootKeys: Set<String> = [
        "bookSourceList", "bookList", "books", "bookGroupList", "bookGroups",
        "bookmarkList", "readRecordList", "rssSourceList", "rssStarList",
        "rssReadRecordList", "replaceRuleList", "txtTocRuleList", "httpTTSList",
        "keyboardAssistList", "searchHistory", "serverList", "appConfig", "readConfig",
        "version", "name"
    ]

    static func looksLikeAndroidBackup(_ data: Data) -> Bool {
        guard data.first != UInt8(ascii: "P") else { return false } // PK = native ZIP
        guard let text = decodeText(data),
              let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return false
        }
        return !knownRootKeys.isDisjoint(with: Set(root.keys))
    }

    static func parse(_ data: Data, appVersion: String) throws -> Result {
        guard let text = decodeText(data) else {
            throw BackupError.unsupportedAndroidBackup("文件编码无法识别")
        }
        guard let rawRoot = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
            throw BackupError.unsupportedAndroidBackup("不是有效的 JSON")
        }
        let root: [String: Any]
        if let dictionary = rawRoot as? [String: Any] {
            root = dictionary
        } else {
            throw BackupError.unsupportedAndroidBackup("顶层不是对象")
        }
        guard !knownRootKeys.isDisjoint(with: Set(root.keys)) else {
            throw BackupError.unsupportedAndroidBackup("未找到书源、书架等 Legado 数据字段")
        }

        var tables: [BackupTable: Data] = [:]
        var counts: [String: Int] = [:]
        var warnings: [String] = []
        var scopes: [BackupScope] = []
        var includedScopes = Set<BackupScope>()

        func array(for keys: [String]) -> [Any]? {
            for key in keys {
                if let value = root[key] as? [Any] { return value }
            }
            return nil
        }

        func importTable<T: Codable>(
            _ type: T.Type,
            table: BackupTable,
            keys: [String],
            scope: BackupScope
        ) {
            guard let items = array(for: keys) else { return }
            var decoded: [T] = []
            var failures = 0
            for (index, item) in items.enumerated() {
                guard JSONSerialization.isValidJSONObject(item),
                      let itemData = try? JSONSerialization.data(withJSONObject: item),
                      let value = try? BackupJSON.decode(T.self, from: itemData) else {
                    failures += 1
                    if warnings.count < 20 {
                        warnings.append("跳过无法解析的 \(keys.first ?? table.rawValue)[\(index)]")
                    }
                    continue
                }
                decoded.append(value)
            }
            guard let encoded = try? BackupJSON.encode(decoded) else { return }
            tables[table] = encoded
            counts[table.rawValue] = decoded.count
            includedScopes.insert(scope)
            if failures > 0 {
                warnings.append("\(keys.first ?? table.rawValue) 中有 \(failures) 条记录不兼容，已跳过")
            }
        }

        importTable(BookSource.self, table: .bookSources, keys: ["bookSourceList"], scope: .bookSources)
        importTable(Book.self, table: .books, keys: ["bookList", "books"], scope: .bookshelf)
        importTable(BookGroup.self, table: .bookGroups, keys: ["bookGroupList", "bookGroups"], scope: .bookGroups)
        importTable(Bookmark.self, table: .bookmarks, keys: ["bookmarkList"], scope: .bookmarks)
        importTable(ReadRecord.self, table: .readRecords, keys: ["readRecordList"], scope: .readRecords)
        importTable(RssSource.self, table: .rssSources, keys: ["rssSourceList"], scope: .rss)
        importTable(RssStar.self, table: .rssStars, keys: ["rssStarList"], scope: .rss)
        importTable(RssReadRecord.self, table: .rssReadRecords, keys: ["rssReadRecordList"], scope: .rss)
        importTable(ReplaceRule.self, table: .replaceRules, keys: ["replaceRuleList"], scope: .replaceRules)
        importTable(TxtTocRule.self, table: .txtTocRules, keys: ["txtTocRuleList"], scope: .txtTocRules)
        importTable(HttpTTS.self, table: .httpTTS, keys: ["httpTTSList"], scope: .otherRules)
        importTable(RuleSub.self, table: .ruleSubs, keys: ["ruleSubList"], scope: .otherRules)
        importTable(KeyboardAssist.self, table: .keyboardAssists, keys: ["keyboardAssistList"], scope: .otherRules)

        if root["serverList"] != nil {
            warnings.append("已跳过 Android 备份中的服务器/WebDAV 登录信息（不导入凭证）")
        }
        if root["searchHistory"] != nil {
            warnings.append("已跳过 Android 搜索历史")
        }
        if root["readConfig"] != nil || root["appConfig"] != nil {
            warnings.append("Android 界面设置与 iOS 不通用，已跳过；请在 iOS 设置中重新调整")
        }
        if tables[.chapters] == nil {
            warnings.append("Android 备份不包含章节目录，恢复后打开书籍时会重新加载目录")
        }

        scopes = BackupScope.allCases.filter { includedScopes.contains($0) }
        let manifest = BackupManifest(
            createdAt: Date(),
            appVersion: appVersion,
            platform: "android",
            schemaVersion: 0,
            counts: counts,
            includedScopes: scopes.map(\.rawValue),
            excludedScopes: BackupScope.allCases.filter { !includedScopes.contains($0) }.map(\.rawValue),
            entries: [],
            notes: ["android-json"]
        )
        guard !tables.isEmpty else {
            throw BackupError.nothingToRestore
        }
        return Result(tables: tables, counts: counts, warnings: warnings, manifest: manifest, scopes: scopes)
    }

    static func decodeText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        for name in ["gb18030", "gbk", "big5"] {
            if let encoding = HTTPTextDecoder.encoding(named: name),
               let text = String(data: data, encoding: encoding) {
                return text
            }
        }
        return String(data: data, encoding: .unicode)
    }
}
