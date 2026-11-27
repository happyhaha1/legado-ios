import SwiftUI
#if SWIFT_PACKAGE
import LegadoCore
#endif

/// Note captured from the reader before the composer opens. `position` is a
/// chapter *source* UTF-16 offset so it survives simplified/traditional display
/// conversion.
struct BookNoteDraft {
    var chapterIndex: Int
    var chapterTitle: String
    var position: Int
    var quote: String = ""
}

/// Per-book notes list plus composer. Uses the system List/Form so Duo split
/// layouts, Dynamic Type, and swipe actions keep native behavior.
struct BookNotesView: View {
    @ObservedObject var model: BookNotesModel
    let book: Book
    var initialDraft: BookNoteDraft?
    var onJump: ((BookNote) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var showsComposer = false
    @State private var editingNote: BookNote?
    @State private var pendingDelete: BookNote?

    init(model: BookNotesModel,
         book: Book,
         initialDraft: BookNoteDraft? = nil,
         onJump: ((BookNote) -> Void)? = nil) {
        self.model = model
        self.book = book
        self.initialDraft = initialDraft
        self.onJump = onJump
    }

    var body: some View {
        ReadingNavigationStack {
            Group {
                if model.notes.isEmpty {
                    emptyState
                } else {
                    List {
                        ForEach(model.notes) { note in
                            noteRow(note)
                        }
                        .onDelete { offsets in
                            guard let index = offsets.first, model.notes.indices.contains(index) else { return }
                            pendingDelete = model.notes[index]
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("笔记")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showsComposer = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("添加笔记")
                    .accessibilityIdentifier("bookNotesAddButton")
                }
            }
            .task {
                await model.load(for: book)
                // A draft captured in the reader only pre-fills 添加笔记; the
                // list the user asked for stays on screen instead of being
                // covered by a composer they never requested.
            }
            .sheet(isPresented: $showsComposer) {
                composer
            }
            .sheet(item: $editingNote) { note in
                BookNoteComposerView(
                    title: "编辑笔记",
                    context: context(for: note),
                    quote: note.quote,
                    initialBody: note.body,
                    isEditing: true
                ) { body in
                    await model.update(note, body: body)
                }
            }
            .confirmationDialog("删除这条笔记？", isPresented: deleteBinding, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    guard let note = pendingDelete else { return }
                    Task { await model.delete(note) }
                    pendingDelete = nil
                }
                Button("取消", role: .cancel) { pendingDelete = nil }
            }
            .alert("笔记", isPresented: errorBinding) {
                Button("好") { model.clearError() }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "note.text")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("还没有笔记")
                .font(.headline)
            Text("阅读时选中文字或在这里新建笔记。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func noteRow(_ note: BookNote) -> some View {
        Button {
            editingNote = note
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                if !note.quote.isEmpty {
                    Text(note.quote)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if !note.body.isEmpty {
                    Text(note.body)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                }
                HStack(spacing: 8) {
                    Text(note.chapterTitle.isEmpty ? "第\(note.chapterIndex + 1)章" : note.chapterTitle)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(Self.timestamp.string(from: Date(timeIntervalSince1970: Double(note.updatedAt) / 1000)))
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("bookNoteRow")
        .contextMenu {
            if let onJump {
                Button("跳转到正文") { onJump(note) }
            }
            Button("删除", role: .destructive) { pendingDelete = note }
        }
    }

    private var composer: some View {
        let draft = composerDraft
        return BookNoteComposerView(
            title: "新建笔记",
            context: draftContext,
            quote: draft.quote,
            initialBody: "",
            isEditing: false
        ) { body in
            await model.addNote(
                book: book,
                chapterIndex: draft.chapterIndex,
                chapterTitle: draft.chapterTitle,
                position: draft.position,
                quote: draft.quote,
                body: body
            )
        }
    }

    /// Without a text selection the note attaches to the book's saved reading point.
    private var composerDraft: BookNoteDraft {
        initialDraft ?? BookNoteDraft(
            chapterIndex: book.durChapterIndex,
            chapterTitle: book.durChapterTitle ?? "",
            position: book.durChapterPos,
            quote: ""
        )
    }

    private var draftContext: String {
        let draft = composerDraft
        return draft.chapterTitle.isEmpty ? book.name : "\(book.name) · \(draft.chapterTitle)"
    }

    private func context(for note: BookNote) -> String {
        note.chapterTitle.isEmpty ? book.name : "\(book.name) · \(note.chapterTitle)"
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.clearError() } })
    }

    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}

/// Composer shared by the notes list and the reader's selection action.
struct BookNoteComposerView: View {
    let title: String
    let context: String
    let quote: String
    let initialBody: String
    let isEditing: Bool
    let onSave: (String) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var isSaving = false
    @State private var saveFailed = false
    @FocusState private var bodyFocused: Bool

    init(title: String,
         context: String,
         quote: String,
         initialBody: String,
         isEditing: Bool,
         onSave: @escaping (String) async -> Bool) {
        self.title = title
        self.context = context
        self.quote = quote
        self.initialBody = initialBody
        self.isEditing = isEditing
        self.onSave = onSave
        _text = State(initialValue: initialBody)
    }

    var body: some View {
        ReadingNavigationStack {
            Form {
                Section {
                    if !quote.isEmpty {
                        Text(quote)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(context)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("笔记内容") {
                    TextEditor(text: $text)
                        .frame(minHeight: 160)
                        .focused($bodyFocused)
                        .accessibilityIdentifier("bookNoteEditor")
                }
                if saveFailed {
                    Section {
                        Text("保存失败，请检查存储空间后重试。")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(isSaving || !canSave)
                        .accessibilityIdentifier("bookNoteSaveButton")
                }
            }
            .onAppear { if !isEditing { bodyFocused = true } }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private var canSave: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty || !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() {
        guard !isSaving else { return }
        isSaving = true
        saveFailed = false
        let body = text
        Task { @MainActor in
            let saved = await onSave(body)
            isSaving = false
            if saved {
                dismiss()
            } else {
                saveFailed = true
            }
        }
    }
}
