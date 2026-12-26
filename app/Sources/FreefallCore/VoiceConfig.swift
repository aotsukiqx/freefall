import Foundation

/// The cloud voice services the brain's config file names, read by the app:
/// `stt` (speech to text, used by the brain) and `tts`/`tts_voice` (spoken
/// replies, used by this process). Pure: config text and environment in, an
/// effective configuration out; a key is carried in memory only and never
/// into a description, a log or a report.
///
///     stt = "openai-compatible:whisper-1"
///     tts = "openai-compatible:gpt-4o-mini-tts"
///     tts_voice = "alloy"
///     [base_urls]
///     openai-compatible = "http://127.0.0.1:8000"   # /v1 joined once
///     [keys]
///     openai-compatible = "sk-..."                  # value, or an env var name
public struct VoiceConfig: Equatable, Sendable {
    /// One speech service the app (or the brain) can act on: who gets the
    /// audio, which model, where, with which key. `unavailableReason` says
    /// why a configured service cannot be used (an unknown vendor, no model,
    /// no base URL, no key), so the UI can say so and fall back to the
    /// on-device voice instead of crashing.
    public struct Service: Equatable, Sendable {
        public enum Vendor: Equatable, Sendable {
            case openai
            case openaiCompatible
            /// Microsoft Edge TTS: the app synthesizes through the brain's
            /// Python (`freefall edge-tts`), no base URL, no key.
            case edge
        }

        public let vendor: Vendor
        public let model: String
        /// The base URL the request goes to: FREEFALL_<VENDOR>_BASE_URL, else
        /// `[base_urls] <vendor>`, else the vendor's own API (OpenAI only).
        public let baseURL: String
        /// The key to send as Bearer: a `[keys]` value (the key itself, or
        /// the env variable it names), then the vendor's usual variables,
        /// then the Keychain for OpenAI. nil = sent without Authorization
        /// (only a keyless openai-compatible server). Never logged.
        public let key: String?
        /// Where the key came from: "config.toml [keys]", the variable's
        /// name, "Keychain", or "none".
        public let keySource: String
        /// Set when the service cannot be used and the UI should fall back.
        public let unavailableReason: String?

        public var available: Bool { unavailableReason == nil }

        /// What to call the recipient: "OpenAI", "OpenAI-compatible" (the UI
        /// names the host separately), or "Edge TTS".
        public var name: String {
            switch vendor {
            case .openai: return "OpenAI"
            case .openaiCompatible: return "OpenAI-compatible"
            case .edge: return "Edge TTS"
            }
        }

        /// The host of `baseURL` (scheme and path dropped, port kept); ""
        /// when it does not parse.
        public var host: String {
            guard let c = URLComponents(string: baseURL), let host = c.host, !host.isEmpty else { return "" }
            if let port = c.port { return "\(host):\(port)" }
            return host
        }

        /// The bare host name of `baseURL` (no port), for loopback checks.
        public var hostname: String {
            URLComponents(string: baseURL)?.host ?? ""
        }
    }

    /// Speech to text the brain uses for the cloud row; nil = nothing
    /// configured (the UI shows the plain "Cloud" copy).
    public let stt: Service?
    /// Spoken replies' cloud voice; nil = nothing configured the app can
    /// speak with (the UI keeps the OpenAI copy and its key checks).
    public let tts: Service?
    /// The voice for `tts`: `tts_voice`, else the vendor's own default
    /// ("alloy" for OpenAI, the multilingual Emma for Edge).
    public let voice: String
    /// The raw `tts_voice` (or FREEFALL_TTS_VOICE) value, kept so
    /// `speechEndpoint(openAIKey:)` can tell "unset" ("", the default
    /// voice's origin) from "set to alloy" for the Edge voice override.
    public let ttsVoice: String

    public static let openAIDefaultURL = "https://api.openai.com/v1"
    public static let defaultVoice = "alloy"
    /// edge-tts's own default voice, when neither `edge:<voice>` nor
    /// `tts_voice` names one.
    public static let edgeDefaultVoice = "en-US-EmmaMultilingualNeural"

