"""Task 7: setup client / both — DMG verify, local build, Keychain over stdin, defaults."""

from __future__ import annotations

import os
from pathlib import Path
from types import SimpleNamespace
from typing import TYPE_CHECKING, cast

import pytest

from wispralt.accounts.service import hash_token
from wispralt.accounts.store import AccountStore
from wispralt.cli import client
from wispralt.cli.paths import Paths
from wispralt.cli.system import CliError
from wispralt.database import Database

from .conftest import FakeRunner, make_app

if TYPE_CHECKING:
    from wispralt.cli.paths import Ctx

    from .conftest import CliFn, FakeHub


def _dmg(tmp_path: Path, runner: FakeRunner) -> Path:
    dmg = tmp_path / "WisprAlt-0.6.0.dmg"
    dmg.write_bytes(b"dmg")
    runner.hook(
        "hdiutil", "attach", fn=lambda argv: make_app(Path(argv[argv.index("-mountpoint") + 1]) / "WisprAlt.app", "0.6.0")
    )  # fmt: skip
    return dmg


def _building(runner: FakeRunner, clone: Path, version: str = "0.5.0") -> None:
    runner.hook(
        "bash", fn=lambda _argv: make_app(clone / "client" / "build" / "WisprAlt.app", version)
    )


def _client(cli: CliFn, *extra: str) -> tuple[int, str, str]:
    return cli("setup", "--role", "client", "--non-interactive", *extra)


def test_dmg_is_verified_then_installed(cli: CliFn, runner: FakeRunner, tmp_path: Path) -> None:
    code, out, err = _client(cli, "--dmg", str(_dmg(tmp_path, runner)))
    assert code == 0, err
    programs = [c[0] for c in runner.calls]
    order = ["hdiutil", "codesign", "spctl", "osascript", "ditto", "hdiutil", "open"]
    assert [p for p in programs if p in set(order)] == order
    attach = runner.calls[programs.index("hdiutil")]
    assert attach[:4] == ["hdiutil", "attach", "-nobrowse", "-readonly"]
    assert runner.calls[programs.index("codesign")][1:4] == ["--verify", "--deep", "--strict"]
    assert runner.calls[programs.index("spctl")][1:4] == ["-a", "-t", "exec"]
    app = Paths.resolve().app
    assert app.is_relative_to(tmp_path / "root") and client.app_version(app) == "0.6.0"
    assert "xattr" not in programs and "defaults" not in programs


def test_failed_verification_still_detaches(cli: CliFn, runner: FakeRunner, tmp_path: Path) -> None:
    runner.on("spctl", rc=3, err="rejected")
    code, _, err = _client(cli, "--dmg", str(_dmg(tmp_path, runner)))
    assert code == 1 and "spctl" in err
    assert runner.calls[-1][:2] == ["hdiutil", "detach"]
    assert not Paths.resolve().app.exists()


def test_interrupted_swap_is_restored_and_never_erased(
    cli: CliFn, runner: FakeRunner, tmp_path: Path
) -> None:
    """A crash left only ``.old``: a retry restores it and keeps it until the new app is in."""
    app = Paths.resolve().app
    old = make_app(app.with_name(f".{app.name}.old"), "0.4.0")
    runner.on("spctl", rc=3, err="rejected")  # this retry fails too, before any swap
    code, out, _ = _client(cli, "--dmg", str(_dmg(tmp_path, runner)))
    assert code == 1 and "restored" in out
    assert client.app_version(app) == "0.4.0" and not old.exists()

    runner.rules.clear()
    code, _, err = _client(cli, "--dmg", str(_dmg(tmp_path, runner)))
    assert code == 0, err
    assert client.app_version(app) == "0.6.0" and not old.exists()


