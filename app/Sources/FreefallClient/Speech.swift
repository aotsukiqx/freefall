import AVFoundation
import Foundation
import FreefallCore

/// Spoken replies: every `say` line is spoken as it arrives.
///
/// The default engine is the on-device voice (AVSpeechSynthesizer): no key,
/// no network. The optional cloud voice uses the OpenAI key the app already
/// keeps for the brain, streams PCM and starts playing on the first chunk.
/// It is off by default and falls back to the on-device voice without a key.
/// `stop()` silences either engine at once (talk shortcut, Esc).
public protocol SpeechEngine: AnyObject {
    var name: String { get }
    /// Queue one line; lines play in order.
    func speak(_ text: String)
    /// Stop now and drop everything queued.
    func stop()
}

/// What the user picked in Settings > Voice.
public struct SpeechSettings: Equatable, Sendable {
    public enum Engine: String, CaseIterable, Sendable {
        case system  // on-device, default
        case openai  // cloud, optional
    }

    /// Spoken replies are opt-in: off unless the user turned them on.
    public var enabled = false
    public var engine: Engine = .system
    /// On-device: an AVSpeechSynthesisVoice identifier (nil = the system
    /// voice for the user's language). Cloud: an OpenAI voice name.
    public var voice: String?
    /// 0...1, 0.5 is normal speed.
    public var rate: Double = 0.5

    public init(enabled: Bool = false, engine: Engine = .system, voice: String? = nil, rate: Double = 0.5) {
        self.enabled = enabled
        self.engine = engine
        self.voice = voice
        self.rate = rate
    }

    public static let cloudVoices = ["alloy", "ash", "coral", "echo", "fable", "nova", "onyx", "sage", "shimmer"]
}

/// Where the cloud voice sends its requests: the company's own API by
/// default, or the OpenAI-compatible service the brain's config file names
/// (`tts`, `[base_urls]`, `[keys]` in ~/.config/freefall/config.toml).
public struct SpeechEndpoint: Equatable, Sendable {
    /// The company's own API: it always needs a key, so `speechEndpoint`
    /// builds it with `key:` and never with `keyless:`.
    public static let openAI = SpeechEndpoint(baseURL: VoiceConfig.openAIDefaultURL, key: nil)

    /// The base URL; "/audio/speech" is joined after "/v1" is normalized.
    public let baseURL: String
    public let model: String
    public let voice: String
    public let key: String?
    /// A server that runs without a key (a local OpenAI-compatible one):
    /// no Authorization header is sent. Only a base URL the config file
    /// names may be keyless; the company's own API may not.
    public let keyless: Bool

    /// The key, or nil for a keyless server. Whitespace is an absent key.
    public init(baseURL: String = VoiceConfig.openAIDefaultURL, model: String = "gpt-4o-mini-tts",
                voice: String = VoiceConfig.defaultVoice, key: String?, keyless: Bool = false) {
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.key = (trimmed?.isEmpty ?? true) ? nil : key
        self.keyless = keyless && self.key == nil
    }

    /// A configured OpenAI-compatible server that runs without a key.
    public static func keyless(_ baseURL: String, model: String, voice: String) -> SpeechEndpoint {
        SpeechEndpoint(baseURL: baseURL, model: model, voice: voice, key: nil, keyless: true)
    }

    /// "/v1" joined once, like the brain's Anthropic Messages and audio
    /// endpoints: a base URL with no path (or a bare host) gains /v1, one
    /// that names its own path is kept whole, so /v1 never doubles.
    static func joinV1(_ base: String) -> String {
        guard var c = URLComponents(string: base) else { return base }
        var path = (c.path as String).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if path.hasSuffix("/") { path = String(path.dropLast()) }
        if !path.hasSuffix("v1") { path += "v1" }
        c.path = "/" + path
        return c.string ?? base
    }

    public var url: URL? { URL(string: Self.joinV1(baseURL) + "/audio/speech") }
}

