"""Edge TTS spoken replies (the `edge:` vendor): synthesis, CLI, deps.

`edge_tts.Communicate` is stubbed everywhere: no test touches the network.
The CLI contract the app relies on: UTF-8 text in on stdin, MP3 bytes only
on stdout, a plain error line on stderr and a non-zero exit on failure.
"""

import asyncio
import json
import sys

import pytest

from freefall.audio import edge_speech
from freefall.cli import build_parser, main
from freefall.config import Config, load_config


class FakeStream:
    """What edge_tts.Communicate.stream() yields: metadata, then audio."""

    def __init__(self, chunks):
        self.chunks = chunks
        self.calls = []

    async def __call__(self):
        for c in self.chunks:
            yield c


class FakeCommunicate:
    """The audio stream a real Communicate yields."""

    def __init__(self, text, voice, rate="+0%"):
        self.text, self.voice, self.rate = text, voice, rate
        self.stream = FakeStream(
            [
                {"type": "audio", "data": b"MP3-"},
                {"type": "WordBoundary", "data": {}},
                {"type": "audio", "data": b"DATA"},
            ]
        )


class RecordEdge:
    """`_communicate` stand-in: records the Communicate it builds with the
    formatted signed percent, so a test sees what the real dependency gets."""

    last = None

    def __call__(self, text, voice, rate_percent):
        last = FakeCommunicate(text, voice, rate=f"{rate_percent:+d}%")
        RecordEdge.last = last
        return last


@pytest.fixture
def fake_edge(monkeypatch):
    recorder = RecordEdge()
    monkeypatch.setattr(edge_speech, "_communicate", recorder)
    return recorder


def test_synthesize_joins_the_audio_chunks_and_passes_the_voice(fake_edge):
    mp3 = asyncio.run(edge_speech.synthesize("你好", voice="zh-CN-XiaoxiaoNeural", rate_percent=20))
    assert mp3 == b"MP3-DATA"  # only audio blocks, boundaries dropped, in order
    assert RecordEdge.last.text == "你好"
    assert RecordEdge.last.voice == "zh-CN-XiaoxiaoNeural"
    assert RecordEdge.last.rate == "+20%"  # the signed percent edge-tts expects


def test_rate_zero_is_a_neutral_signed_percent(fake_edge):
    asyncio.run(edge_speech.synthesize("hi"))
    assert RecordEdge.last.rate == "+0%"
    assert RecordEdge.last.voice == edge_speech.DEFAULT_VOICE


def test_empty_text_is_a_clear_error(fake_edge):
    with pytest.raises(edge_speech.EdgeSpeechError, match="no text to speak"):
        asyncio.run(edge_speech.synthesize("   \n"))


def test_too_long_text_is_refused_before_the_network(fake_edge):
    RecordEdge.last = None
    with pytest.raises(edge_speech.EdgeSpeechError, match="too long"):
        asyncio.run(edge_speech.synthesize("x" * (edge_speech.MAX_TEXT_CHARS + 1)))
    assert RecordEdge.last is None  # refused before Communicate is built


def test_a_network_failure_is_one_plain_line(fake_edge, monkeypatch):
    class Boom:
        def __init__(self, *a):
            pass

        async def stream(self):
            raise TimeoutError("https://speech.platform.bing.com and more detail")
            yield  # pragma: no cover

    monkeypatch.setattr(edge_speech, "_communicate", Boom)
    with pytest.raises(edge_speech.EdgeSpeechError) as exc:
        asyncio.run(edge_speech.synthesize("hello"))
    assert "TimeoutError" in str(exc.value)
    assert "bing.com" not in str(exc.value) and "https" not in str(exc.value)


def test_a_missing_dependency_names_the_fix(monkeypatch):
    import builtins

    real_import = builtins.__import__

    def no_edge(name, *a, **k):
        if name == "edge_tts":
            raise ImportError("No module named 'edge_tts'")
        return real_import(name, *a, **k)

    monkeypatch.setattr(builtins, "__import__", no_edge)
    with pytest.raises(edge_speech.EdgeSpeechError, match="edge-tts is not installed"):
        asyncio.run(edge_speech.synthesize("hello"))


