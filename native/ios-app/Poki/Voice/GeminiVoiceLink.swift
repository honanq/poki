import Foundation

enum GeminiLiveThinkingLevel: String, Equatable, Sendable {
    case minimal = "MINIMAL"
    case low = "LOW"
    case medium = "MEDIUM"
    case high = "HIGH"
}

enum GeminiVoiceFailure: LocalizedError, Equatable {
    case invalidEndpoint
    case unauthorized
    case rateLimited
    case policyRejected(String)
    case serviceError(Int, String)
    case rejected(Int, String)
    case connection

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            AppLocalization.text(LocalizedStringResource("Poki could not connect to Gemini Live."))
        case .unauthorized:
            AppLocalization.text(LocalizedStringResource("Check your Gemini key in Settings › Models. Gemini rejected it."))
        case .rateLimited:
            AppLocalization.text(LocalizedStringResource("Gemini Live reached its quota or rate limit (429). Link billing in Google AI Studio or claim your Google AI Pro or Ultra monthly API credits, then try again."))
        case .policyRejected:
            AppLocalization.text(LocalizedStringResource("Gemini Live rejected this session (1008). Check your Gemini key, model access, or Google AI Studio billing (Pro and Ultra include monthly API credits)."))
        case .serviceError(let code, _):
            AppLocalization.text(LocalizedStringResource("Gemini Live ran into a temporary server error (\(String(code))). Try again in a moment, or check Google AI Studio billing and Pro or Ultra monthly credits if this keeps happening."))
        case .rejected(let code, let detail):
            code > 0
                ? AppLocalization.text(LocalizedStringResource("Gemini answered \(String(code)): \(detail)"))
                : AppLocalization.text(LocalizedStringResource("Gemini answered: \(detail)"))
        case .connection:
            AppLocalization.text(LocalizedStringResource("Poki could not connect to Gemini Live."))
        }
    }

    static func redact(_ text: String, secret: String? = nil) -> String {
        var result = text
        if let secret, secret.count >= 6 {
            result = result.replacingOccurrences(of: secret, with: "the API key")
        }
        result = result.replacingOccurrences(
            of: #"(?i)([?&]key=)[^&\s"'<>]+"#,
            with: "$1[redacted]",
            options: .regularExpression
        )
        return VoiceDirect.scrubSecrets(result)
    }
}

@MainActor
final class GeminiVoiceAdapter: VoiceSocketAdapter {
    nonisolated static let defaultModel = "gemini-4-live"
    nonisolated static let fallbackModel = "gemini-3.8-live"
    nonisolated static let endpoint = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    private static let strippedSchemaKeys: Set<String> = [
        "$schema", "$defs", "definitions", "$id", "$ref", "$comment",
    ]

    private enum ToolTurnIsolation: Equatable {
        case none
        /// A blocking tool call closed the model turn early; drop late pre-tool chunks until toolResponse.
        case blockingDropUntilToolResponse
        /// A NON_BLOCKING toolResponse arrived while the pre-tool turn was still open; drop trailing
        /// pre-tool audio/transcript until that pre-tool turn closes.
        case awaitingPreToolTurnClose
        /// Our INTERRUPT toolResponse triggered a synthetic pre-tool interrupt; ignore one trailing
        /// empty turnComplete without swallowing the real post-tool reply.
        case awaitingInterruptedPreToolTurnComplete
    }

    private struct TurnState {
        var userSpeaking = false
        var interruptedTurn = false
        var userTranscript = ""
        var activeResponseID: String?
        var nextResponseSequence = 0
        var outputTranscript = ""
        var dropModelAudio = false
        var callNamesByID: [String: String] = [:]
        var callBehaviorsByID: [String: String] = [:]
        var pendingBlockingCallIDs: Set<String> = []
        var emittedCallIDs: Set<String> = []
        var cancelledCallIDs: Set<String> = []
        var nextCallSequence = 0
        var pendingContextPrompt = false
        var pendingPCMInput = false
        var awaitingToolReply = false
        var hasOpenModelTurn = false
        var toolIsolation: ToolTurnIsolation = .none
        var playedAudioInClosedTurn = false
        var playedAudioInCurrentTurn = false
        /// Gemini said the person stopped talking; their words may still be arriving.
        var speechEnded = false
        /// Gemini reports voice activity itself, so transcription no longer has to stand in for it.
        var reportsVoiceActivity = false
        /// Between Gemini's ACTIVITY_START and ACTIVITY_END, whatever Poki was doing.
        var voiceActive = false
    }

