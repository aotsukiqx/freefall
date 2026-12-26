"""A custom Anthropic base URL without a version path still reaches
/v1/messages (item 161): /v1 is joined once, a URL that already ends in /v1
is kept, and a gateway path is not broken."""

import pytest

from freefall.providers.anthropic import messages_url


@pytest.mark.parametrize(
    "base, want",
    [
        ("https://1ap.example.top", "https://1ap.example.top/v1/messages"),
        ("https://1ap.example.top/", "https://1ap.example.top/v1/messages"),
        ("https://1ap.example.top/v1", "https://1ap.example.top/v1/messages"),
        ("https://1ap.example.top/v1/", "https://1ap.example.top/v1/messages"),
        ("http://127.0.0.1:8000", "http://127.0.0.1:8000/v1/messages"),
        ("https://gw.example/anthropic/v1", "https://gw.example/anthropic/v1/messages"),
    ],
)
def test_messages_url_joins_v1_once(base, want):
    assert messages_url(base) == want


def test_messages_url_drops_a_query(base="https://gw.example?x=1"):
    assert messages_url(base) == "https://gw.example/v1/messages"
