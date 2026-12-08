import Foundation
import PiSwiftAI
import PiSwiftAgent
import XCTest
@testable import Poki

final class GeminiRetryTests: XCTestCase {
    private struct Fixture: ProviderHTTPClient {
        let response: ProviderHTTPResponse
        func send(_ request: URLRequest) async throws -> ProviderHTTPResponse { response }
    }

    func testBodyDelayHonorsLongerHeaderAndPreservesError() async throws {
        let body = Data(#"{"error":{"status":"RESOURCE_EXHAUSTED","message":"Please retry in 3.811770317s.","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"3s"}]}}"#.utf8)
        let transport = GeminiRetryTransport(underlying: Fixture(response:
            ProviderHTTPResponse(statusCode: 429, headers: ["Retry-After": "5"], body: body)))
        let result = try await transport.send(URLRequest(url: URL(string: "https://fixture.invalid")!))
        XCTAssertEqual(result.headers["retry-after-ms"], "5000.0")
        var preserved = Data()
        for try await chunk in result.body { preserved.append(chunk) }
        XCTAssertEqual(preserved, body)
    }

    func testQuotaWithoutRetryGuidanceStopsRetrying() async throws {
        let body = Data(#"{"error":{"status":"RESOURCE_EXHAUSTED","message":"Daily quota exhausted."}}"#.utf8)
        let transport = GeminiRetryTransport(underlying: Fixture(response:
            ProviderHTTPResponse(statusCode: 429, body: body)))
        let result = try await transport.send(URLRequest(url: URL(string: "https://fixture.invalid")!))
        XCTAssertEqual(result.headers["x-should-retry"], "false")
    }

    func testBodyOnlyDelayUsesLongerMessageGuidance() async throws {
        let body = Data(#"{"error":{"status":"RESOURCE_EXHAUSTED","message":"Please retry in 3.811770317s.","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"3s"}]}}"#.utf8)
        let transport = GeminiRetryTransport(underlying: Fixture(response:
            ProviderHTTPResponse(statusCode: 429, body: body)))
        let result = try await transport.send(URLRequest(url: URL(string: "https://fixture.invalid")!))
        XCTAssertEqual(result.headers["retry-after-ms"], "3812.0")
    }
    func testOversizedChunkedErrorPreservesEveryByte() async throws {
        let chunks = [Data(repeating: 65, count: 40_000),
                      Data(repeating: 66, count: 30_000),
                      Data(repeating: 67, count: 10_000)]
        let response = ProviderHTTPResponse(statusCode: 429, body: AsyncThrowingStream { continuation in
            for chunk in chunks { continuation.yield(chunk) }
            continuation.finish()
        })
        let transport = GeminiRetryTransport(underlying: Fixture(response: response))
        let result = try await transport.send(URLRequest(url: URL(string: "https://fixture.invalid")!))
        var received = Data()
        for try await chunk in result.body { received.append(chunk) }
        XCTAssertEqual(received, chunks.reduce(into: Data()) { $0.append($1) })
        XCTAssertNil(result.headers["retry-after-ms"])
    }

    func testUnguidedErrorsAreNotRetriedAndPreserveFirstBody() async throws {
        actor Counting: ProviderHTTPClient {
            var count = 0
            let data: Data
            let headers: [String: String]
            init(data: Data, headers: [String: String]) { self.data = data; self.headers = headers }
            func attempts() -> Int { count }
            func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
                count += 1
                return ProviderHTTPResponse(statusCode: 429, headers: headers, body: AsyncThrowingStream { continuation in
                    for start in stride(from: 0, to: data.count, by: 40_000) {
                        continuation.yield(data.subdata(in: start..<min(start + 40_000, data.count)))
                    }
                    continuation.finish()
                })
            }
        }
        let chunks = [Data(repeating: 65, count: 40_000), Data(repeating: 66, count: 30_000), Data(repeating: 67, count: 10_000)]
        for (body, headers) in [
            (chunks.reduce(into: Data()) { $0.append($1) }, [String: String]()),
            (Data(#"{"error":{"message":"quota exhausted"}}"#.utf8), ["Retry-After": "unknown"])
        ] {
            let source = Counting(data: body, headers: headers)
            let model = Model(id: "fixture", name: "Fixture", api: .googleGenerativeAI,
                              provider: "google", baseUrl: "https://fixture.invalid",
                              reasoning: false, input: [.text],
                              cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                              contextWindow: 8192, maxTokens: 1024)
            var options = SimpleStreamOptions()
            options.apiKey = "fixture"
            options.maxRetries = 2
            options.httpClient = GeminiRetryTransport(underlying: source)
            let stream = try streamGeminiWithRetry(model: model, context: Context(messages: []), options: options)
            for await _ in stream {}
            let result = await stream.result()
            XCTAssertEqual(result.stopReason, .error)
            XCTAssertTrue(result.errorMessage?.contains(String(decoding: body, as: UTF8.self)) == true)
            let count = await source.attempts()
            XCTAssertEqual(count, 1)
        }
    }

    func testHTTPDateRetryFormatsReachSecondAttempt() async throws {
        actor Attempts: ProviderHTTPClient {
            var count = 0
            let date: String
            let body: Data
            init(date: String, body: Data) { self.date = date; self.body = body }
            func attempts() -> Int { count }
            func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
                count += 1
                if count == 1 {
                    return ProviderHTTPResponse(statusCode: 429, headers: ["Retry-After": date],
                        body: AsyncThrowingStream { continuation in
                            for start in stride(from: 0, to: body.count, by: 30_000) {
                                continuation.yield(body.subdata(in: start..<min(start + 30_000, body.count)))
                            }
                            continuation.finish()
                        })
                }
                let payload = #"{"candidates":[{"content":{"parts":[{"text":"Done"}]},"finishReason":"STOP"}]}"#
                return ProviderHTTPResponse(statusCode: 200, body: Data("data: \(payload)\n\n".utf8))
            }
        }
        // Past dates exercise all wire formats without introducing a timed wait.
        for date in ["Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT",
                     "Sun Nov  6 08:49:37 1994"] {
            for body in [Data(#"{"error":{"message":"retry"}}"#.utf8), Data(repeating: 65, count: 80_000)] {
                let source = Attempts(date: date, body: body)
                let model = Model(id: "fixture", name: "Fixture", api: .googleGenerativeAI,
                                  provider: "google", baseUrl: "https://fixture.invalid",
                                  reasoning: false, input: [.text],
                                  cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                                  contextWindow: 8192, maxTokens: 1024)
                var options = SimpleStreamOptions()
                options.apiKey = "fixture"
                options.maxRetries = 2
                options.httpClient = GeminiRetryTransport(underlying: source)
                let stream = try streamGeminiWithRetry(model: model, context: Context(messages: []), options: options)
                for await _ in stream {}
                let result = await stream.result()
                let count = await source.attempts()
                XCTAssertEqual(count, 2, "\(date), \(body.count) bytes")
                XCTAssertEqual(result.stopReason, .stop, "\(date), \(body.count) bytes")
            }
        }
    }

    func testProviderRetryDoesNotRepeatCompletedAgentTool() async throws {
        actor Attempts: ProviderHTTPClient {
            var requests = 0
            var executions = 0
            func execute() { executions += 1 }
            func counts() -> (Int, Int) { (requests, executions) }
            func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
                requests += 1
                if requests == 1 {
                    return ProviderHTTPResponse(statusCode: 429, body: Data(
                        #"{"error":{"status":"RESOURCE_EXHAUSTED","details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"0.01s"}]}}"#.utf8))
                }
                let payload = #"{"candidates":[{"content":{"parts":[{"text":"Done"}]},"finishReason":"STOP"}]}"#
                return ProviderHTTPResponse(statusCode: 200, body: Data("data: \(payload)\n\n".utf8))
            }
        }
        let attempts = Attempts()
        let model = Model(id: "fixture", name: "Fixture", api: .googleGenerativeAI,
                          provider: "google", baseUrl: "https://fixture.invalid",
                          reasoning: false, input: [.text],
                          cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                          contextWindow: 8192, maxTokens: 1024)
        let tool = AgentTool(label: "Action", name: "action", description: "Fixture action",
                             parameters: ["type": AnyCodable("object")]) { _, _, _, _ in
            await attempts.execute()
            return AgentToolResult(content: [.text(TextContent(text: "Completed"))])
        }
        let calls = LockedState(0)
        let stream = agentLoop(prompts: [.user(UserMessage(content: .text("Do it")))],
            context: AgentContext(messages: [], tools: [tool]),
            config: AgentLoopConfig(model: model, convertToLlm: { $0.compactMap(\.asMessage) }),
            streamFn: { model, context, options in
                let first = calls.withLock { count in defer { count += 1 }; return count == 0 }
                if first {
                    let message = AssistantMessage(content: [.toolCall(ToolCall(id: "one", name: "action", arguments: [:]))],
                        api: .googleGenerativeAI, provider: "google", model: "fixture",
                        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                        stopReason: .toolUse)
                    let result = AssistantMessageEventStream()
                    result.push(.done(reason: .toolUse, message: message))
                    result.end(message)
                    return result
                }
                var options = options
                options.apiKey = "fixture"
                options.maxRetries = 2
                options.httpClient = GeminiRetryTransport(underlying: attempts)
                return try streamGeminiWithRetry(model: model, context: Context(messages: context.messages), options: options)
            })
        for await _ in stream {}
        let messages = await stream.result()
        let counts = await attempts.counts()
        XCTAssertEqual(counts.0, 2)
        XCTAssertEqual(counts.1, 1)
        XCTAssertTrue(messages.contains { if case .assistant(let answer) = $0 { return answer.stopReason == .stop }; return false })
    }

}
