import CoreFoundation
import Foundation

/// Abstraction over `UserDefaults` so settings capture/apply is testable.
public protocol BackupSettingsPlatform: AnyObject {
    func object(forKey key: String) -> Any?
    func setObject(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
    func dictionaryRepresentation() -> [String: Any]
}

extension UserDefaults: BackupSettingsPlatform {
    public func setObject(_ value: Any?, forKey key: String) {
        set(value, forKey: key)
    }
}

/// A single defaults value, restricted to property-list-like types.
public enum BackupSettingValue: Codable, Hashable, Sendable {
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case string(String)
    case data(Data)
    case plist(Data)

    private enum CodingKeys: String, CodingKey {
        case type, value
    }

    private enum Kind: String, Codable {
        case bool, integer, double, string, data, plist
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .bool: self = .bool(try container.decode(Bool.self, forKey: .value))
        case .integer: self = .integer(try container.decode(Int64.self, forKey: .value))
        case .double: self = .double(try container.decode(Double.self, forKey: .value))
        case .string: self = .string(try container.decode(String.self, forKey: .value))
        case .data: self = .data(try container.decode(Data.self, forKey: .value))
        case .plist: self = .plist(try container.decode(Data.self, forKey: .value))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .bool(let value):
            try container.encode(Kind.bool, forKey: .type)
            try container.encode(value, forKey: .value)
        case .integer(let value):
            try container.encode(Kind.integer, forKey: .type)
            try container.encode(value, forKey: .value)
        case .double(let value):
            try container.encode(Kind.double, forKey: .type)
            try container.encode(value, forKey: .value)
        case .string(let value):
            try container.encode(Kind.string, forKey: .type)
            try container.encode(value, forKey: .value)
        case .data(let value):
            try container.encode(Kind.data, forKey: .type)
            try container.encode(value, forKey: .value)
        case .plist(let value):
            try container.encode(Kind.plist, forKey: .type)
            try container.encode(value, forKey: .value)
        }
    }

    var objectValue: Any {
        switch self {
        case .bool(let value): value
        case .integer(let value): NSNumber(value: value)
        case .double(let value): value
        case .string(let value): value
        case .data(let value): value
        case .plist(let value): (try? PropertyListSerialization.propertyList(from: value, format: nil)) ?? Data()
        }
    }
}

public struct BackupSettingsSnapshot: Codable, Hashable, Sendable {
    public var capturedAt: Date
    public var values: [String: BackupSettingValue]
    /// Keys deliberately omitted (secrets, ephemeral state, credentials).
    public var excludedKeys: [String]
    /// Non-fatal notes shown after restore.
    public var warnings: [String]

    public init(
        capturedAt: Date = Date(),
        values: [String: BackupSettingValue] = [:],
        excludedKeys: [String] = [],
        warnings: [String] = []
    ) {
        self.capturedAt = capturedAt
        self.values = values
        self.excludedKeys = excludedKeys
        self.warnings = warnings
    }

    public var count: Int { values.count }
}

enum BackupSettingsCodec {
    static let maximumValueBytes = 1_024 * 1_024

    static let exactExclusions: Set<String> = [
        "pendingBookReadingProgress",
        "legado.backup.webdav.configuration.v1",
        "legado.backup.configuration.v1",
        "legado.applicationSettings.v1" // legacy duplicate of the current blob; migrated by ApplicationSettingsStore
    ]

    static let systemPrefixes = ["NS", "Apple", "com.apple", "AK", "SKAdNetwork", "metrics", "WebKit"]

    static let secretFragments = [
        "cookie", "password", "passwd", "secret", "credential", "authorization",
        "bearer", "token", "apikey", "api_key", "privatekey", "session", "logininfo",
        "deviceid", "device_id"
    ]

    static func isExcluded(key: String) -> Bool {
        if exactExclusions.contains(key) { return true }
        if systemPrefixes.contains(where: { key.hasPrefix($0) }) { return true }
        let lower = key.lowercased()
        if secretFragments.contains(where: { lower.contains($0) }) { return true }
        return false
    }

    static func capture(from platform: BackupSettingsPlatform) -> BackupSettingsSnapshot {
        var snapshot = BackupSettingsSnapshot()
        var excluded: [String] = []
        let objects = platform.dictionaryRepresentation()

        for key in objects.keys.sorted() {
            guard let raw = objects[key] else { continue }
            if isExcluded(key: key) {
                excluded.append(key)
                continue
            }
            guard let value = value(from: raw, key: key, warnings: &snapshot.warnings) else {
                excluded.append(key)
                continue
            }
            snapshot.values[key] = value
        }
        snapshot.excludedKeys = excluded.sorted()
        snapshot.values = sanitizeNetworkSettings(snapshot.values, warnings: &snapshot.warnings)
        return snapshot
    }

    static func apply(_ snapshot: BackupSettingsSnapshot, to platform: BackupSettingsPlatform) throws {
        for key in snapshot.values.keys.sorted() {
            guard isRestorableKey(key) else { continue }
            guard let value = snapshot.values[key] else { continue }
            platform.setObject(value.objectValue, forKey: key)
        }
    }

    static func isRestorableKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 512 && !key.contains("\n") && !key.contains("\0")
    }

    private static func value(from raw: Any, key: String, warnings: inout [String]) -> BackupSettingValue? {
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            switch String(cString: number.objCType) {
            case "d", "f":
                return .double(number.doubleValue)
            default:
                return .integer(number.int64Value)
            }
        }
        if let string = raw as? String {
            guard string.utf8.count <= maximumValueBytes else {
                warnings.append("设置 \(key) 过大，已跳过")
                return nil
            }
            return .string(string)
        }
        if let data = raw as? Data {
            guard data.count <= maximumValueBytes else {
                warnings.append("设置 \(key) 过大，已跳过")
                return nil
            }
            return .data(data)
        }
        if raw is [Any] || raw is [String: Any] || raw is [AnyHashable: Any] {
            guard PropertyListSerialization.propertyList(raw, isValidFor: .binary),
                  let data = try? PropertyListSerialization.data(fromPropertyList: raw, format: .binary, options: 0),
                  data.count <= maximumValueBytes else {
                warnings.append("设置 \(key) 无法序列化，已跳过")
                return nil
            }
            return .plist(data)
        }
        return nil
    }

    /// Removes credentials embedded in the proxy URL (`user:pass@host`).
    private static func sanitizeNetworkSettings(
        _ values: [String: BackupSettingValue],
        warnings: inout [String]
    ) -> [String: BackupSettingValue] {
        var values = values
        let keys = [ApplicationSettingsStore.key, "legado.applicationSettings.v1"]
        for key in keys {
            guard case .data(let data)? = values[key],
                  var settings = try? JSONDecoder().decode(ApplicationSettings.self, from: data) else { continue }
            guard let redacted = redactUserInfo(settings.proxy) else { continue }
            settings.proxy = redacted
            if let encoded = try? JSONEncoder().encode(settings) {
                values[key] = .data(encoded)
                warnings.append("已从备份的代理设置中移除登录凭证")
            }
        }
        return values
    }

    private static func redactUserInfo(_ proxy: String) -> String? {
        let trimmed = proxy.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed),
              components.user != nil || components.password != nil else { return nil }
        components.user = nil
        components.password = nil
        return components.string
    }
}
