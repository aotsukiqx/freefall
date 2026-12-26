"""Spoken replies through Microsoft Edge TTS (the `edge:` vendor).

The app runs `freefall edge-tts --voice <name>` with the brain's Python and
pipes the reply's text in on stdin; this module synthesizes it with
edge-tts (a websocket to Microsoft's Edge speech service, no key) and
writes the MP3 to stdout. `tts = "edge:zh-CN-XiaoxiaoNeural"` in the brain's
config file picks it; the reply's text goes to Microsoft, so the app says so
in its voice pages and the disclosure.

Nothing here reads a key, a base URL or the config file: the CLI is a pure
text-in, MP3-out tool the app can run for any configured Edge voice. Errors
are short plain lines on stderr with a non-zero exit; stdout carries only
audio bytes.
"""

from __future__ import annotations

import asyncio
import sys

# edge-tts's Communicate splits text over the 4096-byte websocket limit
# (edge_tts.constants), so one call is enough for any reply line.
DEFAULT_VOICE = "en-US-EmmaMultilingualNeural"
# The app caps a reply line at 4000 characters before it speaks it; mirror
# that guard so a runaway stdin line fails fast with a clear message.
MAX_TEXT_CHARS = 4_000


class EdgeSpeechError(RuntimeError):
    """Edge TTS cannot run or failed. The message is one plain line: no
    paths, no traceback, nothing about the text content."""


def _communicate(text: str, voice: str, rate_percent: int):
    """The edge-tts client, one function so tests can stub the dependency.

    Imported here, not at module import: a brain without the edge-tts pin
    still imports this module and reports a clear error instead of crashing
    the CLI at startup.
    """
    try:
        import edge_tts
    except ImportError:
        raise EdgeSpeechError(
            "edge-tts is not installed in this brain's Python; update Freefall or reinstall the brain"
        ) from None
    return edge_tts.Communicate(text, voice, rate=f"{rate_percent:+d}%")


async def synthesize(text: str, voice: str = DEFAULT_VOICE, rate_percent: int = 0) -> bytes:
    """The MP3 bytes for `text` spoken by `voice`. Empty text is an error:
    the caller asked for a line to speak, not silence. Network or service
    failures surface as EdgeSpeechError with a short plain reason.
    """
    if not text.strip():
        raise EdgeSpeechError("no text to speak")
    if len(text) > MAX_TEXT_CHARS:
        raise EdgeSpeechError("text is too long to speak in one line")
    chunks: list[bytes] = []
    try:
        communicate = _communicate(text, voice, rate_percent)
        async for out in communicate.stream():
            if out["type"] == "audio":
                chunks.append(out["data"])
    except EdgeSpeechError:
        raise
    except Exception as exc:  # aiohttp's client errors carry URLs, not keys
        name = type(exc).__name__
        raise EdgeSpeechError(f"Edge TTS failed ({name}); check the network and try again") from None
    if not chunks:
        raise EdgeSpeechError("Edge TTS returned no audio")
    return b"".join(chunks)


def synthesize_sync(text: str, voice: str = DEFAULT_VOICE, rate_percent: int = 0) -> bytes:
    """`synthesize` for a synchronous caller (the CLI's main path)."""
    return asyncio.run(synthesize(text, voice, rate_percent))


def _read_stdin_text() -> str:
    """The reply's text: stdin as UTF-8. A decoding error is a clear failure,
    never half a line spoken.
    """
    data = sys.stdin.buffer.read()
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        raise EdgeSpeechError("stdin is not valid UTF-8 text") from None


def cmd_edge_tts(args) -> int:
    """`freefall edge-tts --voice <voice> [--rate PERCENT]`: stdin text in,
    MP3 bytes to stdout.buffer. Logs and errors never touch stdout."""
    voice = args.voice or DEFAULT_VOICE
    try:
        text = _read_stdin_text()
        mp3 = synthesize_sync(text, voice=voice, rate_percent=args.rate)
    except EdgeSpeechError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    sys.stdout.buffer.write(mp3)
    sys.stdout.buffer.flush()
    return 0
