"""Plaintext keys under [keys] (item 161): a value that reads as an
environment variable name still names the environment, anything else is the
key itself, the file's key wins over an app-injected environment key, and the
value never surfaces in public_dict, doctor lines, serve notes or redacted
errors."""

import json

import pytest

from freefall.config import Config, load_config
from freefall.redact import redact_provider_text

KEY = "sk-fake-plaintext-0123456789abcdef"


@pytest.fixture
def clean_env(monkeypatch):
    monkeypatch.delenv("ANTHROPIC_API_KEY", raising=False)
    monkeypatch.delenv("CLAUDE_API_KEY", raising=False)


def write_config(tmp_path, text):
    path = tmp_path / "config.toml"
    path.write_text(text, encoding="utf-8")
    return path


def test_a_plaintext_key_is_used_directly(tmp_path, clean_env):
    cfg = load_config(write_config(tmp_path, f'[keys]\nanthropic = "{KEY}"\n'))
    assert cfg.api_key("anthropic") == KEY
    assert cfg.api_key_source("anthropic") == "config.toml [keys]"


def test_an_env_var_name_still_names_the_environment(tmp_path, monkeypatch):
    monkeypatch.setenv("MY_CLAUDE_KEY", "from-env")
    cfg = load_config(write_config(tmp_path, '[keys]\nanthropic = "MY_CLAUDE_KEY"\n'))
    assert cfg.api_key("anthropic") == "from-env"
    assert cfg.api_key_source("anthropic") == "MY_CLAUDE_KEY"


def test_the_config_key_beats_the_same_env_var(tmp_path, monkeypatch):
    monkeypatch.setenv("ANTHROPIC_API_KEY", "from-env")
    cfg = load_config(write_config(tmp_path, f'[keys]\nanthropic = "{KEY}"\n'))
    assert cfg.api_key("anthropic") == KEY
    assert cfg.api_key_source("anthropic") == "config.toml [keys]"


def test_a_lowercase_name_is_a_key_not_a_variable(tmp_path, clean_env):
    cfg = load_config(write_config(tmp_path, '[keys]\nanthropic = "my_lower_key_1"\n'))
    assert cfg.api_key("anthropic") == "my_lower_key_1"


def test_the_key_is_absent_from_public_dict_and_scrubbed(tmp_path, clean_env):
    cfg = load_config(write_config(tmp_path, f'[keys]\nanthropic = "{KEY}"\n'))
    assert KEY not in json.dumps(cfg.public_dict())
    assert redact_provider_text(f"bad request key={KEY}") == "bad request key=[redacted]"


def test_doctor_and_serve_lines_name_the_source_never_the_value(tmp_path, clean_env):
    from freefall.cli import serve_notes

    cfg = load_config(
        write_config(
            tmp_path, f'provider = "anthropic:claude-sonnet-5-5"\ndecider = "local"\n[keys]\nanthropic = "{KEY}"\n'
        )
    )
    notes = serve_notes(cfg)
    assert any(n.startswith("model anthropic:claude-sonnet-5-5 uses its key from config.toml [keys]") for n in notes)
    assert all(KEY not in n for n in notes)


def test_key_env_still_sets_a_variable(tmp_path, clean_env):
    """--key-env keeps its contract: a name, not a value."""
    from freefall.cli import _apply_key_envs

    cfg = Config()
    _apply_key_envs(cfg, ["anthropic=OTHER_CLAUDE_KEY"])
    assert cfg.key_envs["anthropic"][0] == "OTHER_CLAUDE_KEY"
    assert cfg.key_values == {} and cfg.api_key_source("anthropic") is None


def test_keys_table_fails_loudly_on_a_non_string(tmp_path):
    with pytest.raises(ValueError, match="table of strings"):
        load_config(write_config(tmp_path, "[keys]\nanthropic = 42\n"))


def test_setting_an_env_name_after_a_plaintext_key_in_one_table(tmp_path, monkeypatch):
    """Two vendors in one [keys] table: the plaintext key and the env name
    keep their own meanings (TOML itself refuses a duplicated key)."""
    monkeypatch.setenv("OTHER_CLAUDE_KEY", "from-env")
    cfg = load_config(write_config(tmp_path, f'[keys]\nopenai = "{KEY}"\nanthropic = "OTHER_CLAUDE_KEY"\n'))
    assert cfg.api_key("openai") == KEY
    assert cfg.api_key("anthropic") == "from-env"
