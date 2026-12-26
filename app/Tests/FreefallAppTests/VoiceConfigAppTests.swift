import Foundation
import FreefallCore
import FreefallClient
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// Item 163: the brain config file's cloud voice services surface in the
/// app — the Cloud row's title, the spoken-replies note and the recipients
/// list name the OpenAI-compatible server instead of OpenAI.
@MainActor
struct VoiceConfigAppTests {
    /// A state whose config reads come from `toml` (no file, no Keychain).
    func state(_ toml: String?, env: [String: String] = [:]) -> AppState {
        let s = onboardingState()
        s.voiceConfig = { VoiceConfig(configText: toml, env: env, keychainOpenAIKey: { nil }) }
        return s
    }

    let compatibleTTS = """
        tts = "openai-compatible:gpt-4o-mini-tts"
        tts_voice = "alloy"
        [base_urls]
        openai-compatible = "http://127.0.0.1:8000"
        [keys]
        openai-compatible = "sk-test-app-plaintext-0123456789"
        """

    let compatibleSTT = """
        stt = "openai-compatible:whisper-1"
        [base_urls]
        openai-compatible = "http://127.0.0.1:8000"
        """

    @Test func theCloudRowNamesAConfiguredSTT() throws {
        let s = state(compatibleSTT)
        let cloud = try #require(s.cloudSTT)
        #expect(cloud.title == "Cloud · OpenAI-compatible (127.0.0.1:8000)")
        #expect(cloud.detail.contains("openai-compatible:whisper-1"))
    }

    @Test func noConfigKeepsThePlainCloudCopy() {
        let s = state(nil)
        #expect(s.cloudSTT == nil)
        #expect(s.replyVoiceCloudTitle == "OpenAI")
        #expect(s.replyVoiceCloudNote == nil)
    }

    @Test func anUnusableSTTKeepsThePlainTitleAndSaysWhy() throws {
        let s = state("stt = \"elevenlabs:turbo\"\n")
        let cloud = try #require(s.cloudSTT)
        #expect(cloud.title == "Cloud")
        #expect(cloud.detail.contains("not usable") && cloud.detail.contains("elevenlabs"))
    }

    @Test func aLoopbackTTSNoteNamesTheLocalServer() throws {
        let s = state(compatibleTTS)
        s.voiceEngine = .openai
        let note = try #require(s.replyVoiceCloudNote)
        #expect(note.contains("on this Mac (127.0.0.1:8000)"))
        #expect(note.contains("config.toml"))
        #expect(!note.contains("goes to OpenAI"))  // never claim replies go to OpenAI
    }

    @Test func aRemoteTTSNoteNamesTheHost() throws {
        let s = state(compatibleTTS.replacingOccurrences(of: "http://127.0.0.1:8000", with: "https://tts.corp.example"))
        s.voiceEngine = .openai
        #expect(s.replyVoiceCloudNote?.contains("the OpenAI-compatible server at tts.corp.example") == true)
    }

    @Test func theEndpointSpeaksWithTheConfiguredService() throws {
        let s = state(compatibleTTS)
        s.voiceOn = true
        s.voiceEngine = .openai
        let e = s.speechEndpoint
        #expect(e.baseURL == "http://127.0.0.1:8000")
        #expect(e.model == "gpt-4o-mini-tts")
        #expect(e.key == "sk-test-app-plaintext-0123456789")
        #expect(e.voice == "alloy")
        #expect(e.url?.absoluteString == "http://127.0.0.1:8000/v1/audio/speech")
    }

