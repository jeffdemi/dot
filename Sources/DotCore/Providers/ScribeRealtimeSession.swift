import Foundation

/// One Scribe Realtime stream: a WebSocket that is fed a take's audio while it
/// is recorded and reports the words as the server hears them.
///
/// The session reads the take from sample zero, so the audio captured before
/// the socket was ready is sent once `session_started` arrives and nothing is
/// lost to the handshake. It sends one frame at a time; a cursor moves only by
/// what was sent, so there are no gaps and no repeats.
///
/// The stream is a preview. It never decides what is delivered: the stop still
/// transcribes the recording itself, so a stream that fails costs the card its
/// live text and nothing else.
public actor ScribeRealtimeSession {
    /// Why a stream ended on its own.
    public enum End: Equatable, Sendable {
        /// The socket could not be opened, or dropped.
        case transport(String)
        /// The server sent an error message.
        case server(type: String, message: String)
        /// `session_started` never arrived.
        case startTimedOut
        /// The take ran further ahead of the socket than ``maxBacklogSamples``.
        case backlog

        /// A short line for the log. It never contains a transcript.
        public var description: String {
            switch self {
            case .transport(let detail): "transport: \(detail)"
            case .server(let type, let message): message.isEmpty ? type : "\(type): \(message)"
            case .startTimedOut: "session_started never arrived"
            case .backlog: "the stream fell too far behind the recording"
            }
        }
    }

    /// The most audio one frame carries: 200 ms. Live frames are usually
    /// smaller; this caps the frames that catch up on audio held before
    /// `session_started`.
    public static let maxChunkSamples = WAVSpec.sampleRate / 5
    /// How far the take may run ahead of the socket before the stream gives up.
    public static let maxBacklogSamples = WAVSpec.sampleRate * 10
    /// How often the take is checked for new audio.
    static let pollInterval: Duration = .milliseconds(40)
    /// How long the handshake and `session_started` may take together.
    static let startTimeout: Duration = .seconds(10)

    private let request: URLRequest
    private let source: any AppleLiveSampleSource
    private let urlSession: URLSession
    private let onText: @Sendable (_ sequence: Int, _ text: String) -> Void
    private let onEnd: @Sendable (End) -> Void

    private var socket: URLSessionWebSocketTask?
    private var workers: [Task<Void, Never>] = []
    private var transcript = ScribeRealtimeTranscript()
    private var sequence = 0
    private var started = false
    private var finished = false
    /// The sample the stream sends up to before its closing commit, once
    /// ``finish(timeout:)`` asked for it.
    private var finishTarget: Int?
    /// Whether the closing commit was sent.
    private var commitSent = false
    /// Committed messages received after the closing commit.
    private var commitsAfterClose = 0

    /// A session that shares no cookies or cache with anything else in Dot.
    private static let sharedURLSession = URLSession(configuration: .ephemeral)

    /// Creates a session. Nothing is opened until ``start()``.
    ///
    /// - Parameters:
    ///   - url: the socket URL, from ``ScribeRealtime/url(endpoint:model:language:)``.
    ///   - apiKey: the ElevenLabs key, sent as `xi-api-key`.
    ///   - source: the take's samples, read by absolute offset.
    ///   - urlSession: the session the socket is made from.
    ///   - onText: called with the whole text so far each time it changes. The
    ///     sequence number rises with every call, so a receiver that hops
    ///     threads can drop a text that arrives after a newer one.
    ///   - onEnd: called once if the stream ends on its own. A ``cancel()`` does
    ///     not call it.
    public init(
        url: URL,
        apiKey: String,
        source: any AppleLiveSampleSource,
        urlSession: URLSession? = nil,
        onText: @escaping @Sendable (_ sequence: Int, _ text: String) -> Void,
        onEnd: @escaping @Sendable (End) -> Void
    ) {
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        self.request = request
        self.source = source
        self.urlSession = urlSession ?? Self.sharedURLSession
        self.onText = onText
        self.onEnd = onEnd
    }

    /// The text the stream has heard so far.
    public var text: String { transcript.text }

    /// Opens the socket and starts sending the take.
    public func start() {
        guard socket == nil, !finished else { return }
        let socket = urlSession.webSocketTask(with: request)
        self.socket = socket
        socket.resume()
        workers = [
            Task { await self.receive(on: socket) },
            Task { await self.send(on: socket) },
            Task {
                try? await Task.sleep(for: Self.startTimeout)
                self.endIfNotStarted()
            },
        ]
    }

    /// Sends the audio recorded so far, asks the server to commit the open
    /// segment, and returns the stream's text once that segment arrives.
    ///
    /// The answer is the draft of the take. It comes back when the server
    /// commits the last segment, or at `timeout`, whichever is first; a stream
    /// that already failed or never started answers with what it has at once.
    /// The socket is closed either way, and ``onEnd`` is not called.
    ///
    /// - Parameter timeout: the longest the flush may take.
    /// - Returns: every committed segment, then whatever is still partial.
    public func finish(timeout: Duration = .seconds(3)) async -> String {
        guard !finished else { return transcript.text }
        guard started, socket != nil else {
            cancel()
            return transcript.text
        }
        if finishTarget == nil { finishTarget = source.sampleCount }
        let deadline = ContinuousClock.now + timeout
        while !finished, ContinuousClock.now < deadline {
            if commitSent, commitsAfterClose > 0 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let text = transcript.text
        cancel()
        return text
    }

    /// Closes the stream without reporting an end.
    public func cancel() {
        guard !finished else { return }
        finished = true
        tearDown()
    }

    // MARK: - Loops

    private func receive(on socket: URLSessionWebSocketTask) async {
        while !finished {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                guard !finished else { return }
                end(.transport(Self.describe(error, socket: socket)))
                return
            }
            guard !finished else { return }
            let frame: String
            switch message {
            case .string(let text): frame = text
            case .data(let data): frame = String(decoding: data, as: UTF8.self)
            @unknown default: continue
            }
            handle(ScribeRealtime.parse(frame))
        }
    }

    private func send(on socket: URLSessionWebSocketTask) async {
        var cursor = 0
        while !finished {
            guard started else {
                try? await Task.sleep(for: Self.pollInterval)
                continue
            }
            let available = finishTarget.map { min($0, source.sampleCount) } ?? source.sampleCount
            if let target = finishTarget, cursor >= target || cursor >= available {
                // Everything up to the stop is sent: the commit closes the
                // segment the server still holds open, so its text comes back
                // as committed instead of being left as a partial.
                guard !commitSent else { return }
                do {
                    try await socket.send(.string(ScribeRealtime.audioChunk([], commit: true)))
                    commitSent = true
                } catch {
                    guard !finished else { return }
                    end(.transport(Self.describe(error, socket: socket)))
                }
                return
            }
            if available - cursor > Self.maxBacklogSamples {
                end(.backlog)
                return
            }
            guard cursor < available else {
                try? await Task.sleep(for: Self.pollInterval)
                continue
            }
            let upper = min(cursor + Self.maxChunkSamples, available)
            let chunk = source.samples(in: cursor..<upper)
            guard !chunk.isEmpty else {
                try? await Task.sleep(for: Self.pollInterval)
                continue
            }
            do {
                try await socket.send(.string(ScribeRealtime.audioChunk(chunk)))
            } catch {
                guard !finished else { return }
                end(.transport(Self.describe(error, socket: socket)))
                return
            }
            cursor += chunk.count
        }
    }

    private func handle(_ event: ScribeRealtime.Event) {
        switch event {
        case .sessionStarted:
            started = true
        case .partial, .committed:
            if case .committed = event, commitSent { commitsAfterClose += 1 }
            if transcript.apply(event) {
                sequence += 1
                onText(sequence, transcript.text)
            }
        case .failure(let type, let message):
            end(.server(type: type, message: message))
        case .warning, .ignored:
            break
        }
    }

    private func endIfNotStarted() {
        guard !started else { return }
        end(.startTimedOut)
    }

    private func end(_ reason: End) {
        guard !finished else { return }
        finished = true
        tearDown()
        onEnd(reason)
    }

    private func tearDown() {
        for worker in workers { worker.cancel() }
        workers = []
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
    }

    /// The handshake's HTTP status says more than the socket error does: a
    /// refused key fails the upgrade with 401 or 403.
    private static func describe(_ error: Error, socket: URLSessionWebSocketTask) -> String {
        if let http = socket.response as? HTTPURLResponse, !(200..<400).contains(http.statusCode) {
            return "HTTP \(http.statusCode)"
        }
        return ProviderErrorText.sanitized(error.localizedDescription) ?? "no detail"
    }
}
