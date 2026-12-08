import Foundation
import Testing
import LegadoCore
@testable import LegadoAppModels

@MainActor
struct SourceBatchTestModelTests {
    @Test func duplicateSourcesAreTestedOnceAndSourcesWithoutSearchRulesAreSkipped() async throws {
        let transport = BatchTestTransport(body: #"{"books":[{"name":"书","author":"作者","url":"/fresh"}]}"#)
        let model = SourceBatchTestModel(
            service: BookSearchService(transport: transport, history: .init()),
            publishInterval: 0
        )
        let searchable = source("searchable")
        let skipped = source("noRule", searchURL: nil)

        model.start(sources: [searchable, searchable, skipped], keyword: "书")
        await model.waitUntilFinished()

        #expect(await transport.requests().count == 1)
        #expect(model.totalCount == 1)
        #expect(model.skippedCount == 1)
        #expect(model.statuses[skipped.id] == .skipped("无搜索规则"))
        #expect(model.statuses[searchable.id] == .passed(1))
        #expect(model.completedCount == 1)
        #expect(model.failedCount == 0)
        #expect(!model.isTesting)
    }

    @Test func emptyResultsAreRecordedAsFailuresAndSelectionToggles() async throws {
        let transport = BatchTestTransport(body: #"{"books":[]}"#)
        let model = SourceBatchTestModel(
            service: BookSearchService(transport: transport, history: .init()),
            publishInterval: 0
        )
        let source = source("empty")

        model.start(sources: [source], keyword: "书")
        await model.waitUntilFinished()

        guard case .failed? = model.statuses[source.id] else {
            Issue.record("Expected a failure status, got \(String(describing: model.statuses[source.id]))")
            return
        }
        #expect(model.failedCount == 1)
        #expect(model.selectedFailedIDs == [source.id])

        model.toggleSelection(source.id)
        #expect(model.selectedFailedIDs.isEmpty)
        model.toggleSelection(source.id)
        #expect(model.selectedFailedIDs == [source.id])
        model.clearSelectedFailedIDs()
        #expect(model.selectedFailedIDs.isEmpty)
    }

    @Test func stoppingResetsInFlightSourcesToWaiting() async throws {
        let transport = BatchTestTransport(body: #"{"books":[{"name":"书","author":"作者","url":"/fresh"}]}"#,
                                           waitsForRelease: true)
        let model = SourceBatchTestModel(
            service: BookSearchService(transport: transport, history: .init()),
            publishInterval: 0
        )
        let source = source("gated")

        model.start(sources: [source], keyword: "书")
        try await waitUntil("source never started") { model.statuses[source.id] == .testing }
        #expect(model.isTesting)

        model.stop()
        #expect(model.statuses[source.id] == .waiting)
        #expect(!model.isTesting)
        await transport.release()
    }

    private func source(_ name: String, searchURL: String? = "/search?q={{key}}&page={{page}}") -> BookSource {
        var value = BookSource(bookSourceUrl: "https://\(name).example", bookSourceName: name)
        value.searchUrl = searchURL
        value.ruleSearch = .init(bookList: "$.books", name: "$.name", author: "$.author", bookUrl: "$.url")
        return value
    }

    private func waitUntil(_ reason: String, _ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while try await !condition() {
            try #require(ContinuousClock.now < deadline, Comment(rawValue: reason))
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor BatchTestTransport: HTTPTransport {
    private let body: Data
    private let waitsForRelease: Bool
    private var released = false
    private var pending: [UUID: CheckedContinuation<HTTPResponse, Error>] = [:]
    private var recorded: [URLRequest] = []

    init(body: String, waitsForRelease: Bool = false) {
        self.body = Data(body.utf8)
        self.waitsForRelease = waitsForRelease
    }

    func data(for request: URLRequest) async throws -> HTTPResponse {
        recorded.append(request)
        if !waitsForRelease || released { return response(for: request) }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = continuation
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    func release() {
        released = true
        let values = pending.values
        pending = [:]
        for continuation in values {
            continuation.resume(throwing: CancellationError())
        }
    }

    func requests() -> [URLRequest] { recorded }

    private func cancel(_ id: UUID) {
        pending.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func response(for request: URLRequest) -> HTTPResponse {
        .init(data: body, statusCode: 200, headers: ["Content-Type": "application/json"], finalURL: request.url!)
    }
}
