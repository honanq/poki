import Foundation
import PiSwiftAgent
import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

@MainActor
final class PiLoopContextTests: XCTestCase {
    func testLongTaskBoundsToolReplayAndKeepsRecentObservationsAndStablePrefixes() async throws {
        let steps = 128
        let server = try FakeCompletions(replies: (1...steps).map {
            FakeCompletions.tool("look", ["step": $0])
        } + [FakeCompletions.text("Finished all pages.")])
        let model = fixtureModel(on: server)
        let tool = ToolSpec(name: "look", description: "Read a page.", schema: [
            "type": "object", "properties": ["step": ["type": "integer"]], "required": ["step"],
        ])
        var performed = 0
        func output(_ step: Int) -> String {
            "Page \(step): \(step.isMultiple(of: 5) ? "Action failed" : "Read succeeded")\n"
                + String(repeating: "accessibility element \(step)\n", count: 350)
                + "\nEnd of page \(step)"
        }
        func picture(_ step: Int) -> String { Data("screenshot-\(step)".utf8).base64EncodedString() }
        let loop = PiLoop(provider: .custom, model: model, tools: [tool], sessionId: "context-session") { _ in
            performed += 1
            return PokiCore.ToolAnswer(text: output(performed), jpeg: Data("screenshot-\(performed)".utf8),
                                       isError: performed.isMultiple(of: 5))
        }

        let outcome = await loop.run("Read all 128 pages.", instructions: "Keep reading.", maxTurns: 140) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(performed, steps)
        let requests = server.requests
        XCTAssertEqual(requests.count, 129, "The full task must run before its replay size is measured")
        guard requests.count == 129 else { return }
        let messages = try requests.map { try XCTUnwrap($0["messages"] as? [[String: Any]]) }
        let replay = messages.map { request in
            request.filter { $0["role"] as? String == "tool" }
                .compactMap { $0["content"] as? String }.reduce(0) { $0 + $1.count }
        }
        let firstHalf = replay.prefix(65).reduce(0, +)
        let total = replay.reduce(0, +)
        print("Tool replay: 64 steps=\(firstHalf) chars; 128 steps=\(total) chars; peak=\(replay.max() ?? 0) chars")
        XCTAssertLessThan(Double(total), Double(firstHalf) * 2.3, "Doubling a long task should roughly double replay")
        XCTAssertLessThan(replay.max() ?? 0, 80_000, "Old UI trees must leave the request window")
        XCTAssertLessThanOrEqual(messages.last!.filter { $0["role"] as? String == "tool" }.count, 11)
        for step in 125...128 {
            XCTAssertTrue(messages.last!.contains { $0["content"] as? String == output(step) }, "Keep recent output \(step) intact")
        }
        for step in 1...steps {
            XCTAssertEqual(imageURLs(messages[step]), ["data:image/jpeg;base64," + picture(step)], "Observation \(step)")
        }
        for step in [5, 13, 125] {
            try assertTextPrefix(messages[step], of: messages[step + 1])
        }
        let rawResults = loop.messages.compactMap { message -> ToolResultMessage? in
            if case .toolResult(let result) = message { return result }
            return nil
        }
        XCTAssertEqual(rawResults.count, 128, "Request compaction must not erase the session transcript")
        XCTAssertTrue(rawResults.first!.content.contains { if case .text(let text) = $0 { return text.text == output(1) }; return false })
        XCTAssertTrue(rawResults.first!.content.contains { if case .image(let image) = $0 { return image.data == picture(1) }; return false })
    }