    /// Fail-closed: a configured tts that cannot be used never sends replies
    /// to OpenAI behind the user's config, even with the Keychain key there.
    @Test func withoutAUsableTTSTheEndpointFailsClosedToThisMac() throws {
        let s = state("tts = \"openai-compatible:m\"\n")  // no base URL: unusable
        s.voiceOn = true
        s.voiceEngine = .openai
        let e = s.speechEndpoint
        #expect(e.baseURL != VoiceConfig.openAIDefaultURL)  // not the company's API
        #expect(e.key == nil)
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: e) is SystemSpeech)
        // The note says why, and says replies fall back to this Mac.
        let note = try #require(s.replyVoiceCloudNote)
        #expect(note.contains("not usable") && note.contains("spoken on this Mac"))
        #expect(!note.contains("goes to OpenAI"))
    }

    /// openai with no key anywhere is the same fail-closed story.
    @Test func anOpenAITTSWithoutAKeyFailsClosedToThisMac() {
        let s = state("tts = \"openai:m\"\n")
        s.voiceOn = true
        s.voiceEngine = .openai
        let e = s.speechEndpoint
        #expect(e.key == nil && !e.keyless)
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: e) is SystemSpeech)
    }

    /// A keyless openai-compatible tts goes to the cloud without a key.
    @Test func aKeylessOpenAICompatibleTTSGoesToTheCloud() throws {
        let s = state("tts = \"openai-compatible:m\"\n[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n")
        s.voiceOn = true
        s.voiceEngine = .openai
        let e = s.speechEndpoint
        #expect(e.keyless && e.key == nil && e.baseURL == "http://127.0.0.1:8000")
        let engine = try #require(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: e) as? OpenAISpeech)
        let req = engine.request(for: "x")
        #expect(req.url?.absoluteString == "http://127.0.0.1:8000/v1/audio/speech")
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(s.replyVoiceCloudNote?.contains("without a key") == true)
    }

    /// The note names where the key came from.
    @Test func theNoteNamesTheKeySource() throws {
        let env = ["MY_TTS_KEY": "sk-test-from-env"]
        let s = state("tts = \"openai-compatible:m\"\n[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n[keys]\nopenai-compatible = \"MY_TTS_KEY\"\n", env: env)
        s.voiceEngine = .openai
        #expect(s.replyVoiceCloudNote?.contains("with the key from MY_TTS_KEY") == true)
    }

    @Test func recipientsNameTheRepliesServiceWhenRepliesAreOn() throws {
        let remote = compatibleTTS.replacingOccurrences(of: "http://127.0.0.1:8000", with: "https://tts.corp.example")
        let s = state(remote)
        s.provider = "Local"
        s.model = "qwen2.5vl:7b"
        s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
        s.voiceOn = false
        let quiet = s.recipients(includeLive: false)
        #expect(!quiet.contains("the OpenAI-compatible server at tts.corp.example"))
        s.voiceOn = true
        s.voiceEngine = .openai
        let withReplies = s.recipients(includeLive: false)
        #expect(withReplies.contains("the OpenAI-compatible server at tts.corp.example"))
        // Loopback replies add nobody.
        let local = state(compatibleTTS)
        local.provider = "Local"
        local.model = "qwen2.5vl:7b"
        local.voiceOn = true
        local.voiceEngine = .openai
        #expect(!local.recipients(includeLive: false).contains("the OpenAI-compatible server at 127.0.0.1:8000"))
    }

    @Test func sessionConfigCarriesTheEndpoint() throws {
        let s = state(compatibleTTS)
        s.voiceOn = true
        s.voiceEngine = .openai
        #expect(s.speechEndpoint.baseURL == "http://127.0.0.1:8000")
        // setSpeech at the endpoint keeps the API used by the running session.
        let session = ClientSession(config: SessionConfig())
        session.setSpeech(SpeechSettings(enabled: true, engine: .openai), endpoint: s.speechEndpoint)
        #expect(session.speaker is OpenAISpeech)
        session.setSpeech(SpeechSettings(enabled: true, engine: .openai), endpoint: SpeechEndpoint(key: nil))
        #expect(session.speaker is SystemSpeech)
    }

    // MARK: Edge TTS (item 164)

    let edgeTTS = "tts = \"edge:zh-CN-XiaoxiaoNeural\"\n"

    /// The cloud title becomes "Edge TTS", the note names Microsoft with the
    /// voice, and no OpenAI key is involved anywhere.
    @Test func anEdgeTTSTitlesAndNotesTheMicrosoftService() throws {
        let s = state(edgeTTS)
        s.voiceOn = true
        s.voiceEngine = .openai
        #expect(s.replyVoiceCloudTitle == "Edge TTS")
        let note = try #require(s.replyVoiceCloudNote)
        #expect(note.contains("Microsoft Edge TTS"))
        #expect(note.contains("voice zh-CN-XiaoxiaoNeural"))
        #expect(!note.contains("OpenAI"))
        #expect(!note.contains("key"))
    }

    @Test func anEdgeTTSEndpointNeedsNoKeyAndSpeaksThroughEdge() throws {
        let s = state("tts = \"edge\"\ntts_voice = \"zh-CN-YunxiNeural\"\n")
        s.voiceOn = true
        s.voiceEngine = .openai
        let e = s.speechEndpoint
        #expect(e.edge && e.key == nil)
        #expect(e.voice == "zh-CN-YunxiNeural")  // tts_voice beats the (absent) spec voice
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .openai), endpoint: e) is EdgeSpeech)
        // The recipients list names Microsoft Edge TTS while replies are on.
        s.provider = "Local"
        s.model = "qwen2.5vl:7b"
        s.voiceOn = true
        #expect(s.recipients(includeLive: false).contains("Microsoft Edge TTS"))
        s.voiceOn = false
        #expect(!s.recipients(includeLive: false).contains("Microsoft Edge TTS"))
    }

    @Test func theVoicePickerShowsEdgeVoicesAndKeepsAConfiguredOne() throws {
        let s = state("tts = \"edge:zh-CN-XiaoxiaoNeural\"\n")
        #expect(s.isEdgeVoice)
        let choices = s.edgeVoiceChoices
        for name in ["zh-CN-XiaoxiaoNeural", "zh-CN-YunxiNeural", "zh-CN-XiaoyiNeural", "zh-CN-YunjianNeural",
                     "zh-CN-YunyangNeural", "en-US-AriaNeural", "en-US-GuyNeural", "en-US-EmmaMultilingualNeural"] {
            #expect(choices.contains(name))
        }
        // A configured voice outside the well-known list is kept, not
        // dropped as an OpenAI name.
        let custom = state("tts = \"edge:de-DE-KatjaNeural\"\n")
        #expect(custom.edgeVoiceChoices.contains("de-DE-KatjaNeural"))
        // Without Edge the app keeps the OpenAI picker.
        let plain = state(compatibleTTS)
        #expect(!plain.isEdgeVoice)
    }

    @Test func anEdgeNoteWithNeitherVoiceNamesTheDefault() throws {
        let s = state("tts = \"edge\"\n")
        s.voiceOn = true
        s.voiceEngine = .openai
        let note = try #require(s.replyVoiceCloudNote)
        #expect(note.contains(VoiceConfig.edgeDefaultVoice))
    }
}
