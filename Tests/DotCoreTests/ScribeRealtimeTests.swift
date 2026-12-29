import XCTest
@testable import DotCore

final class ScribeRealtimeTests: XCTestCase {
    // MARK: - URL

    func testEndpointFromDefaultBatchBase() {
        let url = ScribeRealtime.endpoint(forBatchBaseURL: ElevenLabsProvider.defaultBaseURL)
        XCTAssertEqual(url.absoluteString, "wss://api.elevenlabs.io/v1/speech-to-text/realtime")
    }

    func testEndpointKeepsARegionalHostAndAcceptsATranscriptionURL() {
        let base = URL(string: "https://api.eu.residency.elevenlabs.io/v1/speech-to-text/")!
        XCTAssertEqual(
            ScribeRealtime.endpoint(forBatchBaseURL: base).absoluteString,
            "wss://api.eu.residency.elevenlabs.io/v1/speech-to-text/realtime"
        )
    }

    func testSessionQuery() throws {
        let url = ScribeRealtime.url(model: nil, language: "en_US")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query, [
            "model_id": "scribe_v2_realtime",
            "audio_format": "pcm_16000",
            "commit_strategy": "vad",
            "language_code": "en",
        ])
    }

    func testAutoLanguageIsLeftToTheModel() {
        let url = ScribeRealtime.url(model: "scribe_v3_live", language: "auto")
        XCTAssertFalse(url.absoluteString.contains("language_code"))
        XCTAssertTrue(url.absoluteString.contains("model_id=scribe_v3_live"))
    }

    // MARK: - Audio frame

    func testAudioChunkIsLittleEndianBase64JSON() throws {
        let frame = ScribeRealtime.audioChunk([1, -2])
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["message_type"] as? String, "input_audio_chunk")
        XCTAssertEqual(object["commit"] as? Bool, false)
        XCTAssertEqual(object["sample_rate"] as? Int, 16_000)
        let audio = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(object["audio_base_64"] as? String)))
        XCTAssertEqual([UInt8](audio), [0x01, 0x00, 0xFE, 0xFF])
    }

    func testBareCommit() throws {
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(ScribeRealtime.audioChunk([], commit: true).utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["commit"] as? Bool, true)
        XCTAssertEqual(object["audio_base_64"] as? String, "")
    }

    // MARK: - Server messages

    func testParse() {
        XCTAssertEqual(
            ScribeRealtime.parse(#"{"message_type":"session_started","session_id":"x","config":{}}"#),
            .sessionStarted
        )
        XCTAssertEqual(ScribeRealtime.parse(#"{"message_type":"partial_transcript","text":"hel"}"#), .partial("hel"))
        XCTAssertEqual(
            ScribeRealtime.parse(#"{"message_type":"committed_transcript","text":"Hello."}"#),
            .committed("Hello.")
        )
        XCTAssertEqual(
            ScribeRealtime.parse(#"{"message_type":"auth_error","error":"Invalid API key"}"#),
            .failure(type: "auth_error", message: "Invalid API key")
        )
        XCTAssertEqual(
            ScribeRealtime.parse(#"{"message_type":"some_new_error","error":"x"}"#),
            .failure(type: "some_new_error", message: "x")
        )
        XCTAssertEqual(
            ScribeRealtime.parse(#"{"message_type":"committed_transcript_with_timestamps","text":"Hello."}"#),
            .ignored
        )
        XCTAssertEqual(ScribeRealtime.parse("not json"), .ignored)
    }

    // MARK: - Transcript

    func testPartialsReplaceAndCommitsAccumulate() {
        var transcript = ScribeRealtimeTranscript()
        XCTAssertTrue(transcript.apply(.partial("hello")))
        XCTAssertTrue(transcript.apply(.partial("hello there")))
        XCTAssertEqual(transcript.text, "hello there")
        XCTAssertFalse(transcript.apply(.committed("hello there")))
        XCTAssertEqual(transcript.committed, ["hello there"])
        XCTAssertEqual(transcript.partial, "")
        XCTAssertTrue(transcript.apply(.partial(" how are")))
        XCTAssertEqual(transcript.text, "hello there how are")
        XCTAssertFalse(transcript.apply(.sessionStarted))
    }

    func testEmptyCommitClearsThePartial() {
        var transcript = ScribeRealtimeTranscript()
        transcript.apply(.partial("um"))
        XCTAssertTrue(transcript.apply(.committed("")))
        XCTAssertEqual(transcript.text, "")
    }
}
