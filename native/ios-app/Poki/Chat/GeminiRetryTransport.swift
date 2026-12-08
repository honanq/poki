import Foundation
import PiSwiftAI

private func forwardGeminiError(prefix: Data, overflow: Data,
             iterator: sending AsyncThrowingStream<Data, Error>.Iterator) -> AsyncThrowingStream<Data, Error> {
    let pair = AsyncThrowingStream<Data, Error>.makeStream()
    pair.continuation.yield(prefix)
    pair.continuation.yield(overflow)
    let task = Task { [iterator] in
        var tail = iterator
        do {
            while let chunk = try await tail.next() { pair.continuation.yield(chunk) }
            pair.continuation.finish()
        } catch { pair.continuation.finish(throwing: error) }
    }
    pair.continuation.onTermination = { @Sendable _ in task.cancel() }
    return pair.stream
}

struct GeminiRetryTransport: ProviderHTTPClient {
    let underlying: any ProviderHTTPClient
    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        let response = try await underlying.send(request)
        guard response.statusCode == 429 else { return response }
        var data = Data()
        var iterator = response.body.makeAsyncIterator()
        while let chunk = try await iterator.next() {
            guard data.count <= 65_536, chunk.count <= 65_536 - data.count else {
                return ProviderHTTPResponse(statusCode: response.statusCode, headers: geminiRetryHeaders(response.headers),
                    body: forwardGeminiError(prefix: data, overflow: chunk, iterator: iterator))
            }
            data.append(chunk)
        }
        let headers = geminiRetryHeaders(response.headers, bodyDelay: geminiRetryDelay(data))
        return ProviderHTTPResponse(statusCode: response.statusCode, headers: headers, body: data)
    }
}

private func geminiRetryHeaders(_ original: [String: String], bodyDelay: Double? = nil) -> [String: String] {
    let headerDelays = original.compactMap { key, value -> Double? in
        switch key.lowercased() {
        case "retry-after-ms": return Double(value)
        case "retry-after":
            if let seconds = Double(value) { return seconds * 1000 }
            // Match the pinned provider adapter's accepted HTTP-date wire formats.
            for format in ["EEE',' dd MMM yyyy HH':'mm':'ss z",
                           "EEEE',' dd-MMM-yy HH':'mm':'ss z",
                           "EEE MMM d HH':'mm':'ss yyyy"] {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = format
                if let date = formatter.date(from: value) {
                    return max(0, date.timeIntervalSinceNow * 1000)
                }
            }
            return nil
        default: return nil
        }
    }.filter { $0.isFinite && $0 >= 0 }
    var headers = original.filter { !["retry-after-ms", "retry-after", "x-should-retry"].contains($0.key.lowercased()) }
    let delays = headerDelays + (bodyDelay.map { [ceil($0 * 1000)] } ?? [])
    if let delay = delays.max() { headers["retry-after-ms"] = String(delay) }
    else { headers["x-should-retry"] = "false" }
    return headers
}

private func geminiRetryDelay(_ data: Data) -> Double? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let error = root["error"] as? [String: Any],
          error["status"] as? String == "RESOURCE_EXHAUSTED" else { return nil }
    var delays: [Double] = []
    let details = error["details"] as? [[String: Any]] ?? []
    for detail in details where detail["@type"] as? String == "type.googleapis.com/google.rpc.RetryInfo" {
        if let raw = detail["retryDelay"] as? String, raw.hasSuffix("s"),
           let seconds = Double(raw.dropLast()), seconds.isFinite, seconds >= 0 {
            delays.append(seconds)
        }
    }
    if let message = error["message"] as? String,
       let regex = try? NSRegularExpression(pattern: #"Please retry in ([0-9]+(?:\.[0-9]+)?)s\."#) {
        let text = message as NSString
        for match in regex.matches(in: message, range: NSRange(location: 0, length: text.length)) {
            if let seconds = Double(text.substring(with: match.range(at: 1))), seconds.isFinite {
                delays.append(seconds)
            }
        }
    }
    return delays.max()
}



// Use the registered Google adapter directly because PiSwift's generic stream entry
// rejects injected Google transports before reaching its adapter.
func streamGeminiWithRetry(model: Model, context: Context, options: SimpleStreamOptions) throws -> AssistantMessageEventStream {
    if getApiProvider(.googleGenerativeAI) == nil { registerBuiltInProviders() }
    guard let adapter = getApiProvider(.googleGenerativeAI) else {
        throw StreamError.noApiProvider(model.api.rawValue)
    }
    let transcript = normalizeContext(context)
    var options = options
    // Match the pinned PiSwift generic entry's context reserve before dispatch.
    let requested = options.maxTokens ?? model.maxTokens
    if model.contextWindow > 0 {
        let input = estimateContextTokens(transcript).tokens
        let margin = max(4_096, Int((Double(input) * 0.15).rounded(.up)))
        var room = model.contextWindow - input - margin
        if room < 32_768 { room = min(32_768, model.contextWindow - input - 4_096) }
        options.maxTokens = min(requested, max(1, room))
    } else {
        options.maxTokens = max(1, requested)
    }
    return adapter.streamSimple(model, transcript, options)
}