def test_failed_swap_puts_the_installed_app_back(
    ctx: Ctx, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    app = make_app(ctx.paths.app, "0.5.0")
    built = make_app(tmp_path / "built" / "WisprAlt.app", "0.6.0")
    real_replace = os.replace

    def failing_replace(src: Path, dst: Path) -> None:
        if Path(src).name.endswith(".new"):
            raise OSError(28, "No space left on device")
        real_replace(src, dst)

    monkeypatch.setattr(client.os, "replace", failing_replace)
    with pytest.raises(OSError, match="No space"):
        client.install_app(ctx, built)
    assert client.app_version(app) == "0.5.0"
    assert not app.with_name(f".{app.name}.old").exists()


def test_no_dmg_builds_from_the_clone(cli: CliFn, runner: FakeRunner, clone: Path) -> None:
    _building(runner, clone)
    code, _, err = _client(cli, "--source", str(clone))
    assert code == 0, err
    assert ["bash", str(clone / "scripts" / "build-client-local.sh")] in runner.calls
    assert client.app_version(Paths.resolve().app) == "0.5.0"


def test_rerun_same_version_does_not_rebuild(cli: CliFn, runner: FakeRunner, clone: Path) -> None:
    _building(runner, clone)
    assert _client(cli, "--source", str(clone))[0] == 0
    runner.calls.clear()
    code, out, _ = _client(cli, "--source", str(clone))
    assert code == 0 and "already installed" in out
    assert not any(c[0] in {"bash", "ditto"} for c in runner.calls)
    assert _client(cli, "--source", str(clone), "--rebuild")[0] == 0
    assert any(c[0] == "bash" for c in runner.calls)


def test_no_clone_and_no_dmg(cli: CliFn, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.chdir(tmp_path)
    code, _, err = _client(cli)
    assert code == 2 and "--dmg" in err


def test_both_points_the_app_at_the_host(
    cli: CliFn, runner: FakeRunner, hub: FakeHub, clone: Path, tmp_path: Path
) -> None:
    _building(runner, clone)
    tok = tmp_path / "admin.key"
    code, _, err = cli(
        "setup", "--role", "both", "--non-interactive", "--source", str(clone),
        "--token-file", str(tok), "--no-open",
    )  # fmt: skip
    assert code == 0, err
    token = tok.read_text().strip()
    assert [
        "defaults", "write", client.DEFAULTS_DOMAIN, "serverURL", "-string", "http://127.0.0.1:8000"
    ] in runner.calls  # fmt: skip
    i = runner.calls.index(["security", "-i"])
    app = Paths.resolve().app
    assert runner.inputs[i] == (
        f"add-generic-password -U -s co.wispralt -a default -T {app} -T /usr/bin/security"
        f" -w {token}\n"
    )  # review fix: the app is trusted, so reading the key raises no Keychain prompt
    assert token not in runner.argv_text()
    assert not any(
        c[:3] == ["defaults", "write", client.DEFAULTS_DOMAIN] and "mode" in c for c in runner.calls
    )
    admin = AccountStore(Database(Paths.resolve().db_path)).lookup_key(hash_token(token))
    assert admin is not None and admin.role == "admin"
    assert "xattr" not in {c[0] for c in runner.calls}


def test_client_mode_local_is_explicit(cli: CliFn, runner: FakeRunner, clone: Path) -> None:
    _building(runner, clone)
    assert _client(cli, "--source", str(clone), "--client-mode", "local")[0] == 0
    assert ["defaults", "write", client.DEFAULTS_DOMAIN, "mode", "-string", "local"] in runner.calls
    assert ["security", "-i"] not in runner.calls  # role client: no host key to hand over


def test_security_word_quoting() -> None:
    assert client._arg("/Applications/WisprAlt.app") == "/Applications/WisprAlt.app"
    assert (
        client._arg("/Users/a b/Applications/WisprAlt.app")
        == '"/Users/a b/Applications/WisprAlt.app"'
    )
    with pytest.raises(CliError):
        client._arg('/x"y')


def test_same_version_from_another_commit_rebuilds(
    cli: CliFn, runner: FakeRunner, clone: Path
) -> None:
    """An old build with the same version (no or another stamped commit) is replaced."""
    import plistlib

    runner.on("git", "-C", str(clone), "rev-parse", "HEAD", out="abc123\n")
    _building(runner, clone)
    old = Paths.resolve().app
    make_app(old, "0.5.0")  # same version, no WisprAltSourceCommit: an older build
    code, out, _ = _client(cli, "--source", str(clone))
    assert code == 0 and "already installed" not in out
    assert any(c[0] == "bash" for c in runner.calls)
    info = old / "Contents" / "Info.plist"
    data = plistlib.loads(info.read_bytes())
    info.write_bytes(plistlib.dumps({**data, "WisprAltSourceCommit": "abc123"}))
    runner.calls.clear()
    code, out, _ = _client(cli, "--source", str(clone))
    assert code == 0 and "already installed" in out


def _ctx(runner: FakeRunner, *, rerooted: bool) -> Ctx:
    """The fields ``reset_permissions`` reads, without a real (un-rerooted) install."""
    return cast("Ctx", SimpleNamespace(runner=runner, paths=SimpleNamespace(rerooted=rerooted)))


def test_reset_clears_the_three_permissions() -> None:
    runner = FakeRunner()
    client.reset_permissions(_ctx(runner, rerooted=False))
    assert runner.calls == [
        ["tccutil", "reset", s, "co.wispralt.WisprAlt"] for s in client.TCC_SERVICES
    ]


def test_a_failed_reset_is_reported(capsys: pytest.CaptureFixture[str]) -> None:
    runner = FakeRunner()
    runner.on("tccutil", "reset", "ListenEvent", rc=1, err="No such bundle identifier")
    client.reset_permissions(_ctx(runner, rerooted=False))
    assert "could not reset ListenEvent" in capsys.readouterr().out
    assert len(runner.calls) == 3  # the other two still ran


def test_a_rerooted_install_never_resets() -> None:
    runner = FakeRunner()
    client.reset_permissions(_ctx(runner, rerooted=True))
    assert runner.calls == []


def test_only_a_rebuild_over_an_installed_app_resets(
    cli: CliFn, runner: FakeRunner, clone: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """First install: nothing was granted yet, so no reset. A rebuild over it: reset."""
    resets: list[bool] = []
    monkeypatch.setattr(client, "reset_permissions", lambda ctx: resets.append(True))
    _building(runner, clone)
    assert _client(cli, "--source", str(clone))[0] == 0
    assert resets == []
    assert _client(cli, "--source", str(clone), "--rebuild")[0] == 0
    assert resets == [True]
