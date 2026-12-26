"""Voice cloud endpoints and the tts/tts_voice config fields (item 163).

An openai/openai-compatible speech base URL without a version path still
reaches /v1/audio/... (joined once, like the Anthropic Messages API), a URL
that names its path is kept, tts and tts_voice parse with their defaults, and
a mock OpenAI-compatible transcription server receives the config's key at
the /v1 path and answers with the transcript.
"""

import asyncio
import json
from email import policy
from email.parser import BytesParser

import httpx
import pytest

from freefall.audio import stt as stt_mod
from freefall.config import Config, load_config
from freefall.providers.anthropic import join_v1

RATE = 16000


@pytest.mark.parametrize(
    "base, want",
    [
        ("http://127.0.0.1:8000", "http://127.0.0.1:8000/v1/audio/transcriptions"),
        ("http://127.0.0.1:8000/", "http://127.0.0.1:8000/v1/audio/transcriptions"),
        ("http://127.0.0.1:8000/v1", "http://127.0.0.1:8000/v1/audio/transcriptions"),
        ("https://gw.example/openai/v1", "https://gw.example/openai/v1/audio/transcriptions"),
    ],
)
def test_stt_base_url_joins_v1_once(base, want):
    assert join_v1(base) + "/audio/transcriptions" == want


def test_tts_fields_default_to_the_app_defaults():
    cfg = Config()
    assert cfg.tts == "openai:gpt-4o-mini-tts"
    assert cfg.tts_voice == ""
    assert "tts" in json.dumps(cfg.public_dict())  # plain fields, not secrets


def test_tts_fields_read_from_the_config_file(tmp_path):
    path = tmp_path / "config.toml"
    path.write_text(
        'stt = "openai-compatible:whisper-1"\n'
        'tts = "openai-compatible:gpt-4o-mini-tts"\n'
        'tts_voice = "alloy"\n'
        "[base_urls]\n"
        'openai-compatible = "http://127.0.0.1:8000"\n',
        encoding="utf-8",
    )
    cfg = load_config(path)
    assert cfg.tts == "openai-compatible:gpt-4o-mini-tts"
    assert cfg.tts_voice == "alloy"
    assert cfg.stt == "openai-compatible:whisper-1"
    assert cfg.base_url("openai-compatible") == "http://127.0.0.1:8000"


def test_tts_fields_take_the_environment_through_load(monkeypatch, tmp_path):
    """FREEFALL_TTS / FREEFALL_TTS_VOICE override the file (the Config field
    loop reads every FREEFALL_<FIELD>; the home config is replaced by an
    empty temp file, so the test machine's own config is never read)."""
    empty = tmp_path / "empty.toml"
    empty.write_text("", encoding="utf-8")
    monkeypatch.setattr("freefall.config.CONFIG_PATHS", [empty])
    monkeypatch.setenv("FREEFALL_TTS", "openai-compatible:nova-tts")
    monkeypatch.setenv("FREEFALL_TTS_VOICE", "sage")
    cfg = load_config()
    assert cfg.tts == "openai-compatible:nova-tts"
    assert cfg.tts_voice == "sage"
    assert "tts" in cfg.named and "tts_voice" in cfg.named


def test_tts_fields_reject_non_strings(tmp_path):
    path = tmp_path / "config.toml"
    path.write_text("tts_voice = 3\n", encoding="utf-8")
    with pytest.raises(ValueError, match="must be a string"):
        load_config(path)


def test_mock_openai_compatible_stt_receives_the_config_key_and_path(tmp_path, monkeypatch):
    """End to end over a mock server: temp config with a plaintext key, the
    form carries the model, the URL carries /v1, the header carries the
    config's Bearer key, and the JSON answer becomes the transcript."""
    key = "sk-test-plaintext-0123456789"
    config_file = tmp_path / "config.toml"
    config_file.write_text(
        'stt = "openai-compatible:whisper-1"\n'
        "[base_urls]\n"
        'openai-compatible = "http://127.0.0.1:8000"\n'
        "[keys]\n"
        f'openai-compatible = "{key}"\n',
        encoding="utf-8",
    )
    cfg = load_config(config_file)
    assert cfg.api_key("openai-compatible") == key
    pcm = b"\x00\x00" * (RATE // 10)  # 0.1 s of silence

    seen: dict = {}

    def handler(req: httpx.Request) -> httpx.Response:
        seen["url"] = str(req.url)
        seen["auth"] = req.headers.get("authorization")
        header = f"Content-Type: {req.headers['content-type']}\r\n\r\n".encode("ascii")
        parts = BytesParser(policy=policy.default).parsebytes(header + req.content)
        fields = {p.get_param("name", header="content-disposition"): p for p in parts.iter_parts()}
        seen["model"] = fields["model"].get_payload(decode=True).decode()
        seen["file"] = fields["file"].get_payload(decode=True)
        return httpx.Response(200, json={"text": " hello from the mock "})

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as mock_client:
            monkeypatch.setattr(stt_mod, "client", lambda _: mock_client)
            rec = stt_mod.make_stt(cfg.stt, cfg)
            return await rec.transcribe(pcm, RATE)

    text = asyncio.run(run())
    assert text == "hello from the mock"
    assert seen["url"] == "http://127.0.0.1:8000/v1/audio/transcriptions"
    assert seen["auth"] == f"Bearer {key}"
    assert seen["model"] == "whisper-1"
    assert seen["file"] == stt_mod.pcm_to_wav(pcm, RATE)
    assert key not in json.dumps(cfg.public_dict())  # the key never leaves [keys]


def test_plaintext_stt_key_beats_the_environment(tmp_path, monkeypatch):
    monkeypatch.setenv("OPENAI_COMPATIBLE_API_KEY", "from-env")
    path = tmp_path / "config.toml"
    path.write_text('[keys]\nopenai-compatible = "sk-test-config-wins"\n', encoding="utf-8")
    cfg = load_config(path)
    assert cfg.api_key("openai-compatible") == "sk-test-config-wins"
    assert cfg.api_key_source("openai-compatible") == "config.toml [keys]"


def test_an_openai_base_url_reaches_the_v1_transcriptions(monkeypatch):
    """openai:<model> against a gateway root: /v1 joined once, config key."""
    monkeypatch.delenv("OPENAI_API_KEY", raising=False)
    monkeypatch.setenv("FREEFALL_OPENAI_BASE_URL", "https://gw.example")
    monkeypatch.setenv("OPENAI_API_KEY", "test-key")
    seen: dict = {}

    def handler(req: httpx.Request) -> httpx.Response:
        seen["url"] = str(req.url)
        return httpx.Response(200, json={"text": "hi"})

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as mock_client:
            monkeypatch.setattr(stt_mod, "client", lambda _: mock_client)
            cfg = Config(stt="openai:whisper-1")
            rec = stt_mod.make_stt(cfg.stt, cfg)
            return await rec.transcribe(b"\x00\x00" * 32, RATE)

    assert asyncio.run(run()) == "hi"
    assert seen["url"] == "https://gw.example/v1/audio/transcriptions"
