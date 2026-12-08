import Foundation
import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

@MainActor
final class ScreenDecisionSpeedTests: XCTestCase {
    func testOnlySuccessfulPhoneEvidenceIsMarked() {
        func read(failed: Bool = false, waiting: Bool = false, declined: Bool = false, paneNeedsRead: Bool = false) -> PokiCore.ToolAnswer {
            .init(text: "fixture", jpeg: nil, isError: failed, splitViewNeedsRead: paneNeedsRead,
                  screen: "fixture-tree", waitingForOwner: waiting, automationAuthorizationDeclined: declined, readApp: "fixture.app")
        }
        for tool in ["look", "do"] {
            XCTAssertTrue(ScreenDecisionSpeed.isObservation(tool, read()))
            for blocked in [read(failed: true), read(waiting: true), read(declined: true), read(paneNeedsRead: true)] {
                XCTAssertFalse(ScreenDecisionSpeed.isObservation(tool, blocked))
            }
            XCTAssertFalse(ScreenDecisionSpeed.isObservation(tool, .init(text: "success", jpeg: Data(), isError: false)))
        }
        XCTAssertFalse(ScreenDecisionSpeed.isObservation("screen_history", read()))
        XCTAssertFalse(ScreenDecisionSpeed.isObservation("request_confirmation", read()))
    }

    func testPinnedModelsAndUnknownProvidersChooseCompatibleRoutes() throws {
        let native = try XCTUnwrap(getModel(provider: "deepseek", modelId: "deepseek-flash"))
        XCTAssertEqual(ScreenDecisionSpeed.route(provider: .deepseek, model: native), .sdkOff)
        for id in ["gpt-6.2-sol", "gpt-6.2-astra"] {
            let model = try XCTUnwrap(getModel(provider: "openai", modelId: id))
            XCTAssertEqual(ScreenDecisionSpeed.route(provider: .openai, model: model), .standard)
        }
        let unknown = ModelProvider.customModel("local-model", baseUrl: "https://fixture.invalid", api: .openAICompletions, reasoning: true)
        XCTAssertEqual(ScreenDecisionSpeed.route(provider: .custom, model: unknown), .standard)
        let otherAPI = ModelProvider.customModel("deepseek-v4.1-flash", baseUrl: "https://fixture.invalid", api: .openAIResponses, reasoning: true)
        XCTAssertEqual(ScreenDecisionSpeed.route(provider: .custom, model: otherAPI), .standard)
    }

    // Send two tasks on the same Pi agent. Inspect the bytes received by the loopback provider.
    func testOnlyTheTurnAfterASuccessfulReadRequestsFastFlash() async throws {
        let isolated = try IsolatedTestStorage(prefix: "screen-speed")
        defer { try? isolated.tearDown() }
        let look = FakeCompletions.tool("look", [:])
        let server = try FakeCompletions(replies: [look, look, FakeCompletions.text("Done"), look, FakeCompletions.text("Done")])
        let model = ModelProvider.customModel("deepseek-v4.1-flash", baseUrl: "http://127.0.0.1:\(server.port)/v1",
                                              api: .openAICompletions, reasoning: true)
        var reads = 0
        let spec = ToolSpec(name: "look", description: "Read the fixture.", schema: ["type": "object", "properties": [:] as [String: Any]])
        let loop = PiLoop(provider: .custom, model: model, sessionID: "screen-speed", tools: [spec], approvalStorage: isolated.storage) { _ in
            reads += 1
            return .init(text: "fixture", jpeg: nil, isError: reads == 2, screen: "fixture-tree", readApp: "fixture.app")
        }
        let first = await loop.run("Read", instructions: "Test", maxTurns: 5) { _ in }
        XCTAssertEqual(first, .done)
        isolated.defaults.set(false, forKey: ScreenDecisionSpeed.key)
        let second = await loop.run("Read again", instructions: "Test", maxTurns: 3) { _ in }
        XCTAssertEqual(second, .done)
        let sent = server.requests
        XCTAssertEqual(sent.count, 5)
        guard sent.count == 5 else { return }
        let thinking = sent.map { ($0["thinking"] as? [String: String])?["type"] }
        XCTAssertEqual(thinking, [nil, "disabled", nil, nil, nil])
        XCTAssertEqual(reads, 3)
        XCTAssertTrue(sent.allSatisfy { $0["model"] as? String == model.id })
    }
}
