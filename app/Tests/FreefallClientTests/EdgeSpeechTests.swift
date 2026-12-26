import Foundation
import FreefallCore
import Testing
@testable import FreefallClient

/// The Edge TTS engine (item 164): rate mapping, queue order, stop, and the
/// fallback when Edge cannot run. Everything is injected — a stub
/// synthesizer and a stub player — so no test starts a Process, touches the
/// network or plays audio.
@Suite struct EdgeSpeechTests {
    /// A player that finishes when told (or immediately).
    final class StubPlayer: EdgeSpeech.Player {
        let name: String
        private(set) var played: [Data] = []
        private(set) var stoppedCount = 0
        var autoFinish: Bool
        /// true: play() records the attempt but refuses the audio, as
        /// AVAudioPlayer(data:) does for bytes it cannot decode.
        var refuses: Bool
        var onPlay: ((Data) -> Void)?

        init(name: String = "p", autoFinish: Bool = true, refuses: Bool = false) {
            self.name = name
            self.autoFinish = autoFinish
            self.refuses = refuses
        }

        func play(_ mp3: Data) -> Bool {
            played.append(mp3)
            onPlay?(mp3)
            return !refuses
        }

        func stop() { stoppedCount += 1; autoFinish = true }

        var finished: Bool { autoFinish }

        var audioCount: Int { played.count }
    }

    /// A synthesizer stub: records its lines, returns canned MP3, can fail.
    final class StubSynth: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var lines: [String] = []
        var error: Error?
        let chunk: Data

        init(chunk: Data = Data("MP3".utf8), error: Error? = nil) {
            self.chunk = chunk
            self.error = error
        }

        func call(_ text: String) async throws -> Data {
            lock.lock()
            lines.append(text)
            let err = error
            lock.unlock()
            if let err { throw err }
            return chunk
        }