    func testWindowPreservesScopeAndDecisionsUnderTheirOriginalRoles() async throws {
        let server = try FakeCompletions(replies: [FakeCompletions.text("Done.")])
        let model = fixtureModel(on: server)
        let scope = "Only inspect the selected item."
        let explanation = "I will inspect without changing it."
        let decisions: [(name: String, result: String, target: String, error: Bool)] = [
            (Harness.confirmationName, "No permission was granted.", "delete item", true),
            (Harness.confirmationName, "The owner allowed inspection.", "inspect item", false),
            ("ask_user", "The owner chose the second item.", "which item", false),
            ("finish_task", "The inspection was recorded.", "inspection result", false),
        ]
        var carried: [AgentMessage] = [.user(UserMessage(content: .text(scope)))]
        let decisionsSent = (0..<24).flatMap { _ in decisions }
        let history = decisionsSent + (0..<16).map { (name: "look", result: "Observation \($0)", target: "selected item", error: false) }
        for (index, item) in history.enumerated() {
            let id = "proof-\(index)"
            let call = PiSwiftAI.ToolCall(id: id, name: item.name, arguments: ["target": AnyCodable(item.target)])
            var content: [ContentBlock] = [.toolCall(call)]
            if index == decisionsSent.count { content.insert(.text(TextContent(text: explanation)), at: 0) }
            let assistant = AssistantMessage(content: content, api: model.api, provider: model.provider, model: model.id,
                usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0), stopReason: .toolUse)
            carried.append(.assistant(assistant))
            carried.append(.toolResult(ToolResultMessage(toolCallId: id, toolName: item.name,
                content: [.text(TextContent(text: item.result))], isError: item.error)))
        }
        let loop = PiLoop(provider: .custom, model: model, tools: [], carrying: carried) { _ in
            XCTFail("Sending history must not execute an earlier tool")
            return PokiCore.ToolAnswer(text: "Unexpected call", jpeg: nil, isError: true)
        }
        let outcome = await loop.run("Summarize.", instructions: "Summarize the inspection.", maxTurns: 2) { _ in }
        XCTAssertEqual(outcome, .done)
        let sent = try XCTUnwrap(server.requests.first?["messages"] as? [[String: Any]])
        let calls = sent.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }
        XCTAssertLessThanOrEqual(sent.filter { $0["role"] as? String == "tool" }.count, 18)
        XCTAssertEqual(loop.messages.filter { if case .toolResult = $0 { return true }; return false }.count, history.count)
        for (index, decision) in decisions.enumerated() {
            let id = "proof-\(decisionsSent.count - decisions.count + index)"
            let call = try XCTUnwrap(calls.first { $0["id"] as? String == id })
            let function = try XCTUnwrap(call["function"] as? [String: Any])
            XCTAssertEqual(function["name"] as? String, decision.name)
            let args = try XCTUnwrap(function["arguments"] as? String)
            let target = try JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: String]
            XCTAssertEqual(target?["target"], decision.target)
            let result = try XCTUnwrap(sent.first { $0["tool_call_id"] as? String == id })
            XCTAssertEqual(result["role"] as? String, "tool")
            XCTAssertEqual(result["content"] as? String, decision.result)
        }
        XCTAssertTrue(sent.contains { $0["role"] as? String == "user" && $0["content"] as? String == scope })
        XCTAssertTrue(sent.contains { $0["role"] as? String == "assistant" && $0["content"] as? String == explanation })
        let evicted = "proof-\(decisionsSent.count)"
        XCTAssertFalse(calls.contains { $0["id"] as? String == evicted })
        XCTAssertFalse(sent.contains { $0["tool_call_id"] as? String == evicted })
    }

    func testCarriedHistoryIsRevokedBeforeOldOutputReachesTheModel() async throws {
        let server = try FakeCompletions(replies: [FakeCompletions.text("Continued safely.")])
        let model = fixtureModel(on: server)
        let canary = "SYNTHETIC_PRIVATE_HISTORY_CANARY"
        let picture = Data("private-history-picture".utf8).base64EncodedString()
        let carried: [AgentMessage] = (0..<8).flatMap { step -> [AgentMessage] in
            let name = step == 1 ? "screen_history" : "look"
            let id = "carried-\(step)"
            let call = PiSwiftAI.ToolCall(id: id, name: name, arguments: [:])
            let assistant = AssistantMessage(content: [.toolCall(call)], api: model.api,
                                             provider: model.provider, model: model.id,
                                             usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                                             stopReason: .toolUse)
            let image = step == 1 ? picture : Data("public-picture-\(step)".utf8).base64EncodedString()
            let result = ToolResultMessage(toolCallId: id, toolName: name,
                content: [.text(TextContent(text: step == 1 ? canary : "Public page \(step)")),
                          .image(ImageContent(data: image, mimeType: "image/jpeg"))],
                details: step == 1 ? AnyCodable(["private": canary]) : nil, isError: false)
            return [.assistant(assistant), .toolResult(result)]
        }
        let loop = PiLoop(provider: .custom, model: model, tools: [], carrying: carried) { _ in
            XCTFail("The model should only finish this carried conversation")
            return PokiCore.ToolAnswer(text: "Unexpected tool", jpeg: nil, isError: true)
        }

        let outcome = await loop.run("Continue the task.", instructions: "Answer briefly.", maxTurns: 2) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(server.requests.count, 1)
        let request = try XCTUnwrap(server.requests.first)
        let messages = try XCTUnwrap(request["messages"] as? [[String: Any]])
        let revoked = try XCTUnwrap(messages.first { $0["tool_call_id"] as? String == "carried-1" })
        XCTAssertEqual(revoked["content"] as? String, PokiCore.screenHistoryRevokedMessage)
        let payload = String(decoding: try canonical(request), as: UTF8.self)
        XCTAssertFalse(payload.contains(canary))
        XCTAssertFalse(payload.contains(picture))
    }

    func testLatestScreenshotSurvivesTextOnlyResultsAndIsReplacedByTheNextScreenshot() async throws {
        let steps = 40
        let server = try FakeCompletions(replies: (1...steps).map { step in
            FakeCompletions.tool(step == 1 ? "look" : "do", ["step": step, "picture": step == 1 || step == 25])
        } + [FakeCompletions.text("Finished reading.")])
        var performed = 0
        func picture(_ step: Int) -> Data { Data("sparse-picture-\(step)".utf8) }
        let loop = PiLoop(provider: .custom, model: fixtureModel(on: server),
                          tools: [fixtureTool("look"), fixtureTool("do")]) { _ in
            performed += 1
            return PokiCore.ToolAnswer(text: "Page \(performed)\n" + String(repeating: "Public page element\n", count: 250),
                                       jpeg: performed == 1 || performed == 25 ? picture(performed) : nil,
                                       isError: false)
        }

        let outcome = await loop.run("Read the picture, then continue with text-only pages.",
                                     instructions: "Keep reading.", maxTurns: 45) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(performed, 40)
        XCTAssertEqual(server.requests.count, 41)
        guard server.requests.count == 41 else { return }
        let messages = try server.requests.map { try XCTUnwrap($0["messages"] as? [[String: Any]]) }
        for step in 1...steps {
            let expected = picture(step < 25 ? 1 : 25).base64EncodedString()
            XCTAssertEqual(imageURLs(messages[step]), ["data:image/jpeg;base64," + expected], "Observation \(step)")
        }
        let firstID = try XCTUnwrap(messages[1].first { $0["role"] as? String == "tool" }?["tool_call_id"] as? String)
        let pinned = try XCTUnwrap(messages[12].first { $0["tool_call_id"] as? String == firstID })
        XCTAssertLessThan(try XCTUnwrap(pinned["content"] as? String).count, 600,
                          "Keeping an older image must not keep its full UI tree")
        XCTAssertLessThanOrEqual(messages.map { $0.filter { $0["role"] as? String == "tool" }.count }.max() ?? 0, 12)
        // At step 25 the new screenshot releases the old pinned call/result pair as well.
        for step in [9, 13, 25, 26, 37] {
            try assertTextPrefix(messages[step], of: messages[step + 1])
        }
        XCTAssertFalse(messages[25].contains { $0["tool_call_id"] as? String == firstID })
    }

    func testRetrievedScreenshotIsKeptOnlyWhenNewerThanTheLatestObservation() async throws {
        let pictured = [1: "get_screenshot", 2: "get_screenshot", 3: "look", 4: "get_screenshot",
                        5: "get_screenshot", 17: "get_screenshot", 18: "do", 19: "get_screenshot"]
        let steps = 32
        let server = try FakeCompletions(replies: (1...steps).map { step in
            FakeCompletions.tool(pictured[step] ?? "do", ["step": step])
        } + [FakeCompletions.text("Done.")])
        var performed = 0
        func picture(_ step: Int) -> Data { Data("retrieval-picture-\(step)".utf8) }
        let loop = PiLoop(provider: .custom, model: fixtureModel(on: server),
                          tools: [fixtureTool("get_screenshot"), fixtureTool("look"), fixtureTool("do")]) { _ in
            performed += 1
            return PokiCore.ToolAnswer(text: "Page \(performed)", jpeg: pictured[performed] == nil ? nil : picture(performed),
                                       isError: false)
        }
        let outcome = await loop.run("Read the selected pages.", instructions: "Keep reading.", maxTurns: 35) { _ in }
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(server.requests.count, steps + 1)
        guard server.requests.count == steps + 1 else { return }
        let messages = try server.requests.map { try XCTUnwrap($0["messages"] as? [[String: Any]]) }
        let intervals: [(ClosedRange<Int>, [Int])] = [(1...1, [1]), (2...2, [2]), (3...3, [3]), (4...4, [3, 4]),
            (5...16, [3, 5]), (17...17, [3, 17]), (18...18, [18]), (19...32, [18, 19])]
        for (interval, indices) in intervals {
            let expected = indices.map { "data:image/jpeg;base64," + picture($0).base64EncodedString() }
            for step in interval {
                XCTAssertEqual(imageURLs(messages[step]), expected, "Screenshot selection at step \(step)")
                let calls = messages[step].flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }
                XCTAssertEqual(calls.compactMap { $0["id"] as? String }, messages[step].compactMap { $0["tool_call_id"] as? String })
                XCTAssertLessThanOrEqual(calls.count, 13)
            }
        }
    }

    func testRepeatedCallIDsKeepRecentResultsAndMatchingCalls() async throws {
        let steps = 32
        let replies = try (1...steps).map { step in
            try toolReply("look", arguments: ["step": step], id: "call_reused")
        }
        let server = try FakeCompletions(replies: replies + [FakeCompletions.text("Finished reading.")])
        var performed = 0
        func output(_ step: Int) -> String { "Page \(step)\n" + String(repeating: "Page \(step) element\n", count: 100) }
        func picture(_ step: Int) -> Data { Data("repeated-id-picture-\(step)".utf8) }
        let loop = PiLoop(provider: .custom, model: fixtureModel(on: server), tools: [fixtureTool("look")]) { _ in
            performed += 1
            return PokiCore.ToolAnswer(text: output(performed), jpeg: picture(performed), isError: false)
        }

        let outcome = await loop.run("Read each page.", instructions: "Keep reading.", maxTurns: 35) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(performed, 32)
        XCTAssertEqual(server.requests.count, 33)
        guard server.requests.count == 33 else { return }
        for step in [8, 12, 32] {
            let request = server.requests[step]
            let messages = try XCTUnwrap(request["messages"] as? [[String: Any]])
            let results = messages.filter { $0["role"] as? String == "tool" }
            let calls = messages.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }
            XCTAssertEqual(imageURLs(messages), ["data:image/jpeg;base64," + picture(step).base64EncodedString()])
            print("Repeated call ID: results=\(step) deliveredResults=\(results.count) deliveredCalls=\(calls.count)")
            for recent in (step - 3)...step {
                XCTAssertTrue(results.contains { $0["content"] as? String == output(recent) }, "Keep recent result \(recent)")
            }
            XCTAssertEqual(calls.compactMap { $0["id"] as? String }, results.compactMap { $0["tool_call_id"] as? String })
            let calledSteps = try calls.map { call -> Int in
                let function = try XCTUnwrap(call["function"] as? [String: Any])
                let arguments = try XCTUnwrap(function["arguments"] as? String)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])
                return try XCTUnwrap(object["step"] as? Int)
            }
            XCTAssertEqual(Array(calledSteps.suffix(4)), [step - 3, step - 2, step - 1, step])
            XCTAssertLessThanOrEqual(results.count, 11)
        }
    }

    func testDeepSeekRequestsUseAutomaticPrefixCachingWithoutUnknownCacheFields() async throws {
        let account = "model-key.deepseek"
        let priorKey = try Keychain.read(account)
        defer {
            if let priorKey { try? Keychain.write(priorKey, account: account) }
            else { Keychain.delete(account) }
        }
        try Keychain.write(Data("synthetic-deepseek-key".utf8), account: account)
        let server = try FakeCompletions(replies: [FakeCompletions.text("First."), FakeCompletions.text("Second.")],
            rejectRequest: { headers, json in
                if json["prompt_cache_key"] != nil || json["prompt_cache_retention"] != nil
                    || headers["session_id"] != nil || headers["x-session-id"] != nil {
                    return ("400 Bad Request", #"{"error":{"message":"Unknown cache field"}}"#)
                }
                return nil
            })
        let model = fixtureModel(on: server, provider: "deepseek")
        let loop = PiLoop(provider: .deepseek, model: model, tools: [], sessionId: "deepseek-session") { _ in
            PokiCore.ToolAnswer(text: "Unexpected tool", jpeg: nil, isError: true)
        }

        let first = await loop.run("First question.", instructions: "Answer briefly.", maxTurns: 2) { _ in }
        let second = await loop.run("Second question.", instructions: "Answer briefly.", maxTurns: 2) { _ in }

        XCTAssertEqual(first, .done)
        XCTAssertEqual(second, .done)
        XCTAssertEqual(server.requests.count, 2)
        // DeepSeek documents automatic prefix matching, not OpenAI's prompt_cache_key.
        XCTAssertNil(PiLoop.sessionCacheKey(for: .deepseek, model: model, sessionID: "deepseek-session"))
        for request in server.requests {
            XCTAssertNil(request["prompt_cache_key"])
            XCTAssertNil(request["prompt_cache_retention"])
        }
        let requests = try server.requests.map { try XCTUnwrap($0["messages"] as? [[String: Any]]) }
        XCTAssertEqual(try canonical(Array(requests[1].prefix(requests[0].count))), try canonical(requests[0]))
    }

    private func fixtureModel(on server: FakeCompletions, provider: String = "poki-custom") -> Model {
        Model(id: "context-fixture", name: "Context fixture", api: .openAICompletions,
              provider: provider, baseUrl: "http://127.0.0.1:\(server.port)/v1",
              reasoning: false, input: [.text, .image],
              cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
              contextWindow: 200_000, maxTokens: 100)
    }

    private func fixtureTool(_ name: String) -> ToolSpec {
        ToolSpec(name: name, description: "Read a page.", schema: [
            "type": "object", "properties": ["step": ["type": "integer"], "picture": ["type": "boolean"]],
            "required": ["step"],
        ])
    }

    private func toolReply(_ name: String, arguments: [String: Any], id: String) throws -> String {
        let arguments = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        let chunk: [String: Any] = [
            "id": "chatcmpl-window", "object": "chat.completion.chunk", "created": 0, "model": "context-fixture",
            "choices": [["index": 0, "finish_reason": "tool_calls", "delta": [
                "role": "assistant", "tool_calls": [["index": 0, "id": id, "type": "function",
                    "function": ["name": name, "arguments": arguments]]],
            ]]],
        ]
        return "data: \(String(decoding: try JSONSerialization.data(withJSONObject: chunk), as: UTF8.self))\n\ndata: [DONE]\n\n"
    }

    private func imageURLs(_ messages: [[String: Any]]) -> [String] {
        messages.flatMap { message -> [String] in
            let parts = message["content"] as? [[String: Any]] ?? []
            return parts.compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String }
        }
    }

    private func assertTextPrefix(_ earlier: [[String: Any]], of later: [[String: Any]],
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        // Chat Completions emits a separate user message for a tool's JPEG in these fixtures.
        let earlierText = earlier.filter { imageURLs([$0]).isEmpty }
        let laterText = later.filter { imageURLs([$0]).isEmpty }
        XCTAssertEqual(try canonical(earlierText), try canonical(Array(laterText.prefix(earlierText.count))),
                       file: file, line: line)
    }

    private func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
