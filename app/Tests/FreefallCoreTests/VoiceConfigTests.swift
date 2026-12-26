import Foundation
import Testing
@testable import FreefallCore

/// The cloud voice services a brain config file names (item 163): parsing,
/// fallbacks, and who gets named as the recipient. Keys are fake values and
/// never printed.
@Suite struct VoiceConfigTests {
    let env = ["OPENAI_API_KEY": "sk-test-env-openai"]

    @Test func defaultsWhenNoConfig() throws {
        // Nothing configured: the built-in defaults apply and the UI keeps
        // its plain copy (nil, not a service).
        let vc = VoiceConfig(configText: nil, env: [:], keychainOpenAIKey: { nil })
        #expect(vc.tts == nil && vc.stt == nil)
        #expect(vc.voice == VoiceConfig.defaultVoice)
        // A named OpenAI service parses without a key (the brain finds one
        // on its own computer; the app-side caller falls back without one).
        let tts = try #require(VoiceConfig.service("openai:gpt-4o-mini-tts", env: [:], configText: nil))
        #expect(tts.vendor == .openai && tts.model == "gpt-4o-mini-tts")
        #expect(tts.baseURL == VoiceConfig.openAIDefaultURL)
        #expect(tts.key == nil && tts.unavailableReason == nil)
        let stt = try #require(VoiceConfig.service("openai:gpt-4o-mini-transcribe", env: [:], configText: nil))
        #expect(stt.vendor == .openai && stt.model == "gpt-4o-mini-transcribe" && stt.available)
    }

    @Test func anOpenAICompatibleTTSWithAPlaintextKey() throws {
        let toml = """
            tts = "openai-compatible:gpt-4o-mini-tts"
            tts_voice = "sage"
            [base_urls]
            openai-compatible = "http://127.0.0.1:8000"
            [keys]
            openai-compatible = "sk-test-plaintext-1234567890"
            """
        let vc = VoiceConfig(configText: toml, env: [:], keychainOpenAIKey: { nil })
        let tts = try #require(vc.tts)
        #expect(tts.available)
        #expect(tts.vendor == .openaiCompatible && tts.model == "gpt-4o-mini-tts")
        #expect(tts.baseURL == "http://127.0.0.1:8000")
        #expect(tts.key == "sk-test-plaintext-1234567890")
        #expect(tts.keySource == "config.toml [keys]")
        #expect(tts.host == "127.0.0.1:8000")
        #expect(vc.voice == "sage")
    }

    @Test func aKeysValueThatNamesAnEnvVariable() throws {
        let toml = """
            tts = "openai-compatible:tts-model"
            [base_urls]
            openai-compatible = "https://gw.example"
            [keys]
            openai-compatible = "MY_TTS_KEY"
            """
        let vc = VoiceConfig(configText: toml, env: ["MY_TTS_KEY": "sk-test-from-env"], keychainOpenAIKey: { nil })
        let tts = try #require(vc.tts)
        #expect(tts.available && tts.key == "sk-test-from-env" && tts.keySource == "MY_TTS_KEY")
        // A name with no value falls through; the keyless server still works.
        let empty = VoiceConfig(configText: toml, env: [:], keychainOpenAIKey: { nil })
        let t = try #require(empty.tts)
        #expect(t.available && t.key == nil)
    }

    @Test func anOpenAICompatibleTTSWithoutABaseURLIsUnavailable() throws {
        let toml = "tts = \"openai-compatible:gpt-4o-mini-tts\"\n"
        let vc = VoiceConfig(configText: toml, env: [:], keychainOpenAIKey: { nil })
        let tts = try #require(vc.tts)
        #expect(!tts.available)
        #expect(tts.unavailableReason?.contains("no base URL") == true)
    }

