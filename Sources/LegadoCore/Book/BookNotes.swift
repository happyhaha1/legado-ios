import Foundation

/// A reader annotation attached to a book chapter.
///
/// Notes are deliberately separate from `Bookmark`: a bookmark marks a page
/// position for navigation, while a note carries text the reader wrote (and
/// optionally the passage it quotes). Both live in their own storage so editing
/// one never rewrites the other, and deleting a bookmark never deletes notes.
public struct BookNote: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var bookUrl: String
    public var bookName: String
    public var bookAuthor: String
    public var chapterIndex: Int
    public var chapterTitle: String
    /// UTF-16 offset into the chapter's *source* text, so the note can jump back
    /// to the passage even when the body is displayed with simplified/traditional
    /// conversion applied.
    public var chapterPosition: Int
    /// Quoted chapter text, stored as captured. Empty when the note is free form.
    public var quote: String
    public var body: String
    /// Milliseconds since 1970, matching the rest of the reading activity store.
    public var createdAt: Int64
    public var updatedAt: Int64

    public init(
        id: UUID = UUID(),
        bookUrl: String,
        bookName: String = "",
        bookAuthor: String = "",
        chapterIndex: Int = 0,
        chapterTitle: String = "",
        chapterPosition: Int = 0,
        quote: String = "",
        body: String = "",
        createdAt: Int64 = 0,
        updatedAt: Int64 = 0
    ) {
        self.id = id
        self.bookUrl = bookUrl
        self.bookName = bookName
        self.bookAuthor = bookAuthor
        self.chapterIndex = chapterIndex
        self.chapterTitle = chapterTitle
        self.chapterPosition = chapterPosition
        self.quote = quote
        self.body = body
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public static func currentMilliseconds() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}

public protocol BookNoteRepository: Sendable {
    func loadNotes() async throws -> [BookNote]
    func saveNotes(_ notes: [BookNote]) async throws
}

public actor FileBookNoteRepository: BookNoteRepository {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Shared store under Application Support/Legado, beside the books database.
    public static func live() -> FileBookNoteRepository {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Legado", isDirectory: true)
        return FileBookNoteRepository(fileURL: base.appendingPathComponent("book-notes.json"))
    }

    public func loadNotes() throws -> [BookNote] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        guard !data.isEmpty else { return [] }
        return try JSONDecoder().decode([BookNote].self, from: data)
    }

    public func saveNotes(_ notes: [BookNote]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(notes).write(to: fileURL, options: .atomic)
    }
}

public actor InMemoryBookNoteRepository: BookNoteRepository {
    private var notes: [BookNote]

    public init(notes: [BookNote] = []) {
        self.notes = notes
    }

    public func loadNotes() -> [BookNote] { notes }
    public func saveNotes(_ notes: [BookNote]) { self.notes = notes }
    public func storedNotes() -> [BookNote] { notes }
}

public struct BookNoteService: Sendable {
    public init() {}

    public func sorted(_ notes: [BookNote]) -> [BookNote] {
        notes.sorted { lhs, rhs in
            if lhs.chapterIndex != rhs.chapterIndex { return lhs.chapterIndex < rhs.chapterIndex }
            if lhs.chapterPosition != rhs.chapterPosition { return lhs.chapterPosition < rhs.chapterPosition }
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    public func notes(_ notes: [BookNote], forBookURL bookUrl: String) -> [BookNote] {
        sorted(notes.filter { $0.bookUrl == bookUrl })
    }

    /// Replaces the notes of one book while preserving every other book's notes.
    public func merging(_ notes: [BookNote], bookUrl: String, replacing replacement: [BookNote]) -> [BookNote] {
        notes.filter { $0.bookUrl != bookUrl } + replacement
    }
}
