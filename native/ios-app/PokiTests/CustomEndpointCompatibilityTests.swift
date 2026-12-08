import Foundation
import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

@MainActor
final class CustomEndpointCompatibilityTests: XCTestCase {
    private func request(_ address: String, fields: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: address)))
        request.httpMethod = "POST"
        request.setValue("Bearer synthetic-key", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        request.setValue("\(request.httpBody!.count)", forHTTPHeaderField: "Content-Length")
        return request
    }

    private func payload(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    func testThirdPartyChatOmitsStoreWithoutChangingMessagesOrTools() throws {
        for address in ["https://api.mistral.ai/v1/chat/completions", "https://gateway.test/custom/chat/completions"] {
            let original = try request(address, fields: [
                "store": false, "model": "mistral-large-4", "stream": true,
                "messages": [["role": "user", "content": "Hello"]],
                "tools": [["type": "function", "function": ["name": "look"]]],
            ])
            let scoped = CustomEndpointClient.scopedForDestination(original)
            var expected = try payload(original)
            expected.removeValue(forKey: "store")
            XCTAssertEqual(try payload(scoped) as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(scoped.value(forHTTPHeaderField: "Content-Length"), "\(scoped.httpBody!.count)")
            XCTAssertEqual(scoped.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-key")
            XCTAssertEqual(try payload(original)["store"] as? Bool, false, "Do not mutate the reusable request")
        }
    }

    func testStoreAndCacheKeyAreRemovedTogether() throws {
        let original = try request("https://api.mistral.ai/v1/chat/completions", fields: [
            "store": false, "prompt_cache_key": "chat-fixture", "model": "mistral-large-4",
        ])
        let scoped = CustomEndpointClient.scopedForDestination(original)
        XCTAssertEqual(try payload(scoped) as NSDictionary, ["model": "mistral-large-4"] as NSDictionary)
        XCTAssertEqual(scoped.value(forHTTPHeaderField: "Content-Length"), "\(scoped.httpBody!.count)")
    }

    func testOfficialOpenAIKeepsStoreFalseAndOriginalBody() throws {
        for path in ["chat/completions", "responses"] {
            let original = try request("https://api.openai.com/v1/\(path)", fields: ["store": false, "model": "fixture"])
            XCTAssertEqual(CustomEndpointClient.scopedForDestination(original).httpBody, original.httpBody)
        }
    }

    func testThirdPartyResponsesKeepsStoreFalse() throws {
        let original = try request("https://gateway.test/v1/responses", fields: ["store": false, "model": "fixture"])
        XCTAssertEqual(CustomEndpointClient.scopedForDestination(original).httpBody, original.httpBody,
                       "Responses has a separate request contract")
    }

    func testOfficialPrimaryToThirdPartyBackupScopesEachAttempt() async throws {
        let inner = StoreRecordingTransport()
        let client = CustomEndpointClient(inner: inner, primary: "https://api.openai.com/v1", backups: ["https://api.mistral.ai/v1"])
        let original = try request("https://api.openai.com/v1/chat/completions", fields: ["store": false, "model": "fixture"])
        let response = try await client.send(original)
        XCTAssertEqual(response.statusCode, 200)
        let attempts = await inner.requests
        XCTAssertEqual(attempts.count, 2)
        guard attempts.count == 2 else { return }
        XCTAssertEqual(try payload(attempts[0])["store"] as? Bool, false)
        XCTAssertNil(try payload(attempts[1])["store"])
        XCTAssertEqual(attempts[1].url?.host, "api.mistral.ai")
    }

    /// Exercise the pinned SDK and the same transport used by Test Connection and the chat loop.
    func testStrictEndpointAcceptsConnectionCheckAndRealChatWithoutRetry() async throws {
        ModelServerStub.clear()
        ModelServerStub.additionalHosts = ["api.mistral.ai"]
        URLProtocol.registerClass(ModelServerStub.self)
        defer { URLProtocol.unregisterClass(ModelServerStub.self); ModelServerStub.clear() }
        ModelServerStub.responder = { _, data in
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if body["store"] != nil {
                return (422, "application/json", #"{"object":"error","message":{"detail":[{"type":"extra_forbidden","loc":["body","store"],"msg":"Extra inputs are not permitted","input":false}]}}"#)
            }
            return (200, "text/event-stream", FakeCompletions.text("OK"))
        }
        let checked = await ConnectionCheck.runCustom(url: "https://api.mistral.ai/v1", key: "synthetic-key",
                                                      modelID: "mistral-large-4", api: .chatCompletions, reasoning: false)
        XCTAssertTrue(checked.result.passed, "\(checked.result)")
        let model = try XCTUnwrap(ModelProvider.custom.piModel("mistral-large-4", customURL: "https://api.mistral.ai/v1",
                                                              customAPI: .chatCompletions, customReasoning: false))
        let loop = PiLoop(provider: .custom, model: model, tools: [], sessionId: "store-compat-fixture") { _ in
            XCTFail("This text-only reply must not invoke a phone tool")
            return PokiCore.ToolAnswer(text: "Unexpected tool", jpeg: nil, isError: true)
        }
        let outcome = await loop.run("Hello", instructions: "Reply briefly.", maxTurns: 2) { _ in }
        XCTAssertEqual(outcome, PiLoop.Outcome.done)
        XCTAssertEqual(ModelServerStub.requests.count, 2, "Exactly one request per operation; no retry after 422")
        for sent in ModelServerStub.requests {
            XCTAssertEqual(sent.url?.path, "/v1/chat/completions")
            XCTAssertNil(sent.json["store"])
            XCTAssertEqual(sent.json["model"] as? String, "mistral-large-4")
        }
    }
}

private actor StoreRecordingTransport: ProviderHTTPClient {
    private(set) var requests: [URLRequest] = []
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        requests.append(request)
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let status = request.url?.host == "api.openai.com" ? 503 : body?["store"] == nil ? 200 : 422
        return ProviderHTTPResponse(statusCode: status, headers: ["content-type": "application/json"], body: Data("{}".utf8))
    }
}
