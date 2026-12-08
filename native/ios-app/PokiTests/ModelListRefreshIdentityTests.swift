import Foundation
import XCTest
@testable import Poki

private final class HeldModelListProtocol: URLProtocol {
    nonisolated(unsafe) static var onRequest: ((HeldModelListProtocol) -> Void)?
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "api.openai.com"
            && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-old-key"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { Self.onRequest?(self) }
    override func stopLoading() {}
    func finish() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"data":[{"id":"gpt-old-account-only"}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ModelListRefreshIdentityTests: XCTestCase {
    @MainActor
    func testLateResponseFromPreviousKeyDoesNotReplaceNewAccountList() async throws {
        try await checkResponseAfterChange("replace")
    }

    @MainActor
    func testRemovedKeyDiscardsItsPendingList() async throws {
        try await checkResponseAfterChange("remove")
    }

    @MainActor
    func testUnchangedKeyStillStoresItsList() async throws {
        try await checkResponseAfterChange("unchanged")
    }

    @MainActor
    private func checkResponseAfterChange(_ change: String) async throws {
        let isolated = try IsolatedTestStorage(prefix: "model-list-refresh-identity")
        defer { try? isolated.tearDown() }
        let storage = isolated.storage
        try ModelKeys.save("fixture-old-key", for: .openai, storage: storage)
        let arrived = expectation(description: "old request intercepted")
        var held: HeldModelListProtocol?
        HeldModelListProtocol.onRequest = { request in
            Task { @MainActor in held = request; arrived.fulfill() }
        }
        URLProtocol.registerClass(HeldModelListProtocol.self)
        defer {
            HeldModelListProtocol.onRequest = nil
            URLProtocol.unregisterClass(HeldModelListProtocol.self)
        }
        let refresh = Task { try await ModelCatalog.refresh(.openai, storage: storage) }
        await fulfillment(of: [arrived], timeout: 5)
        if change == "replace" { try ModelKeys.save("fixture-new-key", for: .openai, storage: storage) }
        if change == "remove" { ModelKeys.remove(.openai, storage: storage) }
        _ = try ModelCatalog.store(Data(#"{"data":[{"id":"gpt-new-account-only"}]}"#.utf8), for: .openai, storage: storage)
        try XCTUnwrap(held).finish()
        var cancelled = false
        do { _ = try await refresh.value } catch is CancellationError { cancelled = true }
        XCTAssertEqual(cancelled, change != "unchanged")
        let expected = change == "unchanged" ? "gpt-old-account-only" : "gpt-new-account-only"
        XCTAssertEqual(ModelCatalog.listed(.openai, storage: storage).map(\.id), [expected])
    }
}
