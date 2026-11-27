import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Security
import CryptoKit

// MARK: - Configuration

public struct WebDAVConfiguration: Codable, Hashable, Sendable {
    public var urlString: String
    public var username: String
    /// Optional sub-directory below the WebDAV root, e.g. `Legado/backup`.
    public var remoteDirectory: String
    public var autoUpload: Bool

    public init(urlString: String, username: String = "", remoteDirectory: String = "Legado", autoUpload: Bool = false) {
        self.urlString = urlString
        self.username = username
        self.remoteDirectory = remoteDirectory
        self.autoUpload = autoUpload
    }

    public var serverURL: URL? {
        URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public var directoryComponents: [String] {
        remoteDirectory.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    public var displayName: String {
        guard let url = serverURL else { return urlString }
        return "\(url.host ?? urlString)\(directoryComponents.isEmpty ? "" : "/" + directoryComponents.joined(separator: "/"))"
    }

    public func normalized() throws -> WebDAVConfiguration {
        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw WebDAVError.invalidConfiguration("请填写 WebDAV 地址") }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else {
            throw WebDAVError.invalidConfiguration("WebDAV 地址必须以 http:// 或 https:// 开头")
        }
        guard url.query == nil, url.fragment == nil else {
            throw WebDAVError.invalidConfiguration("WebDAV 地址不能包含查询参数或锚点")
        }
        var normalizedDirectory: [String] = []
        for component in remoteDirectory.split(separator: "/").map(String.init) {
            guard component != ".", component != ".." else {
                throw WebDAVError.invalidConfiguration("远程目录不能包含 . 或 ..")
            }
            guard !component.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            normalizedDirectory.append(component)
        }
        var trimmedURL = raw
        while trimmedURL.hasSuffix("/") { trimmedURL.removeLast() }
        var copy = self
        copy.urlString = trimmedURL
        copy.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.remoteDirectory = normalizedDirectory.joined(separator: "/")
        return copy
    }

    /// Stable key for credential lookup.
    public var credentialAccount: String {
        let digest = SHA256.hash(data: Data("\(urlString)\u{0}\(username)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

public enum WebDAVError: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case missingPassword
    case unauthorized(status: Int)
    case http(method: String, status: Int, path: String)
    case transport(String)
    case malformedListing(String)
    case remoteFileTooLarge(bytes: Int64, limit: Int64)
    case missingLocalFile(String)
    case keychain(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail): detail
        case .missingPassword: "请先填写 WebDAV 密码并保存"
        case .unauthorized(let status): "WebDAV 登录失败（HTTP \(status)），请检查用户名与密码"
        case .http(let method, let status, let path): "WebDAV \(method) \(path) 返回 HTTP \(status)"
        case .transport(let detail): "无法连接 WebDAV：\(detail)"
        case .malformedListing(let detail): "无法解析 WebDAV 目录：\(detail)"
        case .remoteFileTooLarge(let bytes, let limit): "远程文件 \(bytes) 字节超过 \(limit) 字节上限"
        case .missingLocalFile(let path): "本地文件不存在：\(path)"
        case .keychain(let status): "钥匙串操作失败（\(status)）"
        }
    }
}

// MARK: - Credentials

public protocol WebDAVCredentialStore: AnyObject {
    func password(for configuration: WebDAVConfiguration) throws -> String?
    func setPassword(_ password: String?, for configuration: WebDAVConfiguration) throws
    func deletePassword(for configuration: WebDAVConfiguration) throws
}

/// Passwords never enter `UserDefaults`; they live in the system keychain.
public final class KeychainWebDAVCredentialStore: WebDAVCredentialStore {
    private let service: String

    public init(service: String = "com.legado.ios.backup.webdav") {
        self.service = service
    }

    public func password(for configuration: WebDAVConfiguration) throws -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: configuration.credentialAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        #if os(macOS)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        #endif
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        case errSecItemNotFound:
            return nil
        default:
            throw WebDAVError.keychain(status)
        }
    }

