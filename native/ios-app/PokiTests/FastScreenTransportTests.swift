import Foundation
import PiSwiftAI
import XCTest
@testable import Poki

final class FastScreenTransportTests: XCTestCase {
    private func request(_ host: String = "proxy.test", model: String = "deepseek-flash",
                         route: String = "/tenant/chat/completions") throws -> URLRequest {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://\(host)\(route)")))
        request.httpMethod = "POST"
        request.timeoutInterval = 37
        request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
        request.setValue("route-a", forHTTPHeaderField: "X-Gateway")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "stream": true, "thinking": ["type": "enabled"], "reasoning_effort": "low",
            "reasoning": ["effort": "low", "exclude": true] as [String: Any],
            "messages": [["role": "user", "content": [["type": "image_url", "image_url": ["url": "data:image/png;base64,AA=="]] as [String: Any]]]],
            "tools": [["type": "function", "function": ["name": "tap"]] as [String: Any]],
        ] as [String: Any])
        request.setValue(String(request.httpBody!.count), forHTTPHeaderField: "Content-Length")
        return request
    }

    private func json(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func bytes(_ response: ProviderHTTPResponse) async throws -> Data {
        var data = Data()
        for try await chunk in response.body { data.append(chunk) }
        return data
    }

    func testFastViewAloneEditsReasoningAndPreservesRichBodyHeadersAndTimeout() async throws {
        for host in ["api.deepseek.com", "proxy.test"] {
            let transport = FlashHTTP { _, _ in .init(statusCode: 200, body: Data()) }
            let endpoint = CustomEndpointClient(inner: transport)
            let original = try request(host)
            _ = try await endpoint.forFastScreenDecision().send(original, timeoutPolicy: .responseHeadersOnly)
            _ = try await endpoint.send(original)
            let calls = await transport.calls
            XCTAssertEqual(calls.count, 2)
            let fast = try XCTUnwrap(calls.first)
            var expected = try json(original)
            expected["thinking"] = ["type": "disabled"]
            expected["reasoning_effort"] = nil
            expected["reasoning"] = ["exclude": true]
            XCTAssertEqual(try json(fast) as NSDictionary, expected as NSDictionary)
            XCTAssertEqual(fast.url, original.url)
            XCTAssertEqual(fast.timeoutInterval, 37)
            XCTAssertEqual(fast.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(fast.value(forHTTPHeaderField: "X-Gateway"), "route-a")
            XCTAssertEqual(fast.value(forHTTPHeaderField: "Content-Length"), String(fast.httpBody!.count))
            XCTAssertEqual(calls.last?.httpBody, original.httpBody)
            let policies = await transport.headerTimeouts
            XCTAssertEqual(policies, [true, false])
        }
    }

    func testStrictProxyAcceptsScopedLowAfterRejectingOnlyThinking() async throws {
        let transport = FlashHTTP { sent, _ in
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(sent.httpBody)) as? [String: Any]
            XCTAssertNil(body?["store"])
            XCTAssertNil(body?["prompt_cache_key"])
            XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Gateway"), "route-a")
            if body?["thinking"] != nil {
                return .init(statusCode: 400, body: Data("Unsupported parameter: 'thinking'".utf8))
            }
            return .init(statusCode: 200, body: Data("data: [DONE]\n\n".utf8))
        }
        var original = try request()
        var low = try json(original)
        low["thinking"] = nil
        low["store"] = false
        low["prompt_cache_key"] = "session"
        original.httpBody = try JSONSerialization.data(withJSONObject: low)
        let fast = CustomEndpointClient(inner: transport).forFastScreenDecision()
        let answer = try await fast.send(original)
        XCTAssertEqual(answer.statusCode, 200)
        let calls = await transport.calls
        XCTAssertEqual(calls.count, 2)
        let fallback = try XCTUnwrap(calls.last)
        XCTAssertEqual(try json(fallback) as NSDictionary,
                       try json(CustomEndpointClient.scopedForDestination(original)) as NSDictionary)
    }

    func testRejectionRetriesLowOnceAndCachesOnlyThatModelDestinationAndConversation() async throws {
        for (status, error) in [(400, #"{"error":{"message":"Unrecognized request argument supplied: thinking"}}"#),
                                (422, #"{"detail":[{"loc":["body","thinking"],"type":"extra_forbidden","msg":"Extra inputs are not permitted"}]}"#)] {
            let transport = FlashHTTP { _, _ in .init(statusCode: status, body: Data(error.utf8)) }
            let endpoint = CustomEndpointClient(inner: transport)
            let a = try request(), differentModel = try request(model: "deepseek-v4.1-flash")
            let anotherPath = try request(route: "/tenant2/chat/completions")
            for input in [a, a, differentModel, anotherPath] {
                let response = try await endpoint.forFastScreenDecision().send(input, timeoutPolicy: .responseHeadersOnly)
                let kept = try await bytes(response)
                XCTAssertEqual(response.statusCode, status)
                XCTAssertEqual(kept, Data(error.utf8))
            }
            _ = try await CustomEndpointClient(inner: transport).forFastScreenDecision().send(a, timeoutPolicy: .responseHeadersOnly)
            let calls = await transport.calls
            XCTAssertEqual(try calls.map { try json($0)["reasoning_effort"] as? String }, [nil, "low", "low", nil, "low", nil, "low", nil, "low"])
            XCTAssertEqual(calls.dropFirst().first?.httpBody, a.httpBody)
            let policies = await transport.headerTimeouts
            XCTAssertTrue(policies.allSatisfy { $0 })
        }
    }

    func testUnrelatedLargeAndOtherStatusErrorsAreReplayedExactlyOnce() async throws {
        let unknown = Data("unknown field 'thinking'".utf8)
        let invalidTools = Data(#"{"error":{"param":"tools","message":"invalid field 'thinking'"}}"#.utf8)
        let invalidImage = Data(#"{"error":{"message":"invalid field 'image_url'; request contained thinking"}}"#.utf8)
        let tooLarge = [unknown, Data(repeating: 65, count: 10000), Data("tail".utf8)]
        for (status, chunks) in [(400, [invalidTools]), (422, [invalidImage]), (400, tooLarge),
                                 (429, [unknown]), (503, [unknown]), (200, [Data("data: [DONE]\n\n".utf8)])] {
            let transport = FlashHTTP { _, _ in
                ProviderHTTPResponse(statusCode: status, headers: ["X-Trace": "123"], body: AsyncThrowingStream { continuation in
                    for chunk in chunks { continuation.yield(chunk) }
                    continuation.finish()
                })
            }
            let result = try await CustomEndpointClient(inner: transport).forFastScreenDecision().send(request())
            let received = try await bytes(result)
            XCTAssertEqual(received, chunks.reduce(into: Data()) { $0.append($1) })
            XCTAssertEqual(result.headers["X-Trace"], "123")
            let calls = await transport.calls
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testStreamFailureAfterHeadersPreservesBytesAndNeverRetriesOrMoves() async throws {
        for status in [200, 422] {
            let partial = Data((status == 200 ? "data: accepted\n\n" : "unknown field thinking").utf8)
            let transport = FlashHTTP { _, _ in
                ProviderHTTPResponse(statusCode: status, body: AsyncThrowingStream { continuation in
                    continuation.yield(partial)
                    continuation.finish(throwing: URLError(.networkConnectionLost))
                })
            }
            let endpoint = CustomEndpointClient(inner: transport, primary: "https://proxy.test/tenant",
                                                backups: ["https://backup.test/tenant"])
            let answer = try await endpoint.forFastScreenDecision().send(request())
            var received = Data()
            do {
                for try await chunk in answer.body { received.append(chunk) }
                XCTFail("Expected the original stream error")
            } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
            XCTAssertEqual(received, partial)
            let calls = await transport.calls
            XCTAssertEqual(calls.count, 1)
        }
    }

    func testBackupReappliesHostRulesToOriginalRequest() async throws {
        for (first, second) in [("proxy.test", "opencode.ai"), ("opencode.ai", "proxy.test")] {
            let transport = FlashHTTP { _, index in .init(statusCode: index == 0 ? 503 : 200, body: Data()) }
            let endpoint = CustomEndpointClient(inner: transport, primary: "https://\(first)/tenant",
                                                backups: ["https://\(second)/tenant"], conversationSessionID: "this-chat")
            var original = try request(first)
            original.setValue("this-chat", forHTTPHeaderField: "x-opencode-session")
            _ = try await endpoint.forFastScreenDecision().send(original)
            let calls = await transport.calls
            XCTAssertEqual(calls.map { $0.url?.host }, [first, second])
            for sent in calls {
                let official = sent.url?.host == "opencode.ai"
                XCTAssertEqual(try json(sent)["reasoning_effort"] as? String, official ? "low" : nil)
                if official { XCTAssertEqual(sent.httpBody, original.httpBody) }
            }
            XCTAssertEqual(calls.last?.value(forHTTPHeaderField: "x-opencode-session"), second == "opencode.ai" ? "this-chat" : nil)
        }
    }

    func testIncompatibleHostsAndOtherAPIsKeepOriginalRequest() async throws {
        let transport = FlashHTTP { _, _ in .init(statusCode: 200, body: Data()) }
        let fast = CustomEndpointClient(inner: transport).forFastScreenDecision()
        let inputs = try [request("api.openai.com"), request("openrouter.ai"), request("opencode.ai"),
                          request("token-plan.maas.qianwenaiapi.com"), request(route: "/v1/responses")]
        for original in inputs {
            _ = try await fast.send(original)
            let sent = await transport.calls.last
            XCTAssertEqual(sent?.httpBody, original.httpBody)
        }
    }

    func testTimeoutAndCancellationCannotIssueCompatibilityRetry() async throws {
        for cancel in [false, true] {
            let transport = FlashHTTP { _, _ in
                if cancel {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return .init(statusCode: 422, body: Data("unknown field thinking".utf8))
                }
                throw URLError(.timedOut)
            }
            let original = try request()
            let fast = CustomEndpointClient(inner: transport).forFastScreenDecision()
            let result = await Task { try await fast.send(original) }.result
            switch result {
            case .success: XCTFail("Expected \(cancel ? "cancellation" : "timeout")")
            case .failure(let error):
                if cancel { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual((error as? URLError)?.code, .timedOut) }
            }
            let calls = await transport.calls
            XCTAssertEqual(calls.count, 1)
        }
    }
}

private actor FlashHTTP: ProviderHTTPClient {
    typealias Respond = @Sendable (URLRequest, Int) throws -> ProviderHTTPResponse
    private let respond: Respond
    private(set) var calls: [URLRequest] = []
    private(set) var headerTimeouts: [Bool] = []
    init(_ respond: @escaping Respond) { self.respond = respond }
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        try await send(request, timeoutPolicy: .request)
    }
    func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
        calls.append(request)
        if case .responseHeadersOnly = timeoutPolicy { headerTimeouts.append(true) }
        else { headerTimeouts.append(false) }
        return try respond(request, calls.count - 1)
    }
}