    @Test func anOpenAITTSReadsTheKeychainLast() throws {
        // The usual order: [keys] value, named variable, usual variable, Keychain.
        let keyed = VoiceConfig.service("openai:gpt-4o-mini-tts", env: [:], configText: nil,
                                        keychainOpenAIKey: { "sk-test-keychain" })
        #expect(keyed?.key == "sk-test-keychain" && keyed?.keySource == "Keychain")
        let overridden = VoiceConfig.service("openai:gpt-4o-mini-tts", env: ["OPENAI_API_KEY": "sk-test-env"],
                                             configText: nil, keychainOpenAIKey: { "sk-test-keychain" })
        #expect(overridden?.key == "sk-test-env" && overridden?.keySource == "OPENAI_API_KEY")
        let fromFile = VoiceConfig.service("openai:gpt-4o-mini-tts", env: [:],
                                           configText: "[keys]\nopenai = \"sk-test-file\"\n",
                                           keychainOpenAIKey: { "sk-test-keychain" })
        #expect(fromFile?.key == "sk-test-file" && fromFile?.keySource == "config.toml [keys]")
    }

    @Test func anUnknownVendorIsUnavailableNotFatal() throws {
        let vc = VoiceConfig(configText: "tts = \"elevenlabs:turbo\"\n", env: [:], keychainOpenAIKey: { "k" })
        let tts = try #require(vc.tts)
        #expect(!tts.available && tts.unavailableReason?.contains("elevenlabs") == true)
    }

    @Test func anEnvironmentOverridesTheFile() throws {
        let toml = "tts = \"openai-compatible:a\"\n[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n"
        let vc = VoiceConfig(configText: toml, env: [
            "FREEFALL_TTS": "openai:other-tts",
            "FREEFALL_TTS_VOICE": "nova",
            "OPENAI_API_KEY": "sk-test-env",
        ], keychainOpenAIKey: { nil })
        let tts = try #require(vc.tts)
        #expect(tts.vendor == .openai && tts.model == "other-tts")
        #expect(tts.baseURL == VoiceConfig.openAIDefaultURL)
        #expect(tts.key == "sk-test-env")
        #expect(vc.voice == "nova")
    }