def test_no_audio_is_an_error_not_silence(monkeypatch):
    class Empty:
        def __init__(self, *a):
            pass

        async def stream(self):
            if False:
                yield

    monkeypatch.setattr(edge_speech, "_communicate", Empty)
    with pytest.raises(edge_speech.EdgeSpeechError, match="no audio"):
        asyncio.run(edge_speech.synthesize("hello"))


def test_the_config_reads_the_edge_spec(tmp_path, monkeypatch):
    """`tts = "edge:<voice>"` is a plain config string: typed, overridable,
    and parsed by the app side (VoiceConfig). The brain keeps its defaults."""
    path = tmp_path / "config.toml"
    path.write_text('tts = "edge:zh-CN-XiaoxiaoNeural"\ntts_voice = "zh-CN-YunxiNeural"\n', encoding="utf-8")
    cfg = load_config(path)
    assert cfg.tts == "edge:zh-CN-XiaoxiaoNeural"
    assert cfg.tts_voice == "zh-CN-YunxiNeural"
    assert cfg.stt == "openai:gpt-4o-mini-transcribe"  # stt untouched
    empty = tmp_path / "empty.toml"
    empty.write_text("", encoding="utf-8")
    monkeypatch.setattr("freefall.config.CONFIG_PATHS", [empty])
    monkeypatch.setenv("FREEFALL_TTS", "edge:zh-CN-YunjianNeural")
    monkeypatch.delenv("FREEFALL_TTS_VOICE", raising=False)
    cfg2 = load_config()
    assert cfg2.tts == "edge:zh-CN-YunjianNeural"
    assert json.dumps(Config().public_dict())  # plain fields stay serializable


def test_the_cli_parser_takes_voice_and_rate():
    args = build_parser().parse_args(["edge-tts", "--voice", "zh-CN-XiaoxiaoNeural", "--rate", "-25"])
    assert args.voice == "zh-CN-XiaoxiaoNeural" and args.rate == -25
    args = build_parser().parse_args(["edge-tts"])
    assert args.voice is None and args.rate == 0


def test_the_cli_writes_mp3_to_stdout_and_nothing_else(fake_edge, monkeypatch, capsys):
    monkeypatch.setattr(sys, "stdin", None)
    import io

    monkeypatch.setattr(sys, "stdin", type("S", (), {"buffer": io.BytesIO("中午吃什么".encode())})())
    code = main(["edge-tts", "--voice", "zh-CN-XiaoxiaoNeural", "--rate", "10"])
    assert code == 0
    out = capsys.readouterr()
    assert out.out == "MP3-DATA"  # audio bytes only: no logs, no JSON
    assert out.err == ""
    assert RecordEdge.last.text == "中午吃什么"
    assert RecordEdge.last.rate == "+10%"


def test_the_cli_fails_with_a_plain_stderr_line(monkeypatch, capsys):
    import io

    monkeypatch.setattr(sys, "stdin", type("S", (), {"buffer": io.BytesIO(b"")})())
    code = main(["edge-tts"])
    assert code == 1
    out = capsys.readouterr()
    assert out.out == ""
    assert "no text to speak" in out.err


def test_the_cli_reports_invalid_utf8(monkeypatch, capsys):
    import io

    monkeypatch.setattr(sys, "stdin", type("S", (), {"buffer": io.BytesIO(b"\xff\xfe bad")})())
    code = main(["edge-tts"])
    assert code == 1
    assert "UTF-8" in capsys.readouterr().err


def test_the_pinned_dependency_is_in_the_brain_lock():
    """edge-tts and every transitive pin sit in the hashed lock the DMG
    installs, so the app's `edge-tts` tool exists in a bundled brain."""
    import pathlib

    lock = pathlib.Path(__file__).resolve().parents[1] / "scripts" / "brain-lock.txt"
    assert "edge-tts==7.4.3" in lock.read_text(encoding="utf-8")
    assert "aiohttp==3.14.5" in lock.read_text(encoding="utf-8")