    private(set) var model: String
    private(set) var instructions: String
    private(set) var tools: [[String: Any]]
    private(set) var voice: LiveVoiceOption
    let thinkingLevel: GeminiLiveThinkingLevel
    private let endpointOverride: URL?
    private var state = TurnState()
    /// The newest handle Gemini gave for picking this talk up on a new connection (about every ten
    /// minutes Gemini ends the connection, not the talk).
    private var resumeHandle: String?
    private var resuming = false

    var canResume: Bool { resumeHandle != nil }

    init(model: String = GeminiVoiceAdapter.defaultModel,
         instructions: String,
         tools: [[String: Any]],
         voice: LiveVoiceOption = LiveVoiceRoute.gemini.defaultVoice,
         thinkingLevel: GeminiLiveThinkingLevel = .minimal,
         endpointURL: URL? = nil) {
        self.model = model
        self.instructions = instructions
        self.tools = tools
        self.voice = VoiceCatalog.resolve(voice.rawValue, for: .gemini)
        self.thinkingLevel = thinkingLevel
        self.endpointOverride = endpointURL
    }

    func configure(model: String, voice: LiveVoiceOption, instructions: String, tools: [[String: Any]]) {
        self.model = model
        self.voice = VoiceCatalog.resolve(voice.rawValue, for: .gemini)
        self.instructions = instructions
        self.tools = tools
    }

