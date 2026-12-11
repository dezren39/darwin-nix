"""Tests for run_nixfmt's exit-status handling (#2457).

A nixfmt that runs and exits nonzero must never be silently ignored:
the failure (with nixfmt's stderr and the file name) is reported and
the run aborts via NixfmtError. A nixfmt that cannot be launched at
all keeps the historical warning-only behaviour.
"""

import os
import stat
import sys

import pytest

import flake_tidy


def _write_stub(tmp_path, body):
    stub = tmp_path / "nixfmt"
    stub.write_text(body)
    stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
    return stub


def _flake_dir(tmp_path):
    d = tmp_path / "flake"
    d.mkdir()
    (d / "flake.nix").write_text("{ }\n")
    return d


def test_nixfmt_nonzero_exit_raises_and_reports(tmp_path, monkeypatch, capsys):
    """Oracle: a nixfmt stub exiting 1 makes run_nixfmt raise
    NixfmtError, and stderr names the file and carries the stub's
    own stderr text."""
    _write_stub(
        tmp_path,
        "#!/bin/sh\necho 'stub nixfmt: parse error near line 1' >&2\nexit 1\n",
    )
    monkeypatch.setenv("PATH", str(tmp_path))
    flake_dir = _flake_dir(tmp_path)
    with pytest.raises(flake_tidy.NixfmtError):
        flake_tidy.run_nixfmt(str(flake_dir))
    err = capsys.readouterr().err
    assert "flake.nix" in err
    assert "stub nixfmt: parse error near line 1" in err


def test_nixfmt_zero_exit_is_quiet(tmp_path, monkeypatch, capsys):
    """Oracle: a nixfmt stub exiting 0 raises nothing and prints no
    error or warning."""
    _write_stub(tmp_path, "#!/bin/sh\nexit 0\n")
    monkeypatch.setenv("PATH", str(tmp_path))
    flake_dir = _flake_dir(tmp_path)
    flake_tidy.run_nixfmt(str(flake_dir))
    captured = capsys.readouterr()
    assert "error" not in captured.err
    assert "warning" not in captured.err


def test_nixfmt_not_found_stays_a_warning(tmp_path, capsys):
    """Oracle: with no nixfmt on PATH at all, run_nixfmt keeps the
    pre-#2457 behaviour: a warning on stderr and no exception."""
    empty = tmp_path / "empty-bin"
    empty.mkdir()
    old_path = os.environ.get("PATH", "")
    os.environ["PATH"] = str(empty)
    try:
        flake_dir = _flake_dir(tmp_path)
        flake_tidy.run_nixfmt(str(flake_dir))
    finally:
        os.environ["PATH"] = old_path
    err = capsys.readouterr().err
    assert "warning: nixfmt failed" in err


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v"]))
