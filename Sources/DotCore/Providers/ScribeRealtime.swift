import Foundation

/// The wire protocol of ElevenLabs' Scribe Realtime speech-to-text WebSocket
/// (`/v1/speech-to-text/realtime`).
///
/// Everything here is pure: building the URL, encoding an audio chunk and
/// parsing what the server sends. ``ScribeRealtimeSession`` owns the socket.
///
/// The protocol, from ElevenLabs' API reference:
///
/// - The client authenticates with the `xi-api-key` header and names the model,
///   the audio format and the commit strategy in the query.
/// - The server answers `session_started` first. Audio is sent after it as JSON
///   text frames, `input_audio_chunk`, carrying base64 PCM16 little-endian.
/// - `partial_transcript` carries the whole open segment and replaces the last
///   partial. `committed_transcript` closes a segment; its text is final.
public enum ScribeRealtime {
    /// The realtime model Dot streams with when the configuration names none.
    public static let defaultModel = "scribe_v2_realtime"

    /// The realtime endpoint of ElevenLabs' default region.
    public static let defaultURL = URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!

    /// The realtime endpoint that belongs to a batch base URL.
    ///
    /// The batch provider is configured with `https://…/v1` (or a URL that
    /// already ends in `speech-to-text`). The socket lives on the same host
    /// under `speech-to-text/realtime`, over `wss`, so a regional or residency
    /// host carries over to the stream.
    public static func endpoint(forBatchBaseURL base: URL) -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return defaultURL
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "wss", "ws": break
        default: return defaultURL
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/speech-to-text") {
            path += "/realtime"
        } else if !path.hasSuffix("/speech-to-text/realtime") {
            path += "/speech-to-text/realtime"
        }
        components.path = path
        components.query = nil
        return components.url ?? defaultURL
    }

    /// The socket URL for one session.
    ///
    /// - Parameters:
    ///   - endpoint: the realtime endpoint, without a query.
    ///   - model: the realtime model id; empty uses ``defaultModel``.
    ///   - language: a language hint; `nil`, empty or `auto` lets the model detect it.
    /// - Returns: the URL with the session's query.
    public static func url(endpoint: URL = defaultURL, model: String?, language: String?) -> URL {
        let trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var items = [
            URLQueryItem(name: "model_id", value: trimmedModel.isEmpty ? defaultModel : trimmedModel),
            URLQueryItem(name: "audio_format", value: "pcm_\(WAVSpec.sampleRate)"),
            // The server commits a segment at its own voice-activity pauses, so
            // committed text keeps arriving while the person speaks. The
            // default strategy, `manual`, would commit only when asked.
            URLQueryItem(name: "commit_strategy", value: "vad"),
        ]
        if let language = ElevenLabsProvider.normalizedLanguage(language) {
            items.append(URLQueryItem(name: "language_code", value: language))
        }
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = items
        return components?.url ?? endpoint
    }

    /// One `input_audio_chunk` text frame.
    ///
    /// - Parameters:
    ///   - samples: 16 kHz mono samples; empty for a bare commit.
    ///   - commit: whether the server should close the open segment after this audio.
    /// - Returns: the JSON text to send.
    public static func audioChunk(_ samples: [Int16], commit: Bool = false) -> String {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) }
        }
        // Base64 has no characters JSON must escape, so the frame is built as
        // text rather than through an encoder that would copy the payload again.
        return "{\"message_type\":\"input_audio_chunk\",\"audio_base_64\":\"\(data.base64EncodedString())\","
            + "\"commit\":\(commit),\"sample_rate\":\(WAVSpec.sampleRate)}"
    }

    /// What one server message means to Dot.
    public enum Event: Equatable, Sendable {
        /// The session is ready for audio.
        case sessionStarted
        /// The whole open segment, so far.
        case partial(String)
        /// A closed segment. Its text never changes.
        case committed(String)
        /// A non-fatal notice from the server.
        case warning(String)
        /// An error message: the session is over.
        case failure(type: String, message: String)
        /// Anything Dot does not act on.
        case ignored
    }

    /// The message types the server uses for errors.
    ///
    /// Any message type ending in `error` is treated as one too, so an error
    /// type added later still ends the session instead of being ignored.
    static let errorTypes: Set<String> = [
        "error", "auth_error", "quota_exceeded", "commit_throttled", "unaccepted_terms",
        "rate_limited", "queue_overflow", "resource_exhausted", "session_time_limit_exceeded",
        "input_error", "invalid_request", "chunk_size_exceeded", "insufficient_audio_activity",
        "transcriber_error",
    ]

    /// Parses one text frame from the server.
    public static func parse(_ text: String) -> Event {
        guard let data = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["message_type"] as? String
        else { return .ignored }
        let body = object["text"] as? String ?? ""
        switch type {
        case "session_started":
            return .sessionStarted
        case "partial_transcript":
            return .partial(body)
        case "committed_transcript":
            return .committed(body)
        // `committed_transcript_with_timestamps` is only sent when the session
        // asks for timestamps, which Dot does not. When it is sent it repeats a
        // segment `committed_transcript` already carried, so counting it would
        // put the segment in twice.
        case "warning":
            return .warning(object["warning"] as? String ?? object["error"] as? String ?? "")
        default:
            if errorTypes.contains(type) || type.hasSuffix("error") {
                let message = object["error"] as? String ?? object["message"] as? String ?? ""
                return .failure(type: type, message: ProviderErrorText.sanitized(message) ?? "")
            }
            return .ignored
        }
    }
}

/// The text of one stream: the committed segments and the open partial.
public struct ScribeRealtimeTranscript: Equatable, Sendable {
    /// The final segments, in order.
    public private(set) var committed: [String] = []
    /// The open segment as the server last heard it.
    public private(set) var partial = ""

    public init() {}

    /// The text to show: every final segment, then the open one.
    public var text: String {
        TranscriptLedger.join(committed + [partial])
    }

    /// Folds one server event into the transcript.
    ///
    /// - Returns: whether ``text`` changed.
    @discardableResult
    public mutating func apply(_ event: ScribeRealtime.Event) -> Bool {
        let before = text
        switch event {
        case .partial(let body):
            partial = body.trimmingCharacters(in: .whitespacesAndNewlines)
        case .committed(let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { committed.append(trimmed) }
            // The commit closes the segment the partial was showing.
            partial = ""
        case .sessionStarted, .warning, .failure, .ignored:
            return false
        }
        return text != before
    }
}
