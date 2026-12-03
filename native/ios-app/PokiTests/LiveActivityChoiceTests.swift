import Foundation
import XCTest
@testable import Poki

@MainActor
final class LiveActivityChoiceTests: XCTestCase {
    func testOldQuestionDecodesAsChatOnly() throws {
        let json = Data(#"{"id":"q","text":"Where?","since":0}"#.utf8)
        let old = try JSONDecoder().decode(PokiState.Question.self, from: json)
        XCTAssertNil(old.choiceToken)
        XCTAssertNil(old.choices)
        var state = PokiState(phase: .question, headline: "", thumbnailVersion: 0)
        state.question = old
        XCTAssertEqual(state.face.bottom, .answer)
        XCTAssertEqual(state.face.link, ActivityLink.chat)
    }

    func testButtonsKeepOrderAndNeverReplaceApprovalOrSurviveStaleness() {
        var state = PokiState(phase: .question, headline: "", thumbnailVersion: 0)
        for labels in [["Train", "Bus"], ["Train", "Bus", "Bike"]] {
            state.question = .init(id: "q", text: "How?", since: .now, choiceToken: "live", choices: labels)
            XCTAssertEqual(state.face.bottom, .choices(token: "live", labels: labels))
            XCTAssertEqual(state.face(stale: true).bottom, .none)
        }
        state.phase = .approval
        state.approval = .init(id: "p", app: "Notes", summary: "Delete", reason: "deleting", expires: .now)
        XCTAssertEqual(state.face.bottom, .approval(id: "p"))
    }

    func testPartialOrAmbiguousPayloadFallsBackWithoutReindexing() {
        var state = PokiState(phase: .question, headline: "", thumbnailVersion: 0)
        let invalid: [(String?, [String]?)] = [
            (nil, ["A", "B"]), ("  ", ["A", "B"]), ("live", nil), ("live", ["A"]),
            ("live", ["A", "B", "C", "D"]), ("live", ["A", " ", "C"]), ("live", ["A", " A "])
        ]
        for (token, labels) in invalid {
            state.question = .init(id: "q", text: "Where?", since: .now, choiceToken: token, choices: labels)
            XCTAssertEqual(state.face.bottom, .answer)
        }
    }
}
