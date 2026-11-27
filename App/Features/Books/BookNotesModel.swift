import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// Notes store shared by the reader and book detail surfaces.
///
/// Notes persist to their own file (`book-notes.json`) instead of the bookshelf
/// database, so editing an annotation never rewrites book progress and deleting a
/// bookmark never touches notes. Positions are stored in chapter *source* UTF-16
/// coordinates; callers convert display offsets before adding a note.
@MainActor
final class BookNotesModel: ObservableObject {
    @Published private(set) var notes: [BookNote] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private let repository: any BookNoteRepository
    private let service = BookNoteService()
    private var allNotes: [BookNote] = []
    private var book: Book?
    private var commitGeneration = 0
    private var pendingSave: Task<Void, Never>?

    init(repository: any BookNoteRepository = FileBookNoteRepository.live()) {
        self.repository = repository
    }

    var hasNotes: Bool { !notes.isEmpty }

    func load(for book: Book) async {
        guard !BackupRuntimeState.isRestoring else { return }
        self.book = book
        isLoading = true
        defer { isLoading = false }
        let generation = commitGeneration
        let restoreGeneration = BackupRuntimeState.generation
        do {
            let loaded = try await repository.loadNotes()
            guard generation == commitGeneration,
                  restoreGeneration == BackupRuntimeState.generation else { return }
            allNotes = loaded
            notes = service.notes(loaded, forBookURL: book.bookUrl)
            errorMessage = nil
        } catch {
            guard generation == commitGeneration else { return }
            errorMessage = "读取笔记失败：\(error.localizedDescription)"
        }
    }

    /// Warms every stored note at launch, before a book or reader surface is
    /// open. `load(for:)` still narrows the published list to the given book.
    func loadAll() async {
        guard !BackupRuntimeState.isRestoring else { return }
        isLoading = true
        defer { isLoading = false }
        let generation = commitGeneration
        let restoreGeneration = BackupRuntimeState.generation
        do {
            let loaded = try await repository.loadNotes()
            guard generation == commitGeneration,
                  restoreGeneration == BackupRuntimeState.generation else { return }
            allNotes = loaded
            if let book {
                notes = service.notes(loaded, forBookURL: book.bookUrl)
            }
            errorMessage = nil
        } catch {
            guard generation == commitGeneration else { return }
            errorMessage = "读取笔记失败：\(error.localizedDescription)"
        }
    }

    func notes(forBookURL bookUrl: String) -> [BookNote] {
        service.notes(allNotes, forBookURL: bookUrl)
    }

    @discardableResult
    func addNote(book explicitBook: Book? = nil,
                 chapterIndex: Int,
                 chapterTitle: String,
                 position: Int,
                 quote: String,
                 body: String) async -> Bool {
        guard let book = explicitBook ?? book else {
            errorMessage = "没有可用的书籍信息，无法保存笔记。"
            return false
        }
        let trimmedQuote = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuote.isEmpty || !trimmedBody.isEmpty else {
            errorMessage = "笔记内容不能为空。"
            return false
        }
        let now = BookNote.currentMilliseconds()
        let note = BookNote(
            bookUrl: book.bookUrl,
            bookName: book.name,
            bookAuthor: book.author,
            chapterIndex: max(chapterIndex, 0),
            chapterTitle: chapterTitle,
            chapterPosition: max(position, 0),
            quote: trimmedQuote,
            body: trimmedBody,
            createdAt: now,
            updatedAt: now
        )
        return await commit(allNotes + [note])
    }

    @discardableResult
    func update(_ note: BookNote, body: String) async -> Bool {
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBody.isEmpty || !note.quote.isEmpty else {
            errorMessage = "笔记内容不能为空。"
            return false
        }
        guard let index = allNotes.firstIndex(where: { $0.id == note.id }) else { return false }
        var updated = allNotes[index]
        updated.body = trimmedBody
        updated.updatedAt = BookNote.currentMilliseconds()
        var updatedAll = allNotes
        updatedAll[index] = updated
        return await commit(updatedAll)
    }

    @discardableResult
    func delete(_ note: BookNote) async -> Bool {
        await commit(allNotes.filter { $0.id != note.id })
    }

    func clearError() { errorMessage = nil }

    /// Waits for the last note write so a restore never races an in-flight save.
    func prepareForRestore() async {
        commitGeneration &+= 1
        if let pendingSave { await pendingSave.value }
        pendingSave = nil
        allNotes = []
        notes = []
        errorMessage = nil
    }

    func reloadAfterRestore() async {
        commitGeneration &+= 1
        let generation = commitGeneration
        let restoreGeneration = BackupRuntimeState.generation
        do {
            let loaded = try await repository.loadNotes()
            guard generation == commitGeneration,
                  restoreGeneration == BackupRuntimeState.generation else { return }
            allNotes = loaded
            if let book { notes = service.notes(loaded, forBookURL: book.bookUrl) }
            errorMessage = nil
        } catch {
            guard generation == commitGeneration else { return }
            errorMessage = "读取笔记失败：\(error.localizedDescription)"
        }
    }

    private func commit(_ updatedAll: [BookNote]) async -> Bool {
        guard !BackupRuntimeState.isRestoring else {
            errorMessage = "正在恢复备份，请稍后再试。"
            return false
        }
        let generation = commitGeneration
        let previous = allNotes
        let bookUrl = book?.bookUrl
        allNotes = updatedAll
        if let bookUrl { notes = service.notes(updatedAll, forBookURL: bookUrl) }
        let save = Task { try await repository.saveNotes(updatedAll) }
        pendingSave = Task { _ = try? await save.value }
        do {
            try await save.value
            guard generation == commitGeneration else { return true }
            errorMessage = nil
            return true
        } catch {
            guard generation == commitGeneration else { return false }
            allNotes = previous
            if let bookUrl { notes = service.notes(previous, forBookURL: bookUrl) }
            errorMessage = "保存笔记失败：\(error.localizedDescription)"
            return false
        }
    }
}
