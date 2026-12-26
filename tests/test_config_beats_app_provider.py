"""The user's config wins over the app's model choice when the config is a
self-contained setup (provider + its keys, item 161): the app's
`--app-provider` must not swap the model (and never supplies the key the
config rides on), on any service. Without keys in the file the old rule
stands: the app's choice is kept on another service."""

from freefall.config import load_config

KEY = "sk-fake-plaintext-0123456789abcdef"


def config_file(tmp_path, text):
    path = tmp_path / "config.toml"
    path.write_text(text, encoding="utf-8")
    return path


def test_config_with_keys_beats_the_app_choice_on_another_service(tmp_path):
    cfg = load_config(
        config_file(
            tmp_path,
            f'provider = "anthropic:claude-sonnet-5-5"\ndecider = "local"\n[keys]\nanthropic = "{KEY}"\n',
        ),
        app_provider="ollama:qwen2.5vl:7b",
    )
    assert cfg.provider == "anthropic:claude-sonnet-5-5"
    assert "with its own keys" in cfg.provider_note
    assert cfg.key_values["anthropic"] == KEY


def test_same_service_still_wins_without_keys(tmp_path):
    cfg = load_config(
        config_file(tmp_path, 'provider = "anthropic:claude-sonnet-5-5"\n'),
        app_provider="anthropic:claude-haiku-5-5",
    )
    assert cfg.provider == "anthropic:claude-sonnet-5-5"


def test_env_name_keys_do_not_make_the_config_win(tmp_path):
    cfg = load_config(
        config_file(tmp_path, 'provider = "anthropic:claude-sonnet-5-5"\n[keys]\nanthropic = "ANTHROPIC_API_KEY"\n'),
        app_provider="ollama:qwen2.5vl:7b",
    )
    assert cfg.provider == "ollama:qwen2.5vl:7b"
    assert not cfg.key_values


def test_a_key_for_another_vendor_does_not_make_the_config_win(tmp_path):
    cfg = load_config(
        config_file(tmp_path, f'provider = "anthropic:claude-sonnet-5-5"\n[keys]\nopenai = "{KEY}"\n'),
        app_provider="ollama:qwen2.5vl:7b",
    )
    assert cfg.provider == "ollama:qwen2.5vl:7b"


def test_no_config_provider_still_uses_the_app_choice(tmp_path):
    cfg = load_config(config_file(tmp_path, f'[keys]\nanthropic = "{KEY}"\n'), app_provider="ollama:q")
    assert cfg.provider == "ollama:q"


def test_explicit_provider_flag_wins_over_both(tmp_path):
    cfg = load_config(
        config_file(tmp_path, f'provider = "anthropic:a"\n[keys]\nanthropic = "{KEY}"\n'),
        {"provider": "anthropic:b"},
        app_provider="ollama:q",
    )
    assert cfg.provider == "anthropic:b" and not cfg.provider_note