        var recorded: [String] {
            lock.lock(); defer { lock.unlock() }
            return lines
        }
    }

    func engine(_ synth: StubSynth, player: StubPlayer, fallback: SpeechEngine? = nil,
                onError: ((String) -> Void)? = nil) -> EdgeSpeech {
        let e = EdgeSpeech(voice: "zh-CN-XiaoxiaoNeural", rate: 0.5, fallback: fallback,
                           synthesize: { try await synth.call($0) },
                           makePlayer: { player })
        e.onError = onError
        return e
    }

    @Test func rateMapsToTheSignedPercent() {
        #expect(SpeechSettings.edgeRatePercent(0.5) == 0)
        #expect(SpeechSettings.edgeRatePercent(0) == -100)
        #expect(SpeechSettings.edgeRatePercent(1) == 100)
        #expect(SpeechSettings.edgeRatePercent(0.25) == -50)
        #expect(SpeechSettings.edgeRatePercent(0.75) == 50)
        #expect(SpeechSettings.edgeRatePercent(-3) == -100)  // clamped
        #expect(SpeechSettings.edgeRatePercent(9) == 100)
    }

    @Test func linesPlayInOrderThroughOnePlayer() async throws {
        let synth = StubSynth()
        let player = StubPlayer()
        let e = engine(synth, player: player)
        e.speak("第一句")
        e.speak("second line")
        e.speak("third")
        // Wait for the queue to drain (players finish immediately).
        for _ in 0..<100 { if player.audioCount >= 3 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(synth.recorded == ["第一句", "second line", "third"])
        #expect(player.audioCount == 3)
    }

    @Test func emptyLinesAreSkippedNotSpoken() async throws {
        let synth = StubSynth()
        let player = StubPlayer()
        let e = engine(synth, player: player)
        e.speak("   ")   // trimmed away: nothing is queued
        e.speak("real")  // queued and spoken
        for _ in 0..<100 { if player.audioCount >= 1 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(synth.recorded == ["real"])
        #expect(player.audioCount == 1)
    }

    @Test func stopDropsTheQueueAndStopsThePlayer() async throws {
        let synth = StubSynth()
        let player = StubPlayer()
        player.autoFinish = false  // the first line plays forever until stopped
        let e = engine(synth, player: player)
        e.speak("one")
        for _ in 0..<100 { if player.audioCount >= 1 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        e.speak("two")
        e.stop()
        for _ in 0..<100 { if player.stoppedCount >= 1 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(player.stoppedCount >= 1)
        // Give a would-be second line no chance to sneak in.
        try await Task.sleep(nanoseconds: 150_000_000)
        let played = synth.recorded
        #expect(played.count == 1)  // "two" never synthesized
    }

    @Test func aFailedLineFallsBackToTheMacVoice() async throws {
        let synth = StubSynth(error: EdgeSpeech.Error.tool(1, "no brain Python for Edge TTS"))
        let player = StubPlayer()
        let local = SystemSpeech()
        let e = engine(synth, player: player, fallback: local)
        e.speak("hello")
        for _ in 0..<100 { if player.audioCount >= 1 { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(player.audioCount == 0)
    }

    @Test func anErrorIsPlainWordsWithoutPaths() {
        #expect(EdgeSpeech.describe(EdgeSpeech.Error.tool(1, "error: edge-tts failed (/usr/bin/python3)")) == "error: edge-tts failed (/usr/bin/python3)")
        #expect(EdgeSpeech.describe(EdgeSpeech.Error.noAudio) == "no audio came back")
        #expect(EdgeSpeech.describe(EdgeSpeech.Error.tooLarge) == "the audio was too large")
    }

    @Test func plainWordsTrimsToOneShortLine() {
        // The CLI's `error:` line is the one plain sentence kept (last line
        // otherwise, as a traceback's tail is its own error line).
        #expect(EdgeSpeech.plainWords("error: no text to speak\nTraceback (most recent call last)\n  long detail") == "error: no text to speak")
        #expect(EdgeSpeech.plainWords("first line\nerror: Edge TTS failed (TimeoutError); check the network") == "error: Edge TTS failed (TimeoutError); check the network")
        #expect(EdgeSpeech.plainWords("") == "the edge-tts tool failed")
        #expect(EdgeSpeech.plainWords("only\nline") == "line")
    }

    /// The real command builder: voice and rate are arguments, the tool is
    /// the brain's `freefall edge-tts`. Only its shape is asserted here; no
    /// process is started.
    @Test func makePicksEdgeSpeechForAnEdgeEndpoint() throws {
        let s = SpeechSettings(enabled: true, engine: .openai, rate: 0.5)
        let engine = try #require(Speech.make(s, endpoint: .edge("zh-CN-XiaoxiaoNeural")) as? EdgeSpeech)
        #expect(engine.name == "edge")
        // Disabled voice: nil as before; system engine: SystemSpeech.
        #expect(Speech.make(SpeechSettings(enabled: false, engine: .openai), endpoint: .edge("v")) == nil)
        #expect(Speech.make(SpeechSettings(enabled: true, engine: .system), endpoint: .edge("v")) is SystemSpeech)
    }

    @Test func aSynthesizerFailureIsReportedThroughOnError() async throws {
        let synth = StubSynth(error: EdgeSpeech.Error.noAudio)
        let player = StubPlayer()
        var message = ""
        let e = engine(synth, player: player, fallback: SystemSpeech()) { message = $0 }
        e.speak("x")
        for _ in 0..<100 { if !message.isEmpty { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(message.contains("no audio came back"))
        #expect(message.contains("on-device voice"))
    }

    /// The Settings picker's voice wins over the config's (fix: Speech.make
    /// used to ignore SpeechSettings.voice on the edge branch).
    @Test func aSettingsVoiceWinsOverTheEdgeEndpointVoice() throws {
        let e = try #require(Speech.make(
            SpeechSettings(enabled: true, engine: .openai, voice: "zh-CN-YunxiNeural"),
            endpoint: .edge("zh-CN-XiaoxiaoNeural")) as? EdgeSpeech)
        #expect(e.voice == "zh-CN-YunxiNeural")
    }

    @Test func anEmptyOrBlankSettingsVoiceFallsBackToTheEndpointVoice() throws {
        let blank = try #require(Speech.make(
            SpeechSettings(enabled: true, engine: .openai, voice: "   "),
            endpoint: .edge("zh-CN-XiaoxiaoNeural")) as? EdgeSpeech)
        #expect(blank.voice == "zh-CN-XiaoxiaoNeural")
        let none = try #require(Speech.make(
            SpeechSettings(enabled: true, engine: .openai),
            endpoint: .edge("zh-CN-XiaoxiaoNeural")) as? EdgeSpeech)
        #expect(none.voice == "zh-CN-XiaoxiaoNeural")
    }

    /// A player that refuses the audio must not drop the line silently:
    /// onError fires and the on-device fallback speaks (fix: playLine used
    /// to ignore Player.play's false).
    @Test func aPlayerThatRefusesTheAudioFallsBack() async throws {
        let synth = StubSynth()
        let player = StubPlayer()
        player.refuses = true
        let local = SystemSpeech()
        var message = ""
        let e = EdgeSpeech(voice: "zh-CN-XiaoxiaoNeural", rate: 0.5, fallback: local,
                           synthesize: { try await synth.call($0) }, makePlayer: { player })
        e.onError = { message = $0 }
        e.speak("hello")
        for _ in 0..<100 { if !message.isEmpty { break }; try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(message.contains("no audio came back"))
        #expect(message.contains("on-device voice"))
    }
}
