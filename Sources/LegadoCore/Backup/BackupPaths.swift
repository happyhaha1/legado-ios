import Foundation

/// Filesystem layout used by the backup subsystem. All paths live inside the
/// current app container so a restored backup adapts to a new container UUID.
public struct BackupPaths: Sendable, Equatable {
    public var rootDirectory: URL

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    public static func applicationDefault(fileManager: FileManager = .default) -> BackupPaths {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return BackupPaths(rootDirectory: support.appendingPathComponent("Legado", isDirectory: true))
    }

    public var databaseURL: URL { rootDirectory.appendingPathComponent("legado.sqlite3") }
    public var localBooksDirectory: URL { rootDirectory.appendingPathComponent("LocalBooks", isDirectory: true) }
    public var readerBackgroundURL: URL { rootDirectory.appendingPathComponent("reader-background.jpg") }
    public var fontsDirectory: URL { rootDirectory.appendingPathComponent("fonts", isDirectory: true) }
    public var replaceRulesURL: URL { rootDirectory.appendingPathComponent("replace-rules.json") }
    public var backupsDirectory: URL { rootDirectory.appendingPathComponent("Backups", isDirectory: true) }
    public var workDirectory: URL { rootDirectory.appendingPathComponent("BackupWork", isDirectory: true) }

    /// Archive entry names for binary payloads.
    public enum Archive {
        public static let localBooks = "files/local-books"
        public static let readerBackground = "files/reader-background.jpg"
        public static let fonts = "files/fonts"
    }
}

/// Maps local book file URLs to a container-independent token and back.
///
/// `Book.bookUrl` for imported books is a `file://` URL, which embeds the app
/// container UUID. Backups store `local-book://<file name>` and regeneration
/// resolves it against the *current* `LocalBooks` directory.
public enum LocalBookURL {
    public static let scheme = "local-book"

    public static func token(forFileName name: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        return "\(scheme)://\(encoded)"
    }

    public static func isToken(_ value: String) -> Bool {
        value.lowercased().hasPrefix("\(scheme)://")
    }

    /// Extracts a safe file name from a token, a `file://` URL or a plain path.
    /// Returns `nil` when the value cannot be a local book reference.
    public static func fileName(from value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isToken(trimmed) {
            let encoded = String(trimmed.dropFirst(scheme.count + 3))
            guard let name = encoded.removingPercentEncoding else { return nil }
            return safeName(name)
        }
        if trimmed.lowercased().hasPrefix("file://") {
            guard let url = URL(string: trimmed), url.isFileURL else { return nil }
            guard url.deletingLastPathComponent().lastPathComponent == "LocalBooks" else { return nil }
            return safeName(url.lastPathComponent)
        }
        if trimmed.contains("/LocalBooks/") {
            return safeName((trimmed as NSString).lastPathComponent)
        }
        return nil
    }

    public static func fileURL(for value: String, in directory: URL) -> URL? {
        guard let name = fileName(from: value) else { return nil }
        return directory.appendingPathComponent(name)
    }

    private static func safeName(_ name: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        guard !name.contains("/"), !name.contains("\\"), !name.contains("\0") else { return nil }
        return name
    }
}

/// Rewrites local book references when writing a backup and resolves them
/// against the current container when restoring.
enum LocalBookRelocation {
    static func tokenize(book: inout Book, localBooksDirectory: URL) {
        if book.origin == "local" || isInside(book.bookUrl, directory: localBooksDirectory) {
            if let name = LocalBookURL.fileName(from: book.bookUrl) {
                book.bookUrl = LocalBookURL.token(forFileName: name)
            }
            book.origin = book.origin.isEmpty ? "local" : book.origin
        }
        if isInside(book.tocUrl, directory: localBooksDirectory), let name = LocalBookURL.fileName(from: book.tocUrl) {
            book.tocUrl = LocalBookURL.token(forFileName: name)
        }
    }

    static func tokenize(chapter: inout BookChapter, localBooksDirectory: URL) {
        if let name = LocalBookURL.fileName(from: chapter.bookUrl), isInside(chapter.bookUrl, directory: localBooksDirectory) {
            chapter.bookUrl = LocalBookURL.token(forFileName: name)
        }
        if isInside(chapter.baseUrl, directory: localBooksDirectory), let name = LocalBookURL.fileName(from: chapter.baseUrl) {
            chapter.baseUrl = LocalBookURL.token(forFileName: name)
        }
        if let resource = chapter.resourceUrl, isInside(resource, directory: localBooksDirectory) {
            chapter.resourceUrl = nil
        }
    }

    /// Resolves tokens/paths to the current `LocalBooks` directory. Returns a
    /// warning when a referenced file is absent so the UI can report it.
    @discardableResult
    static func relocate(book: inout Book, localBooksDirectory: URL, warnings: inout [String]) -> Bool {
        var resolved = true
        if let name = LocalBookURL.fileName(from: book.bookUrl) {
            let url = localBooksDirectory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                book.bookUrl = url.absoluteString
            } else {
                book.bookUrl = url.absoluteString
                resolved = false
                warnings.append("本地书文件缺失：\(name)")
            }
            if book.origin.isEmpty { book.origin = "local" }
        }
        if let name = LocalBookURL.fileName(from: book.tocUrl) {
            book.tocUrl = localBooksDirectory.appendingPathComponent(name).absoluteString
        }
        return resolved
    }

    @discardableResult
    static func relocate(chapter: inout BookChapter, localBooksDirectory: URL, warnings: inout [String]) -> Bool {
        var resolved = true
        if let name = LocalBookURL.fileName(from: chapter.bookUrl) {
            let url = localBooksDirectory.appendingPathComponent(name)
            chapter.bookUrl = url.absoluteString
            if !FileManager.default.fileExists(atPath: url.path) {
                resolved = false
            }
        }
        if let name = LocalBookURL.fileName(from: chapter.baseUrl) {
            let url = localBooksDirectory.appendingPathComponent(name)
            chapter.baseUrl = url.absoluteString
            if !FileManager.default.fileExists(atPath: url.path) {
                resolved = false
            }
        }
        return resolved
    }

    private static func isInside(_ value: String, directory: URL) -> Bool {
        guard value.lowercased().hasPrefix("file://") else { return false }
        let directoryPath = directory.standardizedFileURL.path
        let path = URL(string: value)?.standardizedFileURL.path ?? value
        return path.hasPrefix(directoryPath.hasSuffix("/") ? directoryPath : directoryPath + "/")
    }
}
