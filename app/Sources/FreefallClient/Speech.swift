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

    /// Microsoft Edge TTS voices (the `edge:` vendor): the picker shows
    /// these while the brain's config file names Edge; a configured voice
    /// outside the list stays selectable (never dropped as an OpenAI name).
    public static let edgeVoices = [
        "zh-CN-XiaoxiaoNeural", "zh-CN-YunxiNeural", "zh-CN-XiaoyiNeural", "zh-CN-YunjianNeural",
        "zh-CN-YunyangNeural", "en-US-AriaNeural", "en-US-GuyNeural", "en-US-EmmaMultilingualNeural",
    ]

    /// `SpeechSettings.rate` 0...1 as Edge's signed prosody percent:
    /// 0.5 -> +0% (normal), 0 -> -50%, 1 -> +100%, clamped.
    public static func edgeRatePercent(_ rate: Double) -> Int {
        Int(((min(1, max(0, rate)) - 0.5) * 200).rounded())
    }
}

/// Where the cloud voice sends its requests: the company's own API by
/// default, the OpenAI-compatible service the brain's config file names
/// (`tts`, `[base_urls]`, `[keys]` in ~/.config/freefall/config.toml), or
/// Microsoft Edge TTS (`tts = "edge:<voice>"`).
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
    /// Microsoft Edge TTS: the endpoint is a voice for the brain Python's
    /// `freefall edge-tts` tool, not a URL; `baseURL`, `model` and `key`
    /// are unused. No config file names Edge and no URL is built from it.
    public let edge: Bool

    /// The key, or nil for a keyless server. Whitespace is an absent key.
    public init(baseURL: String = VoiceConfig.openAIDefaultURL, model: String = "gpt-4o-mini-tts",
                voice: String = VoiceConfig.defaultVoice, key: String?, keyless: Bool = false) {
        self.init(edge: false, baseURL: baseURL, model: model, voice: voice, key: key, keyless: keyless)
    }

    /// The Edge endpoint: a voice name only. Synthesis runs in the brain's
    /// Python; no key, no URL, no Authorization anywhere.
    public init(edge: Bool, baseURL: String = "", model: String = "edge",
                voice: String, key: String? = nil, keyless: Bool = false) {
        self.baseURL = baseURL
        self.model = model
        self.voice = voice
        self.edge = edge
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.key = (trimmed?.isEmpty ?? true) ? nil : key
        self.keyless = keyless && self.key == nil
    }

    /// The configured Edge service: a voice name only.
    public static func edge(_ voice: String) -> SpeechEndpoint {
        SpeechEndpoint(edge: true, voice: voice)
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
    /// one the on-device voice speaks. An Edge endpoint needs neither.
    public static func make(_ s: SpeechSettings, openAIKey: () -> String?) -> SpeechEngine? {
        make(s, endpoint: SpeechEndpoint(key: openAIKey()))
    }

    /// The engine for these settings at `endpoint`, or nil when voice is off.
    /// An endpoint with neither key nor keyless, or one that cannot name its
    /// URL, speaks on this Mac instead. Edge speaks through the brain's
    /// Python; when the tool cannot run, the on-device voice speaks.
    public static func make(_ s: SpeechSettings, endpoint: SpeechEndpoint) -> SpeechEngine? {
        guard s.enabled else { return nil }
        let local = SystemSpeech(voice: s.engine == .system ? s.voice : nil, rate: s.rate)
        if s.engine == .openai, endpoint.edge {
            // The Settings picker's voice (SpeechSettings.voice) wins over
            // the config's: any non-blank name is an Edge voice, never
            // checked against the OpenAI list.
            let picked = s.voice.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0.trimmingCharacters(in: .whitespaces) } ?? endpoint.voice
            return EdgeSpeech(voice: picked, rate: s.rate, fallback: local)
        }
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

// MARK: - Cloud (Microsoft Edge TTS), one MP3 per line

/// Spoken replies through Microsoft Edge TTS (`tts = "edge:<voice>"` in the
/// brain's config file): the reply's text goes to the brain Python's
/// `freefall edge-tts` tool, which streams the text to Microsoft's Edge
/// speech service and returns the MP3. No key anywhere. The same queue
/// semantics as `OpenAISpeech`: lines play in order, `stop()` drops the
/// queue and kills the running synthesis, and a failed line falls back to
/// the on-device voice (Edge cannot run: no network, no brain Python).
public final class EdgeSpeech: SpeechEngine {
    public let name = "edge"

    /// Synthesizes `text` (UTF-8) to MP3 bytes. Replaced in tests: never a
    /// real Process, network or audio file there. Throws when Edge TTS
    /// cannot run; the error's words are for the client log.
    public typealias Synthesize = @Sendable (String) async throws -> Data

    /// Runs the brain Python's `freefall edge-tts --voice ... --rate ...`:
    /// text in on stdin, MP3 out of stdout, on a background thread with a
    /// hard timeout. The default `Synthesize`.
    public static func brainSynthesize(command: BrainLaunch.Command, voice: String, ratePercent: Int,
                                       timeout: TimeInterval = 30, maxBytes: Int = 16 << 20) -> Synthesize {
        { text in
            try await Task.detached(priority: .userInitiated) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: command.executable)
                p.arguments = command.arguments + ["--voice", voice, "--rate", String(ratePercent)]
                let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
                p.standardInput = stdin
                p.standardOutput = stdout
                p.standardError = stderr
                // stderr drains off this thread, so a long failure message
                // can never block stdout's read.
                let errReader = Task.detached { stderr.fileHandleForReading.readDataToEndOfFile() }
                try p.run()
                try stdin.fileHandleForWriting.write(contentsOf: Data(text.utf8))
                try stdin.fileHandleForWriting.close()
                let watchdog = DispatchWorkItem { if p.isRunning { p.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                watchdog.cancel()
                let stderrData = await errReader.value
                if data.count > maxBytes { throw Error.tooLarge }
                if p.terminationStatus != 0 {
                    let message = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw Error.tool(p.terminationStatus, plainWords(message))
                }
                return data
            }.value
        }
    }

    /// The tool's stderr as a few plain words (the `error:` line the CLI
    /// writes, or the last line): no paths, no Python detail.
    static func plainWords(_ message: String) -> String {
        let lines = message.split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let chosen = lines.first(where: { $0.contains("error:") }) ?? lines.last ?? ""
        let words = chosen.split(separator: " ").prefix(12).joined(separator: " ")
        return words.isEmpty ? "the edge-tts tool failed" : words
    }

    public enum Error: Swift.Error {
        case tooLarge
        case noAudio
        case tool(Int32, String)
        case timeout
        /// The line was stopped while it played; no message is logged.
        case stopped
    }

    /// Plays whole MP3 files. Replaced in tests (no audio hardware).
    public protocol Player: AnyObject {
        func play(_ mp3: Data) -> Bool
        func stop()
        var finished: Bool { get }
    }

    /// AVAudioPlayer over the MP3 bytes: created and started on the main
    /// thread, polled through `finished`.
    public final class AVPlayer: Player {
        var audio: AVAudioPlayer?
        public init() {}
        public func play(_ mp3: Data) -> Bool {
            guard let a = try? AVAudioPlayer(data: mp3) else { return false }
            a.prepareToPlay()
            a.play()
            audio = a
            return true
        }
        public func stop() { audio?.stop(); audio = nil }
        public var finished: Bool { audio?.isPlaying != true }
    }

    let voice: String
    let rate: Double
    let fallback: SpeechEngine?
    let synthesize: Synthesize
    let makePlayer: () -> Player
    /// Plain-words errors (never a path), for the client log.
    public var onError: ((String) -> Void)?

    private let lock = NSLock()
    private var queue: [String] = []
    private var worker: Task<Void, Never>?
    private var generation = 0
    private var player: Player?

    public convenience init(voice: String, rate: Double = 0.5, fallback: SpeechEngine? = nil,
                            tool: (() throws -> BrainLaunch.Command)? = nil) {
        var command: BrainLaunch.Command?
        if let tool {
            command = try? tool()
        } else {
            command = try? BrainProcess.tool(["edge-tts"])
        }
        if let command {
            self.init(voice: voice, rate: rate, fallback: fallback,
                      synthesize: Self.brainSynthesize(command: command, voice: voice,
                                                       ratePercent: SpeechSettings.edgeRatePercent(rate)))
        } else {
            self.init(voice: voice, rate: rate, fallback: fallback,
                      synthesize: { _ in throw Error.tool(1, "no brain Python for Edge TTS") })
        }
    }

    /// The full initializer (tests): any synthesizer, any player factory.
    public init(voice: String, rate: Double = 0.5, fallback: SpeechEngine? = nil,
                synthesize: @escaping Synthesize, makePlayer: @escaping () -> Player = { AVPlayer() }) {
        self.voice = voice
        self.rate = rate
        self.fallback = fallback
        self.synthesize = synthesize
        self.makePlayer = makePlayer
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
        lock.lock()
        generation += 1
        queue.removeAll()
        worker?.cancel()
        worker = nil
        let p = player
        player = nil
        lock.unlock()
        // The player must stop on the thread that created it (main): hop
        // over when `stop` came from another queue.
        if Thread.isMainThread { p?.stop() } else { DispatchQueue.main.async { p?.stop() } }
        fallback?.stop()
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

    /// One line at a time: synthesize the whole MP3, play it to the end,
    /// then take the next queued line. A stopped line leaves at once; a
    /// failed line (Edge cannot run) falls back to the on-device voice.
    func drain(_ gen: Int) async {
        while let text = next(gen) {
            guard current(gen) else { return }
            do {
                let mp3 = try await synthesize(text)
                guard current(gen) else { return }
                guard !mp3.isEmpty else { throw Error.noAudio }
                try await playLine(mp3, gen)
            } catch {
                guard current(gen) else { return }
                onError?("Edge TTS voice failed: \(Self.describe(error)); using the on-device voice")
                fallback?.speak(text)
            }
        }
    }

    /// Hands `mp3` to a player and waits it out, on the main thread (the
    /// player must be created and started there). Throws when the line was
    /// stopped or the player refused the audio, so the loop falls back
    /// instead of silently dropping the line.
    private func playLine(_ mp3: Data, _ gen: Int) async throws {
        let p: Player = try await MainActor.run {
            guard current(gen) else { throw Error.stopped }
            let p = makePlayer()
            lock.lock()
            if gen == generation { player = p } else { lock.unlock(); throw Error.stopped }
            lock.unlock()
            guard p.play(mp3) else { throw Error.noAudio }
            return p
        }
        while !(await MainActor.run { p.finished }) {
            guard current(gen) else { await MainActor.run { p.stop() }; return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    static func describe(_ error: Swift.Error) -> String {
        switch error as? Error {
        case .tooLarge: return "the audio was too large"
        case .noAudio: return "no audio came back"
        case .tool(_, let words): return words
        case .timeout: return "it did not answer in time"
        case .stopped: return "stopped"
        case nil: return (error as? CancellationError) != nil ? "cancelled" : "error"
        }
    }
}
