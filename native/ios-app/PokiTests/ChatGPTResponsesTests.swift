import Foundation
import PiSwiftAI
import XCTest
@testable import Poki

final class ChatGPTResponsesTests: XCTestCase {
    func testRetryPolicyPreservesResponseAndStopsAtTheReplayBoundary() async throws {
        struct Scenario: Sendable {
            let name: String
            let replies: [Reply]
            var body = "OK\n"
            var failure: String?
            var submissions = 2
            var elapsed: TimeInterval = 0.5
            var cancelDuringBackoff = false
        }
        var scenarios = [
            Scenario(name: "connection lost before headers", replies: [.lost, .ok]),
            Scenario(name: "wrapped CFNetwork loss", replies: [.wrappedLoss, .ok]),
            Scenario(name: "timeout before headers", replies: [.timedOut, .ok]),
            Scenario(name: "connection lost before any body", replies: [.bodyDrop(started: false), .ok]),
            Scenario(name: "Retry-After seconds", replies: [.http(429, ["rEtRy-AfTeR": "3"]), .ok], elapsed: 3),
            Scenario(name: "excessive Retry-After", replies: [.http(503, ["Retry-After": "3600"]), .ok],
                     body: "", failure: "HTTP 503", submissions: 1, elapsed: 0),
            Scenario(name: "excessive Retry-After date", replies: [.http(503, ["Retry-After": "Fri, 01 Jan 2100 00:00:00 GMT"]), .ok],
                     body: "", failure: "HTTP 503", submissions: 1, elapsed: 0),
            Scenario(name: "network budget", replies: [.lost, .lost, .lost, .ok],
                     body: "", failure: "-1005", submissions: 3, elapsed: 1.5),
            Scenario(name: "started stream", replies: [.bodyDrop(started: true), .ok],
                     body: "partial\n", failure: "-1005", submissions: 1, elapsed: 0),
            Scenario(name: "cancel backoff", replies: [.http(503), .ok],
                     body: "", submissions: 1, elapsed: 0.5, cancelDuringBackoff: true),
        ]
        for status in [429, 502, 503] {
            scenarios.append(Scenario(name: "HTTP \(status) recovery", replies: [.http(status), .ok]))
            scenarios.append(Scenario(name: "HTTP \(status) budget", replies: [.http(status), .http(status), .http(status), .ok],
                                      body: "", failure: "HTTP \(status)", submissions: 3, elapsed: 1.5))
        }
        for status in [400, 401, 403] {
            scenarios.append(Scenario(name: "permanent HTTP \(status)", replies: [.http(status), .ok],
                                      body: "", failure: status == 401 ? "ChatGPT" : "HTTP \(status)",
                                      submissions: 1, elapsed: 0))
        }

        for scenario in scenarios {
            let server = ScriptedHTTP(scenario.replies)
            let clock = VirtualTime()
            let client = ChatGPTAccount.ResponsesClient(transport: server, sleep: { seconds in
                await clock.advance(seconds)
                if scenario.cancelDuringBackoff { withUnsafeCurrentTask { $0?.cancel() } }
                try Task.checkCancellation()
            })
            var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/codex/responses")!)
            request.httpMethod = "POST"
            request.httpBody = Data(#"{"input":"fixture prompt"}"#.utf8)
            let sent = request
            let observed = await Task { () -> Observation in
                var body = Data()
                do {
                    let response = try await client.send(sent, timeoutPolicy: .responseHeadersOnly)
                    for try await chunk in response.body { body.append(chunk) }
                    return Observation(body: body)
                } catch {
                    return Observation(body: body, failure: error.localizedDescription, cancelled: error is CancellationError)
                }
            }.value

            XCTAssertEqual(String(decoding: observed.body, as: UTF8.self), scenario.body, scenario.name)
            if scenario.cancelDuringBackoff {
                XCTAssertTrue(observed.cancelled, scenario.name)
            } else if let failure = scenario.failure {
                XCTAssertTrue(observed.failure?.contains(failure) == true, "\(scenario.name): \(observed.failure ?? "no failure")")
            } else {
                XCTAssertNil(observed.failure, scenario.name)
            }
            let requests = await server.requests
            XCTAssertEqual(requests.count, scenario.submissions, scenario.name)
            XCTAssertTrue(requests.allSatisfy { $0 == sent.httpBody }, "The replay must preserve the request body")
            let elapsed = await clock.elapsed
            XCTAssertEqual(elapsed, scenario.elapsed, accuracy: 0.001, scenario.name)
            XCTAssertFalse(observed.failure?.contains("test-private-credential") == true, scenario.name)
        }
    }

    private struct Observation: Sendable {
        var body: Data
        var failure: String?
        var cancelled = false
    }

    private enum Reply: Sendable {
        case lost, wrappedLoss, timedOut, ok
        case http(Int, [String: String] = [:])
        case bodyDrop(started: Bool)
    }

    private actor VirtualTime {
        var elapsed: TimeInterval = 0
        func advance(_ seconds: TimeInterval) { elapsed += seconds }
    }

    private actor ScriptedHTTP: ProviderHTTPClient {
        private var replies: [Reply]
        private(set) var requests: [Data?] = []

        init(_ replies: [Reply]) { self.replies = replies }

        func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
            try await send(request, timeoutPolicy: .request)
        }

        func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
            requests.append(request.httpBody)
            guard !replies.isEmpty else { throw URLError(.badURL) }
            switch replies.removeFirst() {
            case .lost: throw Self.connectionLost()
            case .wrappedLoss:
                throw NSError(domain: "fixture-wrapper", code: 1,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: "kCFErrorDomainCFNetwork", code: -1005)])
            case .timedOut: throw URLError(.timedOut)
            case .ok: return ProviderHTTPResponse(statusCode: 200, body: Data("OK\n".utf8))
            case .http(let status, let headers):
                return ProviderHTTPResponse(statusCode: status, headers: headers,
                                            body: Data("Authorization: Bearer test-private-credential".utf8))
            case .bodyDrop(let started):
                return ProviderHTTPResponse(statusCode: 200, body: AsyncThrowingStream { continuation in
                    if started { continuation.yield(Data("partial\n".utf8)) }
                    continuation.finish(throwing: Self.connectionLost())
                })
            }
        }

        private static func connectionLost() -> NSError {
            NSError(domain: NSURLErrorDomain, code: -1005,
                    userInfo: [NSLocalizedDescriptionKey: "Authorization: Bearer test-private-credential"])
        }
    }
}
