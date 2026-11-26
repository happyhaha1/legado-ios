import Foundation
import Testing
@testable import LegadoCore

struct HTTPResponseContentEncodingTests {
    private let url = URL(string: "https://api.fanqiesdk.com/api/novel/channel/homepage/search/search/v1/")!

    private func response(_ headers: [String: String]) throws -> HTTPURLResponse {
        try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    /// URLSession inflates gzip bodies but keeps the header; scripts that gunzip on that
    /// header used to die with `invalid gzip stream`, which is this exact pair.
    @Test func dropsContentEncodingWhenBodyIsAlreadyInflated() throws {
        let plain = Data(#"{"code":0,"msg":"success"}"#.utf8)
        let headers = URLSessionHTTPTransport.headers(from: try response(["Content-Encoding": "gzip"]), body: plain)
        #expect(headers.keys.contains { $0.caseInsensitiveCompare("Content-Encoding") == .orderedSame } == false)
    }

    @Test func keepsContentEncodingWhenBodyReallyIsCompressed() throws {
        let gzipped = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03])
        let headers = URLSessionHTTPTransport.headers(from: try response(["Content-Encoding": "gzip"]), body: gzipped)
        #expect(headers["Content-Encoding"] == "gzip")
    }

    @Test func keepsUnrelatedResponseHeaders() throws {
        let headers = URLSessionHTTPTransport.headers(
            from: try response(["Content-Type": "application/json", "Content-Encoding": "gzip"]),
            body: Data("{}".utf8)
        )
        #expect(headers["Content-Type"] == "application/json")
        #expect(headers["Content-Encoding"] == nil)
    }
}
