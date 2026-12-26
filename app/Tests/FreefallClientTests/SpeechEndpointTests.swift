import Foundation
import FreefallCore
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// The cloud voice endpoint a config file can point somewhere else (item
/// 163): /v1 joined once, custom model and voice in the request, and the
/// make() selection with and without a key. No network, no Keychain.
@Suite struct SpeechEndpointTests {
    @Test func joinV1Rules() {
        #expect(SpeechEndpoint.joinV1("http://127.0.0.1:8000") == "http://127.0.0.1:8000/v1")
        #expect(SpeechEndpoint.joinV1("http://127.0.0.1:8000/") == "http://127.0.0.1:8000/v1")
        #expect(SpeechEndpoint.joinV1("http://127.0.0.1:8000/v1") == "http://127.0.0.1:8000/v1")
        #expect(SpeechEndpoint.joinV1("http://127.0.0.1:8000/v1/") == "http://127.0.0.1:8000/v1")
        #expect(SpeechEndpoint.joinV1("https://gw.example/anthropic/v1") == "https://gw.example/anthropic/v1")
        #expect(SpeechEndpoint.joinV1("https://api.openai.com/v1") == "https://api.openai.com/v1")
    }

    @Test func theDefaultEndpointIsTheCompanysAPI() throws {
        let e = SpeechEndpoint(key: "sk-test-123")
        #expect(e.baseURL == SpeechEndpoint.openAI.baseURL)
        #expect(e.url == OpenAISpeech.endpoint)
        #expect(e.model == OpenAISpeech.model)
        #expect(e.voice == VoiceConfig.defaultVoice)
        #expect(e.key == "sk-test-123")
    }

    @Test func aCustomServiceIsJoinedAndCarriesItsOwnModel() throws {
        let e = SpeechEndpoint(baseURL: "http://127.0.0.1:8000", model: "kokoro-tts", voice: "af_heart", key: "sk-test-custom")
        #expect(e.url?.absoluteString == "http://127.0.0.1:8000/v1/audio/speech")
        #expect(e.model == "kokoro-tts" && e.voice == "af_heart")
    }

    @Test func anEmptyKeyMeansTheOnDeviceVoice() {
        #expect(SpeechEndpoint(key: "   ").key == nil)
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: SpeechEndpoint(key: "  ")) is SystemSpeech)
    }

    @Test func makePicksTheEngineFromTheEndpoint() throws {
        let cloud = SpeechEndpoint(baseURL: "http://127.0.0.1:8000", model: "m", voice: "alloy", key: "sk-test-x")
        #expect(Speech.make(SpeechSettings(enabled: false, engine: .openai), endpoint: cloud) == nil)
        #expect(Speech.make(SpeechSettings(enabled: true), endpoint: cloud) is SystemSpeech)
        let engine = try #require(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: cloud) as? OpenAISpeech)
        let req = engine.request(for: "hi")
        #expect(req.url?.absoluteString == "http://127.0.0.1:8000/v1/audio/speech")
        let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: Any]
        #expect(body?["model"] as? String == "m")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test-x")
    }

    @Test func aSettingsVoiceWinsOverTheEndpointDefault() throws {
        let e = SpeechEndpoint(baseURL: "http://127.0.0.1:8000", model: "m", voice: "af_heart", key: "sk-test-x")
        let engine = try #require(Speech.make(SpeechSettings(enabled: true, engine: .openai, voice: "nova"), endpoint: e) as? OpenAISpeech)
        let body = try JSONSerialization.jsonObject(with: try #require(engine.request(for: "x").httpBody)) as? [String: Any]
        #expect(body?["voice"] as? String == "nova")
    }

    @Test func theRequestNeverCarriesTheKeyInTheBodyOrURL() throws {
        let e = SpeechEndpoint(baseURL: "http://127.0.0.1:8000", model: "m", voice: "alloy", key: "sk-test-secret-value")
        let engine = try #require(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: e) as? OpenAISpeech)
        let req = engine.request(for: "hello")
        let bodyText = String(decoding: try #require(req.httpBody), as: UTF8.self)
        #expect(!bodyText.contains("sk-test-secret-value"))
        #expect(req.url?.query == nil)
    }

    /// A keyless OpenAI-compatible server really goes to the cloud: no
    /// Authorization header, the configured model and voice in the body.
    @Test func aKeylessEndpointSpeaksWithNoAuthorizationHeader() throws {
        let e = SpeechEndpoint.keyless("http://127.0.0.1:8000", model: "kokoro-tts", voice: "af_heart")
        #expect(e.key == nil && e.keyless)
        let engine = try #require(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: e) as? OpenAISpeech)
        let req = engine.request(for: "hello")
        #expect(req.url?.absoluteString == "http://127.0.0.1:8000/v1/audio/speech")
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try JSONSerialization.jsonObject(with: try #require(req.httpBody)) as? [String: Any]
        #expect(body?["model"] as? String == "kokoro-tts" && body?["voice"] as? String == "af_heart")
    }

    /// The company's API still needs a key: no key, no keyless -> on-device.
    @Test func anEndpointWithNeitherKeyNorKeylessFallsBackToTheMac() {
        let e = SpeechEndpoint(baseURL: "http://127.0.0.1:8000", model: "m", voice: "alloy", key: nil)
        #expect(!e.keyless && e.key == nil)
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: e) is SystemSpeech)
    }
}