public enum Speech {
    /// The engine for these settings, or nil when voice is off. The cloud
    /// voice needs a key at `endpoint` (a keyless server excepted); without
    /// one the on-device voice speaks.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?) -> SpeechEngine? {
        make(s, endpoint: SpeechEndpoint(key: openAIKey()))
    }

    /// The engine for these settings at `endpoint`, or nil when voice is off.
    /// An endpoint with neither key nor keyless, or one that cannot name its
    /// URL, speaks on this Mac instead.
    public static func make(_ s: SpeechSettings, endpoint: SpeechEndpoint) -> SpeechEngine? {
        guard s.enabled else { return nil }
        let local = SystemSpeech(voice: s.engine == .system ? s.voice : nil, rate: s.rate)
        let hasCloud = endpoint.key != nil || endpoint.keyless
        if s.engine == .openai, hasCloud, let url = endpoint.url {
            let voice = s.voice.flatMap { SpeechSettings.cloudVoices.contains($0) ? $0 : nil } ?? endpoint.voice
            return OpenAISpeech(keyless: endpoint.keyless, key: endpoint.key, voice: voice, rate: s.rate,
                                fallback: local, endpoint: url, model: endpoint.model)
        }
        return local
    }
}

// MARK: - On-device

public final class SystemSpeech: SpeechEngine {
    public let name = "system"
    let synth = AVSpeechSynthesizer()
    let voice: AVSpeechSynthesisVoice?
    let rate: Float

    public init(voice: String? = nil, rate: Double = 0.5) {
        self.voice = voice.flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        // AVSpeechUtterance's own scale: 0...1, default 0.5.
        let lo = Double(AVSpeechUtteranceMinimumSpeechRate), hi = Double(AVSpeechUtteranceMaximumSpeechRate)
        self.rate = Float(lo + (hi - lo) * min(1, max(0, rate)))
    }

    /// The utterance `speak` plays for a line; nil for a blank one.
    public func utterance(_ text: String) -> AVSpeechUtterance? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let u = AVSpeechUtterance(string: t)
        u.voice = voice
        u.rate = rate
        return u
    }

    public func speak(_ text: String) {
        guard let u = utterance(text) else { return }
        synth.speak(u)  // queued after anything still speaking
    }

    public func stop() { synth.stopSpeaking(at: .immediate) }

    /// Installed voices for the Settings picker: (identifier, "Name (language)").
    public static var voices: [(id: String, name: String)] {
        AVSpeechSynthesisVoice.speechVoices()
            .sorted { ($0.language, $0.name) < ($1.language, $1.name) }
            .map { ($0.identifier, "\($0.name) (\($0.language))") }
    }
}

// MARK: - Cloud (OpenAI), streamed

/// Where streamed PCM16 24 kHz mono audio goes. `VoicePlayer` plays it.
public protocol PCMSink: AnyObject {
    func play(_ pcm: Data)
    func flush()
}

extension VoicePlayer: PCMSink {}

public final class OpenAISpeech: SpeechEngine {
    public let name = "openai"
    /// The company's own API; a config file's OpenAI-compatible service
    /// passes another base URL to `init`.
    public static let endpoint = URL(string: "https://api.openai.com/v1/audio/speech")!
    public static let model = "gpt-4o-mini-tts"
    /// 100 ms of PCM16 at 24 kHz: the first chunk played, and each after it.
    static let chunkBytes = 4_800

    /// Bytes of the response body as they arrive; throws on a non-2xx status.
    public typealias Fetch = (URLRequest) -> AsyncThrowingStream<Data, Error>

    let key: String
    /// A server that runs without a key: no Authorization header is sent.
    let keyless: Bool
    let voice: String
    let speed: Double
    let sink: PCMSink
    let fetch: Fetch
    let fallback: SpeechEngine?
    /// The request URL: the default OpenAI endpoint, or the configured
    /// OpenAI-compatible service's {base}/audio/speech.
    let endpoint: URL
    /// The model in the request body: the default, or the config's.
    let model: String
    /// Plain-words errors (never the key), for the client log.
    public var onError: ((String) -> Void)?

    private let lock = NSLock()
    /// Held while a chunk goes to the sink and while `stop` flushes it, so a
    /// stopped line cannot play after the flush. Taken before `lock`; separate
    /// from it so `speak` never waits for the audio engine to start.
    private let output = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0

