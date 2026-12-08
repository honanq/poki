import Foundation
import PokiCore
import XCTest
@testable import Poki

private final class LifetimeTransport: HTTPTransport, @unchecked Sendable {
    private let released: () -> Void
    init(released: @escaping () -> Void) { self.released = released }
    deinit { released() }
    func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
        XCTFail("The lifetime fixture must not request a phone operation")
        throw URLError(.cancelled)
    }
}

@MainActor
final class AppModelLifetimeTests: XCTestCase {
    func testDiscardingTheCoreReleasesItsRunnerTransport() async {
        let transportReleased = expectation(description: "the core releases its runner transport")
        weak var releasedCore: PokiCore?
        weak var releasedTransport: LifetimeTransport?
        autoreleasepool {
            let transport = LifetimeTransport { transportReleased.fulfill() }
            let core = PokiCore(config: CoreConfig(), host: AppCoreHost(), transport: transport)
            releasedCore = core
            releasedTransport = transport
        }
        XCTAssertNil(releasedCore)
        await fulfillment(of: [transportReleased], timeout: 1)
        XCTAssertNil(releasedTransport, "The runner's failure callback must not retain the runner itself")
    }

    func testReleasingTheModelReleasesItsEventPumpAndTransport() async throws {
        let storage = try IsolatedTestStorage(prefix: "app-lifetime")
        defer { try? storage.tearDown() }
        let transportReleased = expectation(description: "the model event pump releases its transport")
        weak var releasedModel: AppModel?
        weak var releasedTransport: LifetimeTransport?
        // Release the model on the main actor before its weakly captured launch tasks can run.
        autoreleasepool {
            let transport = LifetimeTransport { transportReleased.fulfill() }
            let model = AppModel(launcher: FakeLauncher(), pairer: FakePairing(), automation: FakeAutomation(),
                                 transport: transport, storage: storage.storage)
            releasedModel = model
            releasedTransport = transport
        }
        XCTAssertNil(releasedModel, "The fixture must release the actual AppModel")
        // Cancellation wakes both the app's consumer and LiveCore's producer asynchronously.
        await fulfillment(of: [transportReleased], timeout: 1)
        XCTAssertNil(releasedTransport, "An ownerless event consumer must not retain LiveCore and its transport")
    }
}
