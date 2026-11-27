import Foundation

/// Reading state derived from a book's persisted chapter/progress metadata.
public enum BookshelfReadState: String, Codable, CaseIterable, Sendable {
    case unread
    case reading
    case finished

    public var title: String {
        switch self {
        case .unread: "未读"
        case .reading: "在读"
        case .finished: "已读完"
        }
    }
}

/// Computed shelf filters. These are never persisted and never touch the manual
/// `BookGroup` bitmask, so user-created groups keep their membership.
public enum BookshelfSmartGroup: String, Codable, CaseIterable, Identifiable, Sendable {
    case all
    case unread
    case reading
    case finished

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: "全部"
        case .unread: "未读"
        case .reading: "在读"
        case .finished: "已读完"
        }
    }

    public var systemImage: String {
        switch self {
        case .all: "books.vertical"
        case .unread: "circle"
        case .reading: "book"
        case .finished: "checkmark.circle"
        }
    }

    /// `nil` for `.all`, which has no single reading state.
    public var readState: BookshelfReadState? {
        switch self {
        case .all: nil
        case .unread: .unread
        case .reading: .reading
        case .finished: .finished
        }
    }
}

public enum BookshelfSmartGroupResolver {
    public static func hasStarted(_ book: Book) -> Bool {
        book.durChapterIndex > 0 || book.durChapterPos > 0 || book.durChapterTime > 0
    }

    public static func readState(of book: Book) -> BookshelfReadState {
        // A book is finished only after the reader actually reached the end of
        // its final chapter. `durChapterIndex` alone is not completion: opening
        // the last chapter (or a single-chapter book) starts at its first page.
        // `completedChapterIndex` equal to the current last index also means a
        // source that later appends chapters flips the book back to "reading".
        // The marker is authoritative even when the book was opened briefly, so
        // it is checked before the "never started" state.
        if book.totalChapterNum > 0,
           let completed = book.readConfig?.completedChapterIndex,
           completed == book.totalChapterNum - 1 {
            return .finished
        }
        return hasStarted(book) ? .reading : .unread
    }

    /// Reading progress in `0...1`, `nil` when it cannot be derived yet.
    public static func progress(of book: Book) -> Double? {
        guard hasStarted(book), book.totalChapterNum > 0 else { return nil }
        let value = Double(book.durChapterIndex + 1) / Double(book.totalChapterNum)
        return min(max(value, 0), 1)
    }

    public static func books(_ books: [Book], in group: BookshelfSmartGroup) -> [Book] {
        guard let state = group.readState else { return books }
        return books.filter { readState(of: $0) == state }
    }

    public static func counts(_ books: [Book]) -> [BookshelfSmartGroup: Int] {
        var counts = Dictionary(uniqueKeysWithValues: BookshelfSmartGroup.allCases.map { ($0, 0) })
        counts[.all] = books.count
        for book in books {
            switch readState(of: book) {
            case .unread: counts[.unread, default: 0] += 1
            case .reading: counts[.reading, default: 0] += 1
            case .finished: counts[.finished, default: 0] += 1
            }
        }
        return counts
    }
}