    public convenience init(key: String, voice: String = "alloy", rate: Double = 0.5, sink: PCMSink = VoicePlayer(),
                            fallback: SpeechEngine? = nil, fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) {
        self.init(keyless: false, key: key, voice: voice, rate: rate, sink: sink, fallback: fallback,
                  endpoint: Self.endpoint, model: Self.model, fetch: fetch)
    }

    /// A configured OpenAI-compatible service: its own base URL (with /v1
    /// joined once before /audio/speech) and model. `keyless: true` is a
    /// server that runs without a key; no Authorization header is sent.
    public init(keyless: Bool = false, key: String? = nil, voice: String = "alloy", rate: Double = 0.5,
                sink: PCMSink = VoicePlayer(), fallback: SpeechEngine? = nil, endpoint: URL,
                model: String = OpenAISpeech.model, fetch: @escaping Fetch = OpenAISpeech.urlSessionFetch) {
        self.key = key ?? ""
        self.keyless = keyless
        self.voice = voice
        // 0.5 -> 1x; 0 -> 0.5x; 1 -> 2x (the API takes 0.25...4).
        self.speed = pow(2, (min(1, max(0, rate)) - 0.5) * 2)
        self.sink = sink
        self.fallback = fallback
        self.endpoint = endpoint
        self.model = model
        self.fetch = fetch
    }

    public func request(for text: String) -> URLRequest {
        var r = URLRequest(url: endpoint)
        r.httpMethod = "POST"
        r.timeoutInterval = 20
        if !keyless {
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": model, "input": text, "voice": voice, "response_format": "pcm",
                                   "speed": (speed * 100).rounded() / 100]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public func speak(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        lock.lock()
        queue.append(String(t.prefix(4_000)))
        let start = worker == nil
        let gen = generation
        if start { worker = Task { [weak self] in await self?.drain(gen) } }
        lock.unlock()
    }

    public func stop() {
        // End the line first, then wait for a chunk already in the sink. A
        // worker that let go of `output` can take it again before this thread
        // (NSLock is not fair), so ending the line only once `output` is held
        // let one more of its chunks play.
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        lock.unlock()
        output.lock()
        sink.flush()
        output.unlock()
        fallback?.stop()
    }

    /// Hands a chunk to the sink unless its line was stopped.
    private func play(_ pcm: Data, _ gen: Int) -> Bool {
        output.lock()
        defer { output.unlock() }
        guard current(gen) else { return false }
        sink.play(pcm)
        return true
    }

    func next(_ gen: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, !queue.isEmpty else {
            if gen == generation { worker = nil }
            return nil
        }
        return queue.removeFirst()
    }

    func current(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation && !Task.isCancelled
    }

    /// One line at a time; each line's audio is scheduled while it streams,
    /// so the player starts on the first chunk and lines stay in order.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            var pending = Data()
            var played = false
            do {
                for try await bytes in fetch(request(for: text)) {
                    guard current(gen) else { return }
                    pending.append(bytes)
                    while pending.count >= Self.chunkBytes {
                        guard play(pending.prefix(Self.chunkBytes), gen) else { return }
                        pending.removeFirst(Self.chunkBytes)
                        played = true
                    }
                }
                guard current(gen) else { return }
                let even = pending.count - pending.count % 2
                if even > 0 {
                    guard play(pending.prefix(even), gen) else { return }
                    played = true
                }
            } catch {
                guard current(gen) else { return }
                onError?("cloud voice failed: \(Self.describe(error)); using the on-device voice")
                if !played { fallback?.speak(text) }
            }
        }
    }

    public enum FetchError: Error, Equatable { case status(Int) }

    static func describe(_ error: Error) -> String {
        if case FetchError.status(let code) = error { return "HTTP \(code)" }
        return (error as? URLError).map { "network error \($0.code.rawValue)" } ?? "error"
    }

    /// URLSession streaming: yields the body in pieces as they arrive.
    public static func urlSessionFetch(_ request: URLRequest) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw FetchError.status(http.statusCode)
                    }
                    var buf = Data()
                    buf.reserveCapacity(chunkBytes)
                    for try await b in bytes {
                        buf.append(b)
                        if buf.count >= chunkBytes {
                            continuation.yield(buf)
                            buf = Data()
                            buf.reserveCapacity(chunkBytes)
                        }
                    }
                    if !buf.isEmpty { continuation.yield(buf) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
