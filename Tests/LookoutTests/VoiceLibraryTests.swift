import Foundation
import XCTest
@testable import Lookout

/// The URLSession has only this protocol. No network, real API key or audio device.
private final class LibraryFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        func respond(_ code: Int, _ json: String, _ headers: [String: String] = [:]) {
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(json.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        let token = request.value(forHTTPHeaderField: "Authorization")
        let query = url.query ?? ""
        if url.host == "img.mosi.cn" {
            XCTAssertNil(token)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            switch url.path {
            case "/expired": respond(403, "asset-url-secret")
            case "/huge": respond(200, "a", ["Content-Length": "80000000"])
            case "/file.wav": respond(200, "WAVE", ["Content-Type": "audio/wav"])
            default: XCTFail("Unexpected asset"); respond(400, "")
            }
            return
        }
        XCTAssertEqual(url.host, "api.mosi.cn")
        XCTAssertEqual(url.scheme, "https")
        switch (token, query) {
        case ("Bearer library", "limit=75"):
            XCTAssertEqual(url.path, "/v1/audio/voices/public")
            respond(502, "")
        case ("Bearer library", "limit=20"):
            respond(200, """
            {"data":[{"id":"male-id","name":"沐沐","gender":"male","description":"男声 · 沉稳 · 踏实","language":"zh-CN",
             "audio_sample_url":"https://img.mosi.cn/sample.wav",
             "display_assets":{"preview_audio_url":"https://img.mosi.cn/file.wav?signature=demo"},
             "tags":["沉稳"],"voice_tags":[{"taxonomy_key":"style","label_zh":"沉稳"}]}],
            "has_more":true,"next_cursor":"demo+/page=2"}
            """)
        case ("Bearer library", "limit=20&after=demo%2B%2Fpage%3D2"):
            respond(200, """
            {"data":[{"id":"male-id","name":"重复"},{"voice_id":"female-id","voice_name":"暖暖",
            "characteristics":{"gender":"female"},"display_assets":{"audio_sample_url":"https://img.mosi.cn/ex.wav"}}],
            "has_more":false}
            """)
        case ("Bearer account", "limit=75"):
            XCTAssertEqual(url.path, "/v1/audio/voices/private")
            respond(200, #"{"data":[{"id":"unnamed-id","name":"","preview_audio_url":"http://img.mosi.cn/path"}],"has_more":false}"#)
        case ("Bearer search", "limit=20&keyword=%E6%9A%96%20%2B%26%2F"):
            XCTAssertEqual(url.path, "/v1/audio/voices/public")
            respond(200, #"{"data":[],"has_more":false}"#)
        case ("Bearer loop", _):
            respond(200, #"{"data":[{"id":"one"}],"has_more":true,"next_cursor":"repeat"}"#)
        case ("Bearer stale", "limit=75"):
            if task?.taskIdentifier == 1 {
                respond(200, #"{"data":[{"id":"obsolete"}],"has_more":true,"next_cursor":"expired"}"#)
            } else {
                XCTAssertEqual(task?.taskIdentifier, 3)
                respond(200, #"{"data":[{"id":"fresh"}],"has_more":false}"#)
            }
        case ("Bearer stale", "limit=75&after=expired"):
            respond(400, #"{"error":{"code":"cursor_invalid"}}"#)
        case ("Bearer account-failure", _):
            respond(403, "private-raw-error")
        case ("Bearer limited", _):
            respond(429, "private-raw-error")
        case ("Bearer browse", _):
            let cursor = query.split(separator: "=").last.map(String.init) ?? ""
            let next = cursor == "75" ? 1 : (Int(cursor) ?? 99) + 1
            respond(200, """
            {"data":[{"id":"v\(next)"}],"has_more":\(next < 5),"next_cursor":"\(next)"}
            """)
        default: XCTFail("Unexpected MOSS request"); respond(400, "")
        }
    }
}

final class VoiceLibraryTests: XCTestCase {
    private func offline() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LibraryFixture.self]
        return URLSession(configuration: config)
    }

    func testPublicFallbackCursorTagsAndUnauthenticatedPreview() async throws {
        let session = offline()
        defer { session.invalidateAndCancel() }
        let list = try await VoiceLibrary.load(key:"library", isPrivate:false, session: session)
        XCTAssertEqual(list.map(\.id), ["male-id","female-id"])
        XCTAssertEqual(list.map(\.name), ["沐沐","暖暖"])
        XCTAssertEqual(list.map(\.gender), ["男","女"])
        let first = try XCTUnwrap(list.first)
        XCTAssertFalse(first.isPrivate)
        XCTAssertEqual(first.detail, "沉稳 · 中文 · 踏实")
        XCTAssertEqual(list.last?.sampleURL?.path, "/ex.wav")
        let sample = try await VoiceLibrary.sample(XCTUnwrap(first.sampleURL), session:session)
        XCTAssertEqual(sample, Data("WAVE".utf8))
    }

    func testPrivateUnnamedVoiceAndPublicQueryEscaping() async throws {
        let session = offline()
        defer { session.invalidateAndCancel() }
        let personal = try await VoiceLibrary.load(key:"account", isPrivate:true, session:session)
        let item = try XCTUnwrap(personal.first)
        XCTAssertTrue(item.isPrivate)
        XCTAssertFalse(item.name.isEmpty)
        XCTAssertEqual(item.gender,"")
        XCTAssertNil(item.sampleURL)
        let result = try await VoiceLibrary.load(key:"search", isPrivate:false, query:"暖 +&/", session:session)
        XCTAssertTrue(result.isEmpty)
    }

    func testPublicBrowseBoundAndFullPrivateResults() async throws {
        let session = offline()
        defer { session.invalidateAndCancel() }
        let visible = try await VoiceLibrary.load(key:"browse", isPrivate:false, session:session)
        let personal = try await VoiceLibrary.load(key:"browse", isPrivate:true, session:session)
        XCTAssertEqual(visible.map(\.id),["v1","v2","v3","v4"])
        XCTAssertEqual(personal.map(\.id),["v1","v2","v3","v4","v5"])
    }

    func testRefusesMissingAuthCursorLoopsAndRateLimits() async {
        let session = offline()
        defer { session.invalidateAndCancel() }
        for key in ["", "hello\r\nInjected: text","loop","account-failure","limited"] {
            do {
                _ = try await VoiceLibrary.load(key:key, isPrivate:false, session:session)
                XCTFail("Expected a safe failure")
            } catch { XCTAssertFalse(error.localizedDescription.contains("private-raw-error")) }
        }
    }

    func testInvalidCursorRestartsAndDiscardsStalePages() async throws {
        let session = offline()
        defer { session.invalidateAndCancel() }
        let list = try await VoiceLibrary.load(key:"stale", isPrivate:true, session:session)
        XCTAssertEqual(list.map(\.id), ["fresh"])
    }

    func testCancelledRefreshDoesNotQueryCatalogue() async {
        let session = offline()
        defer { session.invalidateAndCancel() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VoiceLibrary.load(key:"should-not-request", isPrivate:false, session:session)
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled refresh should stop")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testRejectsUntrustedOversizedAndExpiredAudio() async {
        let session = offline()
        defer { session.invalidateAndCancel() }
        for text in ["file:///no", "https://localhost/no", "https://img.mosi.cn.example.com/no",
                     "https://evil@img.mosi.cn/no", "https://img.mosi.cn:4444/no",
                     "https://img.mosi.cn/expired?secret=yes", "https://img.mosi.cn/huge"] {
            do {
                _ = try await VoiceLibrary.sample(URL(string:text)!, session:session)
                XCTFail("Expected sample rejection")
            } catch { XCTAssertFalse(error.localizedDescription.contains("secret")) }
        }
    }
}