    @Test func baseURLReadsTheEnvThenTheFile() throws {
        #expect(VoiceConfig.baseURL(vendor: "openai-compatible", env: [:], configText: nil) == nil)
        #expect(VoiceConfig.baseURL(vendor: "openai-compatible", env: [:],
                                    configText: "[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n") == "http://127.0.0.1:8000")
        #expect(VoiceConfig.baseURL(vendor: "openai-compatible", env: ["FREEFALL_OPENAI_COMPATIBLE_BASE_URL": "http://127.0.0.1:9999"],
                                    configText: "[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n") == "http://127.0.0.1:9999")
        #expect(VoiceConfig.baseURL(vendor: "openai", env: [:], configText: nil) == VoiceConfig.openAIDefaultURL)
        #expect(VoiceConfig.baseURL(vendor: "openai", env: [:],
                                    configText: "[base_urls]\nopenai = \"https://gw.example\"\n") == "https://gw.example")
    }

    @Test func offAndLocalAndEmptyMeanNotConfigured() throws {
        #expect(VoiceConfig.service("off", env: [:], configText: nil) == nil)
        #expect(VoiceConfig.service("none", env: [:], configText: nil) == nil)
        #expect(VoiceConfig.service("", env: [:], configText: nil) == nil)
        #expect(VoiceConfig.service("local", env: [:], configText: nil) == nil)
    }

    @Test func aSpecWithoutAModelIsUnavailable() throws {
        let s = try #require(VoiceConfig.service("openai-compatible:", env: [:], configText: nil))
        #expect(!s.available && s.unavailableReason?.contains("no model") == true)
    }

    @Test func voiceFallsBackToTheDefault() throws {
        #expect(VoiceConfig.voice("") == VoiceConfig.defaultVoice)
        #expect(VoiceConfig.voice("  ") == VoiceConfig.defaultVoice)
        #expect(VoiceConfig.voice("echo") == "echo")
    }

    /// The same _ENV_NAME rule as the brain (config.py): only an UPPERCASE
    /// name reads the environment; a mixed-case value is the key itself.
    @Test func aMixedCaseKeysValueIsTheKeyNotAnEnvName() throws {
        #expect(VoiceConfig.isEnvName("MY_TTS_KEY"))
        #expect(VoiceConfig.isEnvName("OPENAI_API_KEY"))
        #expect(!VoiceConfig.isEnvName("sk-IaXoyB2cD3eF4gH5iJ6kL7mN8oP9qR0"))
        #expect(!VoiceConfig.isEnvName("sk-AbC123"))
        #expect(!VoiceConfig.isEnvName("my_lower_key_1"))
        #expect(!VoiceConfig.isEnvName("1ABC"))
        let vc = VoiceConfig.service("openai-compatible:tts", env: [:],
                                     configText: "[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n[keys]\nopenai-compatible = \"sk-AbC123defGHI456jkl\"\n")
        #expect(vc?.key == "sk-AbC123defGHI456jkl" && vc?.keySource == "config.toml [keys]")
    }

    /// An UPPERCASE name with no value falls through to the usual variables.
    @Test func anUppercaseNameWithNoValueFallsThrough() throws {
        let vc = VoiceConfig.service("openai-compatible:tts", env: ["OPENAI_COMPATIBLE_API_KEY": "sk-test-usual"],
                                     configText: "[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n[keys]\nopenai-compatible = \"MISSING_KEY_NAME\"\n")
        #expect(vc?.key == "sk-test-usual" && vc?.keySource == "OPENAI_COMPATIBLE_API_KEY")
    }

    /// The endpoint the app speaks replies with, per configuration.
    @Test func speechEndpointShapes() throws {
        let openAIKey = "sk-test-keychain"
        // Nothing configured: the company's API with the given key (old behaviour).
        let none = VoiceConfig(configText: nil, env: [:], keychainOpenAIKey: { nil })
            .speechEndpoint(openAIKey: openAIKey)
        #expect(none == .configured(baseURL: VoiceConfig.openAIDefaultURL, model: "gpt-4o-mini-tts",
                                    voice: VoiceConfig.defaultVoice, key: openAIKey, keyless: false))
        // A keyless openai-compatible server is spoken with keyless.
        let keyless = VoiceConfig(configText: "tts = \"openai-compatible:m\"\n[base_urls]\nopenai-compatible = \"http://127.0.0.1:8000\"\n",
                                  env: [:], keychainOpenAIKey: { nil }).speechEndpoint(openAIKey: nil)
        #expect(keyless == .configured(baseURL: "http://127.0.0.1:8000", model: "m",
                                       voice: VoiceConfig.defaultVoice, key: nil, keyless: true))
        // A configured service that cannot be used fails closed: no URL.
        let broken = VoiceConfig(configText: "tts = \"openai-compatible:m\"\n", env: [:],
                                 keychainOpenAIKey: { openAIKey }).speechEndpoint(openAIKey: openAIKey)
        #expect(broken == .configured(baseURL: "", model: "m", voice: VoiceConfig.defaultVoice, key: nil, keyless: false))
        // openai with no key: also fail-closed (no URL), even with a Keychain key.
        let openaiNoKey = VoiceConfig(configText: "tts = \"openai:m\"\n", env: [:],
                                      keychainOpenAIKey: { nil }).speechEndpoint(openAIKey: nil)
        #expect(openaiNoKey == .configured(baseURL: "", model: "m", voice: VoiceConfig.defaultVoice, key: nil, keyless: false))
    }

    @Test func sttFromTheConfigDrivesTheCloudRow() throws {
        let toml = """
            stt = "openai-compatible:whisper-1"
            [base_urls]
            openai-compatible = "http://127.0.0.1:8000"
            """
        let vc = VoiceConfig(configText: toml, env: [:], keychainOpenAIKey: { nil })
        let stt = try #require(vc.stt)
        #expect(stt.available && stt.model == "whisper-1" && stt.key == nil)
        // A config with no stt leaves the service unset: the brain's default
        // applies and the UI keeps its plain "Cloud" copy.
        #expect(VoiceConfig(configText: "tts_voice = \"nova\"\n", env: [:], keychainOpenAIKey: { nil }).stt == nil)
    }
}
