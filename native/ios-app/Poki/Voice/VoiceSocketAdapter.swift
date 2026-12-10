// Adapter protocol for WebSocket-based voice connections (Gemini Live, etc.)
// Compatible with iOS 17.1.1 VoiceConnection protocol
import AVFoundation
import Foundation

struct VoiceSocketControls {
    var playPCM16LE: @MainActor (Data) -> Void
    var clearPlayback: @MainActor () -> Void
    var emitEvent: @MainActor ([String: Any]) -> Void
    var emitEventAfterSend: @MainActor ([String: Any]) -> Void
    var reconnect: @MainActor () -> Void

    init(
        playPCM16LE: @escaping @MainActor (Data) -> Void,
        clearPlayback: @escaping @MainActor () -> Void,
        emitEvent: @escaping @MainActor ([String: Any]) -> Void,
        emitEventAfterSend: (@MainActor ([String: Any]) -> Void)? = nil,
        reconnect: @escaping @MainActor () -> Void = {}
    ) {
        self.playPCM16LE = playPCM16LE
        self.clearPlayback = clearPlayback
        self.emitEvent = emitEvent
        self.emitEventAfterSend = emitEventAfterSend ?? { event in
            Task { @MainActor in emitEvent(event) }
        }
        self.reconnect = reconnect
    }
}

@MainActor
protocol VoiceSocketAdapter: AnyObject {
    var inputSampleRate: Double { get }
    var outputSampleRate: Double { get }
    func makeRequest(secret: String) throws -> URLRequest
    func handshake(send: (String) async throws -> Void,
                   receive: () async throws -> [String: Any]) async throws
    func encodeMicrophonePCM(_ pcm16LE: Data) -> [String: Any]?
    func translateClientEvent(_ event: [String: Any], controls: VoiceSocketControls) -> [[String: Any]]
    func translateServerMessage(_ message: [String: Any], controls: VoiceSocketControls)
    func mapConnectionError(_ error: Error, httpStatus: Int, closeCode: Int, closeReason: String, secret: String?) -> Error
    var canResume: Bool { get }
    func prepareToResume()
    func resumed(controls: VoiceSocketControls)
}

extension VoiceSocketAdapter {
    var canResume: Bool { false }
    func prepareToResume() {}
    func resumed(controls _: VoiceSocketControls) {}
    var inputSampleRate: Double { 16_000 }
    var outputSampleRate: Double { 24_000 }
}

struct VoiceSocketPlaybackQueue {
    enum Transition: Equatable {
        case started
        case stopped
        case cleared
    }

    private(set) var generation = 0
    private(set) var pendingBuffers = 0

    mutating func enqueue() -> (generation: Int, transition: Transition?) {
        let wasIdle = pendingBuffers == 0
        pendingBuffers += 1
        return (generation, wasIdle ? .started : nil)
    }

    mutating func complete(generation finished: Int) -> Transition? {
        guard finished == generation, pendingBuffers > 0 else { return nil }
        pendingBuffers -= 1
        return pendingBuffers == 0 ? .stopped : nil
    }

    mutating func clear() -> Transition {
        generation += 1
        pendingBuffers = 0
        return .cleared
    }

    mutating func invalidate() {
        generation += 1
        pendingBuffers = 0
    }
}

enum VoiceSocketFailure: LocalizedError {
    case microphone

    var errorDescription: String? {
        switch self {
        case .microphone:
            "Poki could not prepare the microphone for live voice."
        }
    }
}