    /// Reads `configText` (the brain's ~/.config/freefall/config.toml, as the
    /// brain reads it: the file, then FREEFALL_* environment overrides) with
    /// `env`. `keychainOpenAIKey` stands in for the login Keychain's
    /// OPENAI_API_KEY (tests pass nil); it is consulted only for openai.
    public init(configText: String?, env: [String: String],
                keychainOpenAIKey: (() -> String?)? = nil) {
        func setting(_ key: String, envName: String) -> String? {
            let fromFile = Disclosure.configValue(section: "", key: key, configText: configText) ?? ""
            let fromEnv = env[envName] ?? ""
            let value = fromEnv.isEmpty ? fromFile : fromEnv
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        // nil = nothing is configured (the brain's and the app's built-in
        // defaults apply, and the UI keeps its plain copy): the services
        // here are what a config file or an environment variable names.
        self.stt = setting("stt", envName: "FREEFALL_STT").flatMap {
            Self.service($0, env: env, configText: configText, keychainOpenAIKey: keychainOpenAIKey)
        }
        self.tts = setting("tts", envName: "FREEFALL_TTS").flatMap {
            Self.service($0, env: env, configText: configText, keychainOpenAIKey: keychainOpenAIKey)
        }
        let ttsVoice = setting("tts_voice", envName: "FREEFALL_TTS_VOICE") ?? ""
        self.ttsVoice = ttsVoice
        self.voice = Self.voice(ttsVoice)
    }

    /// The voice name for spoken replies: configured, else the OpenAI
    /// default. Edge voices are chosen per vendor at the endpoint, not here.
    public static func voice(_ configured: String) -> String {
        let v = configured.trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? defaultVoice : v
    }

    /// Parses `vendor:model`. `openai:<model>`, `openai-compatible:<model>`
    /// and `edge:<voice>` are services the app can speak with; any other
    /// spec, or one without a model, comes back unavailable. `off`, `none`
    /// and `local` are nil: the feature is simply not configured.
    public static func service(_ raw: String, env: [String: String], configText: String?,
                               keychainOpenAIKey: (() -> String?)? = nil) -> Service? {
        let spec = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spec.isEmpty else { return nil }
        let lowered = spec.lowercased()
        if lowered == "off" || lowered == "none" || lowered == "local" { return nil }
        let parts = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let vendor = parts.first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        let model = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        let kind: Service.Vendor
        switch vendor {
        case "openai-compatible": kind = .openaiCompatible
        case "edge": kind = .edge
        default: kind = .openai
        }
        func unavailable(_ why: String) -> Service {
            Service(vendor: kind, model: model, baseURL: baseURL(vendor: vendor, env: env, configText: configText) ?? "",
                    key: nil, keySource: "none", unavailableReason: why)
        }
        if vendor == "edge" {
            // Always usable in itself: no URL, no key. `model` is the voice
            // after the colon, possibly "" (plain "edge" + tts_voice).
            return Service(vendor: .edge, model: model, baseURL: "", key: nil, keySource: "none", unavailableReason: nil)
        }
        guard vendor == "openai" || vendor == "openai-compatible" else {
            return unavailable("\(vendor.isEmpty ? spec : vendor) is not a voice service the app can use")
        }
        guard !model.isEmpty else { return unavailable("\(vendor) names no model in \(spec)") }
        guard let url = baseURL(vendor: vendor, env: env, configText: configText) else {
            return unavailable("no base URL for \(vendor) in the environment or the config file")
        }
        let (key, source) = Self.key(vendor: vendor, env: env, configText: configText, keychainOpenAIKey: keychainOpenAIKey)
        // An OpenAI spec without a key stays available: the brain finds the
        // key (or turns the service off) on its own computer. It is the
        // caller that speaks with it (the app's spoken replies) that needs
        // the key and falls back without one.
        return Service(vendor: kind, model: model, baseURL: url, key: key, keySource: source, unavailableReason: nil)
    }

    /// The base URL the brain would use for `vendor` (Config.base_url_unchecked):
    /// the FREEFALL_<VENDOR>_BASE_URL variable, else `[base_urls] <vendor>` in
    /// the config file. nil when neither is set: the app invents no address,
    /// so a keyless OpenAI-compatible server must name its own. OpenAI keeps
    /// the company's own API as the fallback.
    public static func baseURL(vendor: String, env: [String: String], configText: String?) -> String? {
        let name = "FREEFALL_\(vendor.uppercased().replacingOccurrences(of: "-", with: "_"))_BASE_URL"
        if let v = env[name], !v.isEmpty { return v }
        if let fromFile = Disclosure.configValue(section: "base_urls", key: vendor, configText: configText) {
            return fromFile
        }
        return vendor == "openai" ? openAIDefaultURL : nil
    }

    /// The endpoint the app speaks replies with, from this config: nothing
    /// configured -> the company's own API with the key `openAIKey` gives
    /// (the old behaviour); a configured service used as named, an
    /// OpenAI-compatible server without a key keyless; a configured service
    /// that cannot be used -> a base URL that cannot build ("" -> no URL),
    /// which speaks on this Mac (fail-closed: never OpenAI behind the
    /// user's config).
    public func speechEndpoint(openAIKey: String?) -> SpeechEndpointShape {
        guard let cloud = tts else {
            return .configured(baseURL: VoiceConfig.openAIDefaultURL, model: "gpt-4o-mini-tts", voice: voice,
                               key: openAIKey.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 },
                               keyless: false)
        }
        guard cloud.available else { return .configured(baseURL: "", model: cloud.model, voice: voice, key: nil, keyless: false) }
        if cloud.vendor == .edge {
            // The voice after the colon stands only while tts_voice is
            // unset (tts_voice/FREEFALL_TTS_VOICE overrides the spec, like
            // the environment overrides the file everywhere else); both
            // unset -> edge-tts's own default voice.
            let fromSpec = cloud.model.isEmpty ? nil : cloud.model
            let voice = ttsVoice.isEmpty ? (fromSpec ?? VoiceConfig.edgeDefaultVoice) : ttsVoice.trimmingCharacters(in: .whitespaces)
            return .edge(voice: voice)
        }
        if cloud.key == nil, cloud.vendor == .openaiCompatible {
            return .configured(baseURL: cloud.baseURL, model: cloud.model, voice: voice, key: nil, keyless: true)
        }
        guard let key = cloud.key else {
            return .configured(baseURL: "", model: cloud.model, voice: voice, key: nil, keyless: false)
        }
        return .configured(baseURL: cloud.baseURL, model: cloud.model, voice: voice, key: key, keyless: false)
    }

