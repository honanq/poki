import XCTest
@testable import Poki

final class ArchivedContinuationTests: XCTestCase {
    private func task(_ id: String, archived: Bool = false) -> SavedSession {
        var session = SavedSession(id: id, kind: .poki, title: "Task " + id,
            started: .distantPast, updated: .now, live: false, outcome: .interrupted,
            entries: [ChatEntry(.you("Task " + id, delivered: true))], calls: [])
        session.archived = archived ? .now : nil
        return session
    }

    func testGenericContinuationFromArchivedSelectionNeverSelectsAnotherTask() {
        let sessions = [task("A", archived: true), task("B")]
        for text in ["continue", "继续", "resume", "繼續", " Continue! "] {
            guard case .clarify(let candidates) = ChatContinuation.resolve(text, current: "A", choices: nil, sessions: sessions) else {
                XCTFail("An archived selection must not silently resume B: " + text)
                continue
            }
            XCTAssertTrue(candidates.isEmpty, "Do not offer unrelated tasks for the selected archive")
        }
    }

    func testNewConversationAndExplicitSelectionKeepTheirExistingRouting() {
        let sessions = [task("A", archived: true), task("B")]
        for (text, current, choices) in [("continue", "new", nil as [String]?),
                                         ("continue", "B", nil), ("1", "A", ["B"]),
                                         ("resume Task B", "A", nil)] {
            guard case .resume(let selected) = ChatContinuation.resolve(text, current: current, choices: choices, sessions: sessions) else {
                return XCTFail("Expected explicit or new-conversation routing to B")
            }
            XCTAssertEqual(selected.id, "B")
        }
        guard case .newTask = ChatContinuation.resolve("hello", current: "A", choices: nil, sessions: sessions) else {
            return XCTFail("Ordinary messages remain new tasks")
        }
        guard case .resume(let selected) = ChatContinuation.resolve("continue", current: "A", choices: nil,
                                                                    sessions: [task("A"), task("B")]) else {
            return XCTFail("Explicitly unarchived A remains resumable")
        }
        XCTAssertEqual(selected.id, "A")
    }
    @MainActor
    func testClarificationPersistsArchiveAcrossRepeatedSendsUntilExplicitUnarchive() async throws {
        let isolated = try IsolatedTestStorage(prefix: "archived-send")
        defer { try? isolated.tearDown() }
        let folder = isolated.storage.codexHome.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = task("A", archived: true), b = task("B")
        for session in [a, b] {
            try JSONEncoder().encode(session).write(to: folder.appendingPathComponent(session.id + ".json"))
        }
        isolated.storage.defaults.set(true, forKey: SessionStore.archivedEarlierKey)
        let store = SessionStore(folder: folder, defaults: isolated.storage.defaults)
        let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing(), automation: FakeAutomation(),
                           requiresDiskImageCheck: false, storage: isolated.storage)
        let chat = ChatModel(app: app, store: store)
        chat.restore(try XCTUnwrap(store.session("A")))
        defer { chat.stop(); store.flush() }
        for _ in 0..<2 {
            chat.send("continue")
            XCTAssertEqual(chat.sessionID, "A")
            XCTAssertFalse(chat.running, "Clarification must not execute either saved task")
            store.flush()
            let persisted = try JSONDecoder().decode(SavedSession.self,
                from: Data(contentsOf: folder.appendingPathComponent("A.json")))
            XCTAssertEqual(persisted.archived, a.archived)
            XCTAssertNotNil(store.session("A")?.archived)
            XCTAssertFalse(store.listed.contains { $0.id == "A" })
        }
        XCTAssertEqual(store.session("B")?.entries, b.entries)
        store.unarchive("A")
        store.flush()
        XCTAssertNil(store.session("A")?.archived)
        guard case .resume(let selected) = ChatContinuation.resolve("continue", current: chat.sessionID,
                                                                    choices: nil, sessions: store.sessions) else {
            return XCTFail("Explicit unarchive must restore continuation eligibility")
        }
        XCTAssertEqual(selected.id, "A")
    }

}