    public func setPassword(_ password: String?, for configuration: WebDAVConfiguration) throws {
        guard let password, !password.isEmpty else {
            try deletePassword(for: configuration)
            return
        }
        let data = Data(password.utf8)
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: configuration.credentialAccount
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var insert = base
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw WebDAVError.keychain(addStatus) }
        default:
            throw WebDAVError.keychain(updateStatus)
        }
    }

    public func deletePassword(for configuration: WebDAVConfiguration) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: configuration.credentialAccount
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw WebDAVError.keychain(status) }
    }
}

public final class InMemoryWebDAVCredentialStore: WebDAVCredentialStore {
    private var passwords: [String: String] = [:]

    public init() {}

    public func password(for configuration: WebDAVConfiguration) throws -> String? {
        passwords[configuration.credentialAccount]
    }

    public func setPassword(_ password: String?, for configuration: WebDAVConfiguration) throws {
        passwords[configuration.credentialAccount] = password?.isEmpty == true ? nil : password
    }

    public func deletePassword(for configuration: WebDAVConfiguration) throws {
        passwords[configuration.credentialAccount] = nil
    }
}

/// Non-secret WebDAV configuration persisted in `UserDefaults`.
public final class WebDAVConfigurationStore {
    public static let key = "legado.backup.webdav.configuration.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var configuration: WebDAVConfiguration? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        return try? BackupJSON.decode(WebDAVConfiguration.self, from: data)
    }

    public func save(_ configuration: WebDAVConfiguration) throws {
        let normalized = try configuration.normalized()
        defaults.set(try BackupJSON.encode(normalized), forKey: Self.key)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}

// MARK: - Remote listing

public struct WebDAVRemoteFile: Sendable, Hashable, Identifiable {
    public var name: String
    public var url: URL
    /// Path relative to the WebDAV root, percent-decoded, for display.
    public var relativePath: String
    public var size: Int64?
    public var modifiedAt: Date?

    public var id: URL { url }