    /// The key goes in a header, as Google's SDK sends it, so no URL in an error or a log carries it.
    func makeRequest(secret: String) throws -> URLRequest {
        let url: URL
        if let endpointOverride {
            url = endpointOverride
        } else if let resolved = URL(string: Self.liveURL) {
            url = resolved
        } else {
            throw GeminiVoiceFailure.invalidEndpoint
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(secret, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    private static var liveURL: String {
        #if DEBUG && targetEnvironment(simulator)
        // Simulator runs only: `-pokiGeminiLiveURL ws://127.0.0.1:<port>` talks to a local stand-in for Gemini Live.
        if let local = UserDefaults.standard.string(forKey: "pokiGeminiLiveURL") { return local }
        #endif
        return endpoint
    }

    private func resolvedToolBehavior(forName name: String) -> String {
        if thinkingLevel != .minimal { return "NON_BLOCKING" }
        if let tool = tools.first(where: { ($0["name"] as? String) == name }),
           let declared = (tool["behavior"] as? String)?.uppercased(),
           declared == "BLOCKING" || declared == "NON_BLOCKING" {
            return declared
        }
        return "BLOCKING"
    }

    func setupPayload() -> [String: Any] {
        let modelPath = model.hasPrefix("models/") ? model : "models/\(model)"
        let resolvedVoice = VoiceCatalog.resolve(voice.rawValue, for: .gemini)
        let declarations: [[String: Any]] = tools.compactMap { tool in
            guard let name = tool["name"] as? String,
                  let description = tool["description"] as? String else { return nil }
            var declaration: [String: Any] = [
                "name": name,
                "description": description,
                "behavior": resolvedToolBehavior(forName: name),
            ]
            if let parameters = tool["parameters"] as? [String: Any] {
                declaration["parametersJsonSchema"] = Self.stripSchemaMeta(parameters)
            }
            return declaration
        }
        var generationConfig: [String: Any] = [
            "responseModalities": ["AUDIO"],
            "speechConfig": [
                "voiceConfig": [
                    "prebuiltVoiceConfig": [
                        "voiceName": resolvedVoice.apiName,
                    ],
                ],
            ],
        ]
        if thinkingLevel != .minimal {
            generationConfig["thinkingConfig"] = ["thinkingLevel": thinkingLevel.rawValue]
        }
        var setup: [String: Any] = [
            "model": modelPath,
            "generationConfig": generationConfig,
            "systemInstruction": ["parts": [["text": instructions]]],
            "inputAudioTranscription": [String: Any](),
            "outputAudioTranscription": [String: Any](),
            "realtimeInputConfig": [
                "automaticActivityDetection": [
                    "disabled": false,
                    "startOfSpeechSensitivity": "START_SENSITIVITY_LOW",
                    "endOfSpeechSensitivity": "END_SENSITIVITY_LOW",
                    "prefixPaddingMs": 300,
                    "silenceDurationMs": 500,
                ],
            ],
        ]
        // Without it a talk ends after 15 minutes.
        let slidingWindow: [String: Any] = ["slidingWindow": [String: Any]()]
        setup["contextWindowCompression"] = slidingWindow
        var resumption: [String: Any] = [:]
        if resuming, let resumeHandle { resumption["handle"] = resumeHandle }
        setup["sessionResumption"] = resumption
        if !declarations.isEmpty {
            setup["tools"] = [["functionDeclarations": declarations]]
        }
        return ["setup": setup]
    }

    func handshake(send: (String) async throws -> Void,
                   receive: () async throws -> [String: Any]) async throws {
        let payload = try JSONSerialization.data(withJSONObject: setupPayload())
        try await send(String(decoding: payload, as: UTF8.self))
        while true {
            let message = try await receive()
            if message["setupComplete"] != nil {
                return
            }
            noteResumption(message)
            if let error = message["error"] as? [String: Any] {
                let code = error["code"] as? Int ?? 0
                let rawReason = error["message"] as? String ?? "setup rejected"
                throw Self.classifyFailure(httpStatus: code, closeCode: 0, reason: rawReason, fallbackError: nil, secret: nil)
            }
        }
    }

    /// The next handshake picks the talk up from the last handle instead of starting a new one.
    func prepareToResume() { resuming = resumeHandle != nil }

    /// The talk goes on over a new connection. An answer cut off by the change is over; the person's
    /// turn, if they were mid sentence, is heard again from the new connection's audio.
    func resumed(controls: VoiceSocketControls) {
        resuming = false
        flushOutputTranscript(controls: controls)
        state.dropModelAudio = false
        state.interruptedTurn = false
        state.awaitingToolReply = false
        state.hasOpenModelTurn = false
        state.toolIsolation = .none
        state.pendingBlockingCallIDs.removeAll()
        state.playedAudioInClosedTurn = false
        state.playedAudioInCurrentTurn = false
        if let activeID = state.activeResponseID {
            state.activeResponseID = nil
            controls.emitEvent(["type": "response.done", "response": ["id": activeID]])
        }
    }

    private func noteResumption(_ message: [String: Any]) {
        guard let update = message["sessionResumptionUpdate"] as? [String: Any] else { return }
        if update["resumable"] as? Bool == true, let handle = update["newHandle"] as? String, !handle.isEmpty {
            resumeHandle = handle
        }
    }

    func encodeMicrophonePCM(_ pcm16LE: Data) -> [String: Any]? {
        [
            "realtimeInput": [
                "audio": [
                    "data": pcm16LE.base64EncodedString(),
                    "mimeType": "audio/pcm;rate=16000",
                ],
            ],
        ]
    }

    func translateClientEvent(_ event: [String: Any], controls: VoiceSocketControls) -> [[String: Any]] {
        guard let type = event["type"] as? String else { return [] }
        switch type {
        case "output_audio_buffer.clear":
            state.playedAudioInClosedTurn = false
            state.playedAudioInCurrentTurn = false
            controls.clearPlayback()
            return []

        case "response.cancel":
            state.dropModelAudio = true
            state.outputTranscript = ""
            state.awaitingToolReply = false
            state.hasOpenModelTurn = false
            state.toolIsolation = .none
            state.pendingBlockingCallIDs.removeAll()
            state.playedAudioInCurrentTurn = false
            if let activeID = state.activeResponseID {
                state.activeResponseID = nil
                controls.emitEvent(["type": "response.done", "response": ["id": activeID]])
            }
            return []

        case "conversation.item.create":
            guard let item = event["item"] as? [String: Any],
                  let itemType = item["type"] as? String else { return [] }
            if itemType == "function_call_output" {
                let callID = item["call_id"] as? String ?? ""
                let output = item["output"] as? String ?? ""
                let name = state.callNamesByID[callID] ?? VoiceDirect.delegatePhoneTask
                let behavior = state.callBehaviorsByID[callID] ?? resolvedToolBehavior(forName: name)
                let explicitScheduling = (item["scheduling"] as? String)?.uppercased()
                let isSilent = item["silent"] as? Bool == true || explicitScheduling == "SILENT"
                state.pendingBlockingCallIDs.remove(callID)
                if state.toolIsolation == .blockingDropUntilToolResponse, state.pendingBlockingCallIDs.isEmpty {
                    state.toolIsolation = .none
                }
                if state.cancelledCallIDs.contains(callID) {
                    if isSilent { return [] }
                    state.pendingContextPrompt = true
                    return [[
                        "clientContent": [
                            "turns": [["role": "user", "parts": [["text": "[Tool \(name) finished: \(output)]"]]]],
                            "turnComplete": false,
                        ],
                    ]]
                }
                let resolvedScheduling: String?
                if thinkingLevel == .minimal && behavior == "NON_BLOCKING" {
                    if let explicitScheduling, ["INTERRUPT", "WHEN_IDLE", "SILENT"].contains(explicitScheduling) {
                        resolvedScheduling = explicitScheduling
                    } else if isSilent {
                        resolvedScheduling = "SILENT"
                    } else if state.userSpeaking || state.voiceActive {
                        resolvedScheduling = "WHEN_IDLE"
                    } else {
                        resolvedScheduling = "INTERRUPT"
                    }
                } else {
                    resolvedScheduling = nil
                }

                let expectsReply = resolvedScheduling != "SILENT" && !isSilent
                state.pendingContextPrompt = false
                if expectsReply, state.hasOpenModelTurn {
                    state.outputTranscript = ""
                    if let openID = state.activeResponseID {
                        state.activeResponseID = nil
                        state.playedAudioInCurrentTurn = false
                        controls.emitEvent(["type": "response.done", "response": ["id": openID]])
                    }
                    state.hasOpenModelTurn = false
                    state.toolIsolation = .awaitingPreToolTurnClose
                }
                if resolvedScheduling == "INTERRUPT" {
                    controls.clearPlayback()
                    state.playedAudioInClosedTurn = false
                    state.playedAudioInCurrentTurn = false
                }
                if expectsReply {
                    state.dropModelAudio = false
                    state.awaitingToolReply = true
                }
                var responseItem: [String: Any] = [
                    "id": callID,
                    "name": name,
                    "response": ["result": output],
                ]
                if let resolvedScheduling {
                    responseItem["scheduling"] = resolvedScheduling
                }
                return [[
                    "toolResponse": [
                        "functionResponses": [responseItem],
                    ],
                ]]
            }
            if itemType == "message", let content = item["content"] as? [[String: Any]] {
                // Gemini Live uses the dual-layer architecture and never pushes screenshots into realtimeInput.video.
                if content.contains(where: { $0["type"] as? String == "input_image" }) {
                    return []
                }
                let audioFrames: [[String: Any]] = content.compactMap { part in
                    guard part["type"] as? String == "input_audio",
                          let encoded = part["audio"] as? String else { return nil }
                    return [
                        "realtimeInput": [
                            "audio": [
                                "data": encoded,
                                "mimeType": "audio/pcm;rate=24000",
                            ],
                        ],
                    ]
                }
                if !audioFrames.isEmpty {
                    state.pendingPCMInput = true
                    return audioFrames
                }
                let text = content.compactMap { part -> String? in
                    guard part["type"] as? String == "input_text" else { return nil }
                    return part["text"] as? String
                }.joined(separator: "\n")
                guard !text.isEmpty else { return [] }
                let silent = (item["silent"] as? Bool) == true
                if !silent {
                    state.pendingContextPrompt = true
                }
                return [[
                    "clientContent": [
                        "turns": [["role": "user", "parts": [["text": "[System note from Poki: \(text)]"]]]],
                        "turnComplete": false,
                    ],
                ]]
            }
            return []

        case "response.create":
            state.dropModelAudio = false
            if state.pendingPCMInput {
                state.pendingPCMInput = false
                return [["realtimeInput": ["audioStreamEnd": true]]]
            }
            if state.pendingContextPrompt {
                state.pendingContextPrompt = false
                return [["clientContent": ["turnComplete": true]]]
            }
            return []

        default:
            return []
        }
    }

    func translateServerMessage(_ message: [String: Any], controls: VoiceSocketControls) {
        noteResumption(message)
        // Gemini is about to end this connection (about every ten minutes): move the talk to a
        // new one while this one still works.
        if message["goAway"] != nil, canResume { controls.reconnect() }

        if let activity = message["voiceActivity"] as? [String: Any], let type = activity["type"] as? String {
            handleVoiceActivity(type, controls: controls)
        }

        if let cancel = message["toolCallCancellation"] as? [String: Any],
           let ids = cancel["ids"] as? [String] {
            state.cancelledCallIDs.formUnion(ids)
            state.pendingBlockingCallIDs.subtract(ids)
            if state.toolIsolation == .blockingDropUntilToolResponse, state.pendingBlockingCallIDs.isEmpty {
                state.toolIsolation = .none
            }
        }

        if let content = message["serverContent"] as? [String: Any] {
            handleServerContent(content, usage: message["usageMetadata"] as? [String: Any], controls: controls)
        }

        if let toolCall = message["toolCall"] as? [String: Any],
           let calls = toolCall["functionCalls"] as? [[String: Any]], !calls.isEmpty {
            handleFunctionCalls(calls, controls: controls)
        }

        if let error = message["error"] as? [String: Any] {
            let code = error["code"] as? Int ?? 0
            let rawMessage = error["message"] as? String ?? "Gemini Live error"
            let mapped = Self.classifyFailure(httpStatus: code, closeCode: 0, reason: rawMessage, fallbackError: nil, secret: nil)
            controls.emitEvent(["type": "error", "error": ["message": mapped.localizedDescription]])
        }
    }

    func mapConnectionError(_ error: Error, httpStatus: Int, closeCode: Int, closeReason: String, secret: String?) -> Error {
        if let known = error as? GeminiVoiceFailure { return known }
        return Self.classifyFailure(
            httpStatus: httpStatus,
            closeCode: closeCode,
            reason: closeReason,
            fallbackError: error,
            secret: secret
        )
    }

    static func classifyFailure(
        httpStatus: Int,
        closeCode: Int,
        reason: String,
        fallbackError: Error?,
        secret: String?
    ) -> Error {
        let redacted = GeminiVoiceFailure.redact(reason, secret: secret)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = redacted.lowercased()

        let quotaKeywords = ["quota", "rate limit", "rate_limit", "resource_exhausted", "too many requests", "tpm"]
        let authKeywords = ["api key not valid", "api_key_invalid", "invalid api key", "unauthenticated", "invalid_api_key"]

        if httpStatus == 429 || quotaKeywords.contains(where: lower.contains) {
            return GeminiVoiceFailure.rateLimited
        }
        if httpStatus == 401 || httpStatus == 403 || closeCode == 1007 || authKeywords.contains(where: lower.contains) {
            return GeminiVoiceFailure.unauthorized
        }
        if closeCode == 1008 {
            return GeminiVoiceFailure.policyRejected(redacted)
        }
        if closeCode == 1011 || (500..<600).contains(httpStatus) {
            let code = closeCode == 1011 ? 1011 : httpStatus
            return GeminiVoiceFailure.serviceError(code, redacted)
        }
        if !redacted.isEmpty {
            return GeminiVoiceFailure.rejected(closeCode > 0 ? closeCode : httpStatus, redacted)
        }
        if httpStatus >= 400 {
            let fallbackText = fallbackError.map { GeminiVoiceFailure.redact($0.localizedDescription, secret: secret) } ?? ""
            return GeminiVoiceFailure.rejected(httpStatus, fallbackText)
        }
        if let fallbackError, fallbackError is URLError {
            return fallbackError
        }
        return GeminiVoiceFailure.connection
    }

    /// Gemini's own word on when the person starts and stops talking. A start over Poki's answer is left
    /// to `interrupted`, which says Gemini really stopped for it.
    private func handleVoiceActivity(_ type: String, controls: VoiceSocketControls) {
        state.reportsVoiceActivity = true
        switch type {
        case "ACTIVITY_START":
            state.voiceActive = true
            state.speechEnded = false
            if state.activeResponseID == nil && state.playedAudioInClosedTurn {
                controls.clearPlayback()
                state.playedAudioInClosedTurn = false
            }
            guard !state.userSpeaking, state.activeResponseID == nil else { return }
            state.userSpeaking = true
            state.dropModelAudio = false
            controls.emitEvent(["type": "input_audio_buffer.speech_started"])
        case "ACTIVITY_END":
            state.voiceActive = false
            guard state.userSpeaking, state.activeResponseID == nil else { return }
            state.userSpeaking = false
            state.speechEnded = true
            controls.emitEvent(["type": "input_audio_buffer.speech_stopped"])
            controls.emitEvent(["type": "conversation.item.added", "item": ["role": "user"]])
        default:
            break
        }
    }

    private func handleServerContent(_ content: [String: Any], usage: [String: Any]?, controls: VoiceSocketControls) {
        var suppressCurrentMessageOutput = false
        if content["interrupted"] as? Bool == true {
            suppressCurrentMessageOutput = true
            let isPreToolInterrupt = state.toolIsolation == .awaitingPreToolTurnClose
                && !state.voiceActive
                && content["inputTranscription"] == nil
            if isPreToolInterrupt {
                state.toolIsolation = .awaitingInterruptedPreToolTurnComplete
                state.hasOpenModelTurn = false
                state.outputTranscript = ""
                state.playedAudioInClosedTurn = false
                state.playedAudioInCurrentTurn = false
                controls.clearPlayback()
            } else {
                state.interruptedTurn = true
                state.awaitingToolReply = false
                state.hasOpenModelTurn = false
                state.toolIsolation = .none
                state.pendingBlockingCallIDs.removeAll()
                state.playedAudioInClosedTurn = false
                state.playedAudioInCurrentTurn = false
                flushOutputTranscript(controls: controls)
                // VoiceModel marks the talk interrupted only when speech_started arrives while phase is .speaking,
                // before output_audio_buffer.cleared moves the phase out of .speaking.
                controls.emitEvent(["type": "input_audio_buffer.speech_started"])
                controls.clearPlayback()
                state.userSpeaking = true
                state.dropModelAudio = false
                if let activeID = state.activeResponseID {
                    state.activeResponseID = nil
                    controls.emitEvent(["type": "response.done", "response": ["id": activeID]])
                }
            }
        }

        // Until Gemini has reported voice activity in this talk, the first transcription chunk stands in
        // for the start of speech.
        if let inputTrans = content["inputTranscription"] as? [String: Any],
           let chunk = inputTrans["text"] as? String, !chunk.isEmpty {
            if !state.reportsVoiceActivity, !state.userSpeaking, state.activeResponseID == nil {
                state.userSpeaking = true
                state.dropModelAudio = false
                controls.emitEvent(["type": "input_audio_buffer.speech_started"])
            }
            state.userTranscript += chunk
        }

        let parts = (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        var audioChunks: [Data] = []
        var inlineCalls: [[String: Any]] = []
        for part in parts {
            if part["thought"] as? Bool == true { continue }
            if let inline = part["inlineData"] as? [String: Any],
               let mime = inline["mimeType"] as? String, mime.hasPrefix("audio/pcm"),
               let encoded = inline["data"] as? String,
               let pcm = Data(base64Encoded: encoded), !pcm.isEmpty {
                audioChunks.append(pcm)
            }
            if let call = part["functionCall"] as? [String: Any] {
                inlineCalls.append(call)
            }
        }

        let generationComplete = content["generationComplete"] as? Bool == true
        let turnComplete = content["turnComplete"] as? Bool == true
        let outputChunk = (content["outputTranscription"] as? [String: Any])?["text"] as? String ?? ""
        let trailingInterruptedTail = state.interruptedTurn && audioChunks.isEmpty
        let suppressingTurnOutput = suppressCurrentMessageOutput
            || trailingInterruptedTail
            || state.toolIsolation == .blockingDropUntilToolResponse
            || state.toolIsolation == .awaitingPreToolTurnClose
        if (!audioChunks.isEmpty || !outputChunk.isEmpty), !state.dropModelAudio, !suppressingTurnOutput {
            if state.activeResponseID == nil && state.playedAudioInClosedTurn {
                controls.clearPlayback()
                state.playedAudioInClosedTurn = false
            }
            if state.toolIsolation == .awaitingInterruptedPreToolTurnComplete {
                state.toolIsolation = .none
            }
            state.interruptedTurn = false
            state.awaitingToolReply = false
            state.hasOpenModelTurn = true
            finishUserSpeechIfNeeded(controls: controls)
            ensureActiveResponse(controls: controls)
            for pcm in audioChunks {
                state.playedAudioInCurrentTurn = true
                controls.playPCM16LE(pcm)
            }
            if !outputChunk.isEmpty {
                state.outputTranscript += outputChunk
            }
        }

        if !inlineCalls.isEmpty {
            handleFunctionCalls(inlineCalls, controls: controls)
        }
        switch state.toolIsolation {
        case .awaitingPreToolTurnClose:
            if turnComplete {
                state.toolIsolation = .none
                state.hasOpenModelTurn = false
                state.outputTranscript = ""
                state.interruptedTurn = false
                state.dropModelAudio = false
                state.playedAudioInCurrentTurn = false
                if state.voiceActive, !state.userSpeaking {
                    state.userSpeaking = true
                    controls.emitEvent(["type": "input_audio_buffer.speech_started"])
                }
            }
            return
        case .blockingDropUntilToolResponse:
            if turnComplete {
                state.toolIsolation = .none
                state.hasOpenModelTurn = false
                state.outputTranscript = ""
                state.interruptedTurn = false
                state.playedAudioInCurrentTurn = false
            }
            return
        case .awaitingInterruptedPreToolTurnComplete:
            if turnComplete, state.activeResponseID == nil,
               suppressCurrentMessageOutput || (audioChunks.isEmpty && outputChunk.isEmpty) {
                state.toolIsolation = .none
                state.hasOpenModelTurn = false
                state.interruptedTurn = false
                return
            }
        case .none:
            break
        }

        // An interrupted turn ends interrupted, then turnComplete, while the person is still talking: their
        // speech ends when the next answer starts.
        var userTurnWithoutAnswer = false
        if generationComplete || turnComplete, !state.interruptedTurn {
            userTurnWithoutAnswer = finishUserSpeechIfNeeded(controls: controls) && state.activeResponseID == nil
            if !state.dropModelAudio {
                flushOutputTranscript(controls: controls)
            } else {
                state.outputTranscript = ""
            }
        }

        // In explicit non-MINIMAL thinking modes, require interactionStatus == "IDLE" to close a turn.
        // In default MINIMAL mode, keep waiting only while interactionStatus == "IN_PROGRESS".
        let interactionStatus = content["interactionStatus"] as? String
        let stillWorking = thinkingLevel != .minimal
            ? interactionStatus != "IDLE"
            : interactionStatus == "IN_PROGRESS"
        if turnComplete, stillWorking {
            state.interruptedTurn = false
        } else if turnComplete {
            state.interruptedTurn = false
            state.dropModelAudio = false
            state.outputTranscript = ""
            state.hasOpenModelTurn = false
            state.toolIsolation = .none
            if state.playedAudioInCurrentTurn {
                state.playedAudioInClosedTurn = true
            }
            state.playedAudioInCurrentTurn = false
            let toolTurnWithoutAnswer = state.awaitingToolReply && state.activeResponseID == nil
            state.awaitingToolReply = false
            // The model chose not to answer (proactive audio or empty turn): close cleanly so the talk does not hang.
            if userTurnWithoutAnswer || toolTurnWithoutAnswer { ensureActiveResponse(controls: controls) }
            if let activeID = state.activeResponseID {
                state.activeResponseID = nil
                var response: [String: Any] = ["id": activeID]
                if let mappedUsage = Self.mapUsage(usage) {
                    response["usage"] = mappedUsage
                }
                controls.emitEvent(["type": "response.done", "response": response])
            }
            if toolTurnWithoutAnswer {
                controls.emitEvent([
                    "type": "error",
                    "error": ["message": "Gemini Live returned an empty response after the tool result."],
                ])
            }
            // The person began talking as the answer ended, so Gemini had nothing to interrupt.
            if state.voiceActive, !state.userSpeaking {
                state.userSpeaking = true
                controls.emitEvent(["type": "input_audio_buffer.speech_started"])
            }
        }
    }

    private func handleFunctionCalls(_ calls: [[String: Any]], controls: VoiceSocketControls) {
        let fresh = calls.filter { call in
            guard let id = call["id"] as? String, !id.isEmpty else { return true }
            return !state.emittedCallIDs.contains(id)
        }
        let entries = fresh.compactMap { call -> (call: [String: Any], name: String, behavior: String)? in
            guard let name = call["name"] as? String, !name.isEmpty else { return nil }
            return (call, name, resolvedToolBehavior(forName: name))
        }
        guard !entries.isEmpty else { return }

        state.dropModelAudio = false
        state.awaitingToolReply = false
        finishUserSpeechIfNeeded(controls: controls)

        let allNonBlocking = entries.allSatisfy { $0.behavior == "NON_BLOCKING" }
        let keepOpenPreToolResponse = allNonBlocking && state.hasOpenModelTurn && state.activeResponseID != nil
        let responseID: String
        if keepOpenPreToolResponse, let existingID = state.activeResponseID {
            responseID = existingID
        } else {
            flushOutputTranscript(controls: controls)
            responseID = ensureActiveResponse(controls: controls)
        }

        let prepared: [(callID: String, name: String, behavior: String, arguments: String)] = entries.map { entry in
            let callID: String
            if let provided = entry.call["id"] as? String, !provided.isEmpty {
                callID = provided
            } else {
                state.nextCallSequence += 1
                callID = "gemini-call-\(state.nextCallSequence)"
            }
            state.emittedCallIDs.insert(callID)
            state.callNamesByID[callID] = entry.name
            state.callBehaviorsByID[callID] = entry.behavior
            if entry.behavior != "NON_BLOCKING" {
                state.pendingBlockingCallIDs.insert(callID)
            }
            let args = entry.call["args"] as? [String: Any] ?? [:]
            let arguments = (try? JSONSerialization.data(withJSONObject: args, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            return (callID, entry.name, entry.behavior, arguments)
        }

        if !allNonBlocking {
            state.hasOpenModelTurn = false
            state.toolIsolation = .blockingDropUntilToolResponse
        } else if state.toolIsolation == .awaitingInterruptedPreToolTurnComplete {
            state.toolIsolation = .none
        }

        for item in prepared {
            controls.emitEvent([
                "type": "response.output_item.done",
                "item": [
                    "type": "function_call",
                    "call_id": item.callID,
                    "name": item.name,
                    "arguments": item.arguments,
                ],
            ])
        }

        if !keepOpenPreToolResponse, state.activeResponseID == responseID {
            state.activeResponseID = nil
            if state.playedAudioInCurrentTurn {
                state.playedAudioInClosedTurn = true
            }
            state.playedAudioInCurrentTurn = false
            controls.emitEvent(["type": "response.done", "response": ["id": responseID]])
        }
    }

    @discardableResult
    private func ensureActiveResponse(controls: VoiceSocketControls) -> String {
        if let existing = state.activeResponseID { return existing }
        state.nextResponseSequence += 1
        let id = "gemini-r\(state.nextResponseSequence)"
        state.activeResponseID = id
        controls.emitEvent(["type": "response.created", "response": ["id": id]])
        return id
    }

    /// Whether the person was speaking until now.
    @discardableResult
    private func finishUserSpeechIfNeeded(controls: VoiceSocketControls) -> Bool {
        let wasSpeaking = state.userSpeaking || state.speechEnded
        if state.userSpeaking {
            state.userSpeaking = false
            controls.emitEvent(["type": "input_audio_buffer.speech_stopped"])
            controls.emitEvent(["type": "conversation.item.added", "item": ["role": "user"]])
        }
        state.speechEnded = false
        let trimmed = state.userTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        state.userTranscript = ""
        if !trimmed.isEmpty {
            controls.emitEvent([
                "type": "conversation.item.input_audio_transcription.completed",
                "transcript": trimmed,
            ])
        }
        return wasSpeaking
    }

    private func flushOutputTranscript(controls: VoiceSocketControls) {
        let trimmed = state.outputTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        state.outputTranscript = ""
        if !trimmed.isEmpty {
            controls.emitEvent([
                "type": "response.output_audio_transcript.done",
                "transcript": trimmed,
            ])
        }
    }

    private static func stripSchemaMeta(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, child) in dict where !strippedSchemaKeys.contains(key) {
                out[key] = stripSchemaMeta(child)
            }
            return out
        }
        if let array = value as? [Any] {
            return array.map(stripSchemaMeta)
        }
        return value
    }

    private static func mapUsage(_ usage: [String: Any]?) -> [String: Any]? {
        guard let usage else { return nil }
        func tokens(in details: Any?, modality: String) -> Int {
            guard let items = details as? [[String: Any]] else { return 0 }
            return items.reduce(0) { sum, entry in
                (entry["modality"] as? String)?.uppercased() == modality
                    ? sum + (entry["tokenCount"] as? Int ?? 0)
                    : sum
            }
        }
        let promptDetails = usage["promptTokensDetails"]
        let responseDetails = usage["responseTokensDetails"]
        let textIn = tokens(in: promptDetails, modality: "TEXT")
        let audioIn = tokens(in: promptDetails, modality: "AUDIO")
        let textOut = tokens(in: responseDetails, modality: "TEXT")
        let audioOut = tokens(in: responseDetails, modality: "AUDIO")
        guard textIn + audioIn + textOut + audioOut > 0 else { return nil }
        return [
            "input_token_details": ["text_tokens": textIn, "audio_tokens": audioIn],
            "output_token_details": ["text_tokens": textOut, "audio_tokens": audioOut],
        ]
    }
}