    /// What `speechEndpoint(openAIKey:)` decided; FreefallClient turns this
    /// into a `SpeechEndpoint` (FreefallCore cannot import FreefallClient).
    public enum SpeechEndpointShape: Equatable, Sendable {
        /// The old default and every configured URL service (OpenAI and
        /// OpenAI-compatible; a "" base URL is the fail-closed shape).
        case configured(baseURL: String, model: String, voice: String, key: String?, keyless: Bool)
        /// Microsoft Edge TTS: no URL and no key, a voice name only.
        case edge(voice: String)
    }

    /// The brain's config file text (~/.config/freefall/config.toml), or nil
    /// when it cannot be read; what `VoiceConfig(configText:)` gets by default.
    public static func defaultConfigText() -> String? {
        let config = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/freefall/config.toml")
        return try? String(contentsOf: config, encoding: .utf8)
    }

    /// The key for `vendor`: a `[keys]` value (the key itself, or the name of
    /// the environment variable that holds it), then the vendor's usual
    /// variables, then the Keychain for OpenAI. The value surfaces only here.
    public static func key(vendor: String, env: [String: String], configText: String?,
                           keychainOpenAIKey: (() -> String?)?) -> (key: String?, source: String) {
        if let named = Disclosure.configValue(section: "keys", key: vendor, configText: configText) {
            // The same rule as the brain's _ENV_NAME (config.py): a value is
            // an environment variable name only when it is UPPERCASE with
            // digits and underscores, so a mixed-case plaintext key
            // ("sk-IaXoy...") is the key itself, never a variable name.
            if let value = isEnvName(named) ? env[named] : named, !value.isEmpty {
                return (value, isEnvName(named) ? named : "config.toml [keys]")
            }
        }
        let usual: [String]
        switch vendor {
        case "openai": usual = ["OPENAI_API_KEY"]
        case "openai-compatible": usual = ["OPENAI_COMPATIBLE_API_KEY"]
        default: usual = []
        }
        for name in usual {
            if let value = env[name], !value.isEmpty { return (value, name) }
        }
        if vendor == "openai", let key = keychainOpenAIKey?(), !key.isEmpty {
            return (key, "Keychain")
        }
        return (nil, "none")
    }

    /// An environment variable name, by the brain's rule: an uppercase
    /// letter, then uppercase letters, digits and underscores.
    public static func isEnvName(_ value: String) -> Bool {
        guard let first = value.first, first.isUppercase, first.isLetter else { return false }
        return value.dropFirst().allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }
    }
}