    public init(name: String, url: URL, relativePath: String, size: Int64? = nil, modifiedAt: Date? = nil) {
        self.name = name
        self.url = url
        self.relativePath = relativePath
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

// MARK: - Client

public final class WebDAVClient: Sendable {
    public let transport: any HTTPTransport
    private let userAgent: String

    public init(transport: any HTTPTransport = URLSessionHTTPTransport.shared, userAgent: String = "Legado-iOS-WebDAV/1") {
        self.transport = transport
        self.userAgent = userAgent
    }

    public func testConnection(configuration: WebDAVConfiguration, password: String?) async throws -> Int {
        let configuration = try configuration.normalized()
        let url = try directoryURL(configuration, extraComponents: [])
        let request = try makeRequest(method: "PROPFIND", url: url, configuration: configuration, password: password, depth: "0")
        let response = try await send(request)
        try validate(response, method: "PROPFIND", accepting: [200, 207])
        return response.statusCode
    }

    public func list(configuration: WebDAVConfiguration, password: String?) async throws -> [WebDAVRemoteFile] {
        let configuration = try configuration.normalized()
        let url = try directoryURL(configuration, extraComponents: [])
        let request = try makeRequest(method: "PROPFIND", url: url, configuration: configuration, password: password, depth: "1")
        let response = try await send(request)
        try validate(response, method: "PROPFIND", accepting: [200, 207])
        return try WebDAVMultistatusParser.parse(
            response.data,
            baseURL: url,
            rootPath: url.path
        )
    }

    @discardableResult
    public func upload(
        _ fileURL: URL,
        configuration: WebDAVConfiguration,
        password: String?,
        fileName: String? = nil
    ) async throws -> WebDAVRemoteFile {
        let configuration = try configuration.normalized()
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else {
            throw WebDAVError.missingLocalFile(fileURL.path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw WebDAVError.missingLocalFile(fileURL.path)
        }
        let name = fileName ?? fileURL.lastPathComponent
        try validateName(name)

        try await ensureDirectory(configuration: configuration, password: password)
        let url = try directoryURL(configuration, extraComponents: [name])
        var request = try makeRequest(method: "PUT", url: url, configuration: configuration, password: password)
        request.setValue("application/zip", forHTTPHeaderField: "Content-Type")
        request.setValue("\(data.count)", forHTTPHeaderField: "Content-Length")
        request.httpBody = data
        let response = try await send(request)
        try validate(response, method: "PUT", accepting: [200, 201, 204])

        return WebDAVRemoteFile(
            name: name,
            url: url,
            relativePath: (configuration.directoryComponents + [name]).joined(separator: "/"),
            size: Int64(data.count),
            modifiedAt: Date()
        )
    }

    public func download(
        _ file: WebDAVRemoteFile,
        configuration: WebDAVConfiguration,
        password: String?,
        to destinationURL: URL,
        maximumBytes: Int64 = 8 * 1_024 * 1_024 * 1_024
    ) async throws {
        _ = try configuration.normalized()
        let request = try makeRequest(method: "GET", url: file.url, configuration: configuration, password: password)
        let response = try await send(request)
        try validate(response, method: "GET", accepting: [200])
        let declared = response.headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }
            .flatMap { Int64($0.value) }
        if let declared, declared > maximumBytes {
            throw WebDAVError.remoteFileTooLarge(bytes: declared, limit: maximumBytes)
        }
        guard Int64(response.data.count) <= maximumBytes else {
            throw WebDAVError.remoteFileTooLarge(bytes: Int64(response.data.count), limit: maximumBytes)
        }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try response.data.write(to: destinationURL, options: .atomic)
    }

    public func delete(
        _ file: WebDAVRemoteFile,
        configuration: WebDAVConfiguration,
        password: String?
    ) async throws {
        _ = try configuration.normalized()
        let request = try makeRequest(method: "DELETE", url: file.url, configuration: configuration, password: password)
        let response = try await send(request)
        // A file already removed on another device is a successful delete.
        try validate(response, method: "DELETE", accepting: [200, 202, 204, 404])
    }

    // MARK: Request plumbing

    public func directoryURL(_ configuration: WebDAVConfiguration, extraComponents: [String]) throws -> URL {
        guard let base = configuration.serverURL,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw WebDAVError.invalidConfiguration("WebDAV 地址无效")
        }
        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        for component in configuration.directoryComponents + extraComponents {
            path += "/" + Self.encodePathComponent(component)
        }
        components.percentEncodedPath = path.isEmpty ? "/" : path
        components.query = nil
        components.fragment = nil
        guard let url = components.url else {
            throw WebDAVError.invalidConfiguration("WebDAV 地址无效")
        }
        return url
    }

    static func encodePathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func ensureDirectory(configuration: WebDAVConfiguration, password: String?) async throws {
        guard !configuration.directoryComponents.isEmpty else { return }
        let url = try directoryURL(configuration, extraComponents: [])
        var request = try makeRequest(method: "MKCOL", url: url, configuration: configuration, password: password)
        request.setValue("0", forHTTPHeaderField: "Content-Length")
        let response = try await send(request)
        // 405 = already exists, 409 = parent missing (upload will surface it).
        try validate(response, method: "MKCOL", accepting: [200, 201, 204, 405, 409])
    }

    private func makeRequest(
        method: String,
        url: URL,
        configuration: WebDAVConfiguration,
        password: String?,
        depth: String? = nil
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if !configuration.username.isEmpty {
            guard let password, !password.isEmpty else { throw WebDAVError.missingPassword }
            let token = Data("\(configuration.username):\(password)".utf8).base64EncodedString()
            request.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        if let depth {
            request.setValue(depth, forHTTPHeaderField: "Depth")
            request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.propfindBody.utf8)
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> HTTPResponse {
        do {
            return try await transport.data(for: request)
        } catch {
            throw WebDAVError.transport(error.localizedDescription)
        }
    }

    private func validate(_ response: HTTPResponse, method: String, accepting: Set<Int>) throws {
        if accepting.contains(response.statusCode) { return }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw WebDAVError.unauthorized(status: response.statusCode)
        }
        throw WebDAVError.http(method: method, status: response.statusCode, path: response.finalURL.path)
    }

    private func validateName(_ name: String) throws {
        guard !name.isEmpty, !name.contains("/"), !name.contains("\\"), name != ".", name != ".." else {
            throw WebDAVError.invalidConfiguration("远程文件名无效：\(name)")
        }
    }

    static let propfindBody = """
    <?xml version="1.0" encoding="utf-8"?>
    <d:propfind xmlns:d="DAV:">
      <d:prop>
        <d:displayname/>
        <d:getcontentlength/>
        <d:getlastmodified/>
        <d:resourcetype/>
      </d:prop>
    </d:propfind>
    """
}

// MARK: - PROPFIND XML

final class WebDAVMultistatusParser: NSObject, XMLParserDelegate {
    private struct Item {
        var href = ""
        var displayName = ""
        var contentLength: Int64?
        var modified: String?
        var isCollection = false
        var text = ""
    }

    private var items: [Item] = []
    private var current: Item?
    private var text = ""
    private var parseError: String?

    static func parse(_ data: Data, baseURL: URL, rootPath: String) throws -> [WebDAVRemoteFile] {
        let delegate = WebDAVMultistatusParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = true
        guard parser.parse() else {
            throw WebDAVError.malformedListing(delegate.parseError ?? parser.parserError?.localizedDescription ?? "XML 解析失败")
        }
        if let parseError = delegate.parseError {
            throw WebDAVError.malformedListing(parseError)
        }
        return delegate.files(baseURL: baseURL, rootPath: rootPath)
    }

    private func files(baseURL: URL, rootPath: String) -> [WebDAVRemoteFile] {
        var result: [WebDAVRemoteFile] = []
        let normalizedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        for item in items {
            guard !item.isCollection, !item.href.isEmpty else { continue }
            guard let url = URL(string: item.href, relativeTo: baseURL)?.absoluteURL else { continue }
            let decodedPath = url.path.removingPercentEncoding ?? url.path
            var relative = decodedPath
            var root = normalizedRoot.removingPercentEncoding ?? normalizedRoot
            if root.hasPrefix("/") { root.removeFirst() }
            if relative.hasPrefix("/") { relative.removeFirst() }
            if !root.isEmpty, relative.hasPrefix(root) {
                relative.removeFirst(root.count)
            }
            while relative.hasPrefix("/") { relative.removeFirst() }
            let name = item.displayName.isEmpty ? (relative as NSString).lastPathComponent : item.displayName
            guard !name.isEmpty else { continue }
            let modified = item.modified.flatMap(Self.parseHTTPDate)
            result.append(WebDAVRemoteFile(
                name: name,
                url: url,
                relativePath: relative.isEmpty ? name : relative,
                size: item.contentLength,
                modifiedAt: modified
            ))
        }
        return result.sorted {
            if $0.modifiedAt != $1.modifiedAt { return ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
            return $0.name < $1.name
        }
    }

    private static func parseHTTPDate(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: XMLParserDelegate

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        text = ""
        switch name {
        case "response":
            current = Item()
        case "collection":
            current?.isCollection = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        defer { text = "" }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName.lowercased() {
        case "href":
            if current?.href.isEmpty != false { current?.href = value }
        case "displayname":
            if current?.displayName.isEmpty != false { current?.displayName = value }
        case "getcontentlength":
            if current?.contentLength == nil { current?.contentLength = Int64(value) }
        case "getlastmodified":
            if current?.modified == nil { current?.modified = value }
        case "collection":
            current?.isCollection = true
        case "response":
            if let item = current { items.append(item) }
            current = nil
        case "parsererror":
            parseError = value
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError.localizedDescription
    }
}
