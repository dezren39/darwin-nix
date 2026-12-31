#!/usr/bin/env python3
"""Focused tests for scripts/sidepulse-led-demo.py launchctl and signal handling (#2081).

The demo script imports sidepulse.compose, which lives in the external
sidepulse source, so this harness stubs that module before loading the
real script by path, then drives launchctl()/restart_status_bar()/main()
with mocked subprocess.run outcomes. Hardware-free and deterministic.

Run: python3 scripts/sidepulse-led-demo.test.py  (exit 0 = all passed)
"""

import contextlib
import dataclasses
import importlib.util
import io
import os
import subprocess
import sys
import tempfile
import types
from pathlib import Path
from unittest import mock

HERE = Path(os.path.dirname(os.path.abspath(__file__)))


def _stub_compose() -> None:
    pkg = types.ModuleType("sidepulse")
    compose = types.ModuleType("sidepulse.compose")
    compose.TIER_DEMAND = "demand"
    compose.SIGNALS = {}
    compose.SIGNAL_COLORS = {}
    compose.MULTI_SIGNAL_MODES = ()
    compose.MULTI_SIGNAL_PRIORITY = "priority"
    compose.SIGNAL_ASK = "ask"
    compose.SIGNAL_BUSY = "busy"
    compose.SIGNAL_DONE = "done"
    compose.SIGNAL_ERROR = "error"
    compose.MultiSignalTiming = object
    compose.arrival_queue = lambda *a, **k: ()
    compose.compose_program = None
    compose.mode_is_dynamic = lambda mode: False
    pkg.compose = compose
    sys.modules.setdefault("sidepulse", pkg)
    sys.modules["sidepulse.compose"] = compose


_stub_compose()
_spec = importlib.util.spec_from_file_location(
    "sidepulse_led_demo", HERE / "sidepulse-led-demo.py"
)
demo = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(demo)

FAILURES = []


def check(name, condition, detail=""):
    if condition:
        print(f"ok   {name}")
    else:
        FAILURES.append(name)
        print(f"FAIL {name}  {detail}")


class FakeRun:
    """subprocess.run stand-in returning a fixed exit code/stderr."""

    def __init__(self, returncode, stderr=""):
        self.returncode = returncode
        self.stderr = stderr
        self.commands = []
        self.timeouts = []

    def __call__(self, command, **kwargs):
        self.commands.append(list(command))
        self.timeouts.append(kwargs.get("timeout"))
        return subprocess.CompletedProcess(
            command, self.returncode, stdout="", stderr=self.stderr
        )


class TimeoutRun:
    """subprocess.run stand-in that hangs past its timeout (#2185)."""

    def __init__(self):
        self.commands = []
        self.timeouts = []

    def __call__(self, command, **kwargs):
        self.commands.append(list(command))
        self.timeouts.append(kwargs.get("timeout"))
        raise subprocess.TimeoutExpired(command, kwargs.get("timeout"))


class FlakyBootstrapRun:
    """subprocess.run stand-in: bootout succeeds; the first `failures`
    bootstrap attempts exit 5, later ones succeed (#2179)."""

    def __init__(self, failures=1):
        self.failures = failures
        self.commands = []
        self.timeouts = []
        self.bootstraps = 0

    def __call__(self, command, **kwargs):
        self.commands.append(list(command))
        self.timeouts.append(kwargs.get("timeout"))
        if "bootstrap" in command:
            self.bootstraps += 1
            if self.bootstraps <= self.failures:
                return subprocess.CompletedProcess(
                    command, 5, stdout="", stderr="launchctl: bootstrap failed"
                )
        return subprocess.CompletedProcess(command, 0, stdout="", stderr="")


@contextlib.contextmanager
def mocked_run(fake):
    original = subprocess.run
    subprocess.run = fake
    try:
        yield fake
    finally:
        subprocess.run = original


# --- --recolour propagation (#2390) -------------------------------------
#
# Arrival natives embed their signal's hex literally, and run_layout built
# the busy heartbeat from a literal default, so --recolour changed the
# registry while arrivals and the heartbeat kept the old colours. These
# tests drive the real main() recolour loop (stopped at device_path, the
# same early exit the issue's probe used) and the real run_layout() with a
# capturing compose_program, asserting rendered program colours.

DEFAULT_COLORS = {
    demo.SIGNAL_ERROR: "#FF0010",
    demo.SIGNAL_ASK: "#FF3A00",
    demo.SIGNAL_DONE: "#00FF66",
    demo.SIGNAL_BUSY: "#8800FF",
}


@dataclasses.dataclass(frozen=True)
class FakeSignal:
    color: str
    tier: str = "demand"


@contextlib.contextmanager
def fresh_registry():
    """Populate the stub registry with the real defaults; restore after."""
    saved_signals = dict(demo.SIGNALS)
    saved_colors = dict(demo.SIGNAL_COLORS)
    saved_natives = dict(demo.ARRIVAL_NATIVES)
    try:
        for key, color in DEFAULT_COLORS.items():
            demo.SIGNALS[key] = FakeSignal(color=color)
            demo.SIGNAL_COLORS[key] = color
        demo.ARRIVAL_NATIVES.clear()
        demo.ARRIVAL_NATIVES.update(saved_natives)
        yield
    finally:
        demo.SIGNALS.clear()
        demo.SIGNALS.update(saved_signals)
        demo.SIGNAL_COLORS.clear()
        demo.SIGNAL_COLORS.update(saved_colors)
        demo.ARRIVAL_NATIVES.clear()
        demo.ARRIVAL_NATIVES.update(saved_natives)


def run_main_recolour(*pairs):
    """Run main() with --recolour pairs, stopping at device_path."""
    argv = ["sidepulse-led-demo.py", "--device", "/unused"]
    for pair in pairs:
        argv += ["--recolour", pair]
    old_argv, sys.argv = sys.argv, argv
    try:
        with mock.patch.object(
            demo, "device_path", side_effect=SystemExit("stop after recolour")
        ), contextlib.redirect_stdout(io.StringIO()):
            try:
                demo.main()
            except SystemExit:
                pass
    finally:
        sys.argv = old_argv


def test_recolour_updates_arrival_natives():
    with fresh_registry():
        run_main_recolour("ask=#FFA000", "error=#123456", "done=#ABCDEF")
        for key, new in (("ask", "#FFA000"), ("error", "#123456"), ("done", "#ABCDEF")):
            native = demo.ARRIVAL_NATIVES[key]
            check(f"recolour {key}: arrival uses new colour", new in native, native)
            check(
                f"recolour {key}: arrival drops old colour",
                DEFAULT_COLORS[key] not in native,
                native,
            )
            check(
                f"recolour {key}: registry updated",
                demo.SIGNAL_COLORS[key] == new and demo.SIGNALS[key].color == new,
            )
        check(
            "recolour: unaffected busy native unchanged",
            demo.ARRIVAL_NATIVES["busy"] == "off 60s none\noff 60s none\n#8800FF 1.6s pulse\nrepeat",
            demo.ARRIVAL_NATIVES["busy"],
        )


def test_recolour_repeated_override_last_wins():
    with fresh_registry():
        run_main_recolour("ask=#111111", "ask=#FFA000")
        native = demo.ARRIVAL_NATIVES["ask"]
        check("recolour repeated: last colour in arrival", "#FFA000" in native, native)
        check("recolour repeated: first colour gone", "#111111" not in native, native)
        check("recolour repeated: original gone", "#FF3A00" not in native, native)
        check(
            "recolour repeated: registry holds last",
            demo.SIGNAL_COLORS["ask"] == "#FFA000",
        )


def test_recolour_reaches_busy_heartbeat():
    with fresh_registry():
        run_main_recolour("busy=#123456")
        captured = {}

        class FakeTiming:
            def __init__(self, tempo=1.0):
                pass

            def for_mode(self, _mode):
                return types.SimpleNamespace(push_ms=1000)

        def fake_compose(signals, mode=None, breathe=None, timing=None,
                         native_programs=None, phase=None):
            captured.update(native_programs or {})
            return types.SimpleNamespace(
                signals=signals, byte_length=0, line_count=0, program="off"
            )

        with tempfile.TemporaryDirectory() as d, \
             mock.patch.object(demo, "MultiSignalTiming", FakeTiming), \
             mock.patch.object(demo, "compose_program", fake_compose), \
             contextlib.redirect_stdout(io.StringIO()):
            demo.run_layout(
                Path(d), "round-robin", "blurb", 2.0, False,
                script=((0.0, (demo.SIGNAL_BUSY,)),),
            )
        heartbeat = captured.get(demo.SIGNAL_BUSY, "")
        check("recolour busy: heartbeat uses new colour", "#123456" in heartbeat, heartbeat)
        check("recolour busy: heartbeat drops default", "#8800FF" not in heartbeat, heartbeat)


def run_main_recolour_error(*pairs):
    """Run main() with --recolour pairs; return the SystemExit message."""
    argv = ["sidepulse-led-demo.py", "--device", "/unused"]
    for pair in pairs:
        argv += ["--recolour", pair]
    old_argv, sys.argv = sys.argv, argv
    try:
        with contextlib.redirect_stdout(io.StringIO()):
            try:
                demo.main()
            except SystemExit as exc:
                return str(exc.code)
        return ""
    finally:
        sys.argv = old_argv


def test_recolour_rejects_non_hex_digits():
    with fresh_registry():
        for pair in ("ask=#GGGGGG", "ask=#FF3A0Z", "ask=#12 456"):
            message = run_main_recolour_error(pair)
            check(
                f"recolour rejects {pair}: bad --recolour error",
                message.startswith("bad --recolour"),
                message,
            )
        check(
            "recolour rejects digits: registry colour unchanged",
            demo.SIGNAL_COLORS["ask"] == "#FF3A00",
        )
        check(
            "recolour rejects digits: registry signal unchanged",
            demo.SIGNALS["ask"].color == "#FF3A00",
        )
        check(
            "recolour rejects digits: arrival native unchanged",
            "#FF3A00" in demo.ARRIVAL_NATIVES["ask"],
            demo.ARRIVAL_NATIVES["ask"],
        )


def test_recolour_rejects_bad_length_and_prefix():
    with fresh_registry():
        for pair in ("ask=#12345", "ask=#1234567", "ask=123456", "ask=#"):
            message = run_main_recolour_error(pair)
            check(
                f"recolour rejects {pair}: bad --recolour error",
                message.startswith("bad --recolour"),
                message,
            )
        check(
            "recolour rejects shape: registry colour unchanged",
            demo.SIGNAL_COLORS["ask"] == "#FF3A00",
        )
        check(
            "recolour rejects shape: arrival native unchanged",
            "#FF3A00" in demo.ARRIVAL_NATIVES["ask"],
            demo.ARRIVAL_NATIVES["ask"],
        )


def test_recolour_accepts_lowercase_hex():
    with fresh_registry():
        run_main_recolour("ask=#ffa000")
        check(
            "recolour lowercase: registry holds uppercased colour",
            demo.SIGNAL_COLORS["ask"] == "#FFA000",
        )
        check(
            "recolour lowercase: arrival uses uppercased colour",
            "#FFA000" in demo.ARRIVAL_NATIVES["ask"],
            demo.ARRIVAL_NATIVES["ask"],
        )


def test_bad_numeric_arguments_rejected_before_device():
    # #2785: gain arity/finiteness and tempo/blackout/palette-level/
    # purple-period/min-signals ranges are judged at parse time, so a
    # typo never stops the status bar and then crashes in playback.
    bad = [
        (["--gain", "1"], "--gain"),
        (["--gain", "1,2,3"], "--gain"),
        (["--gain", "nan,1"], "--gain"),
        (["--gain=-1,1"], "--gain"),
        (["--channel-gain", "1,2:3"], "--channel-gain"),
        (["--channel-gain", "1,1,1"], "--channel-gain"),
        (["--channel-gain", "1,inf,1:1,1,1"], "--channel-gain"),
        (["--tempo", "0"], "--tempo"),
        (["--tempo", "nan"], "--tempo"),
        (["--blackout", "-1"], "--blackout"),
        (["--palette-level", "1.5"], "--palette-level"),
        (["--purple-period", "0"], "--purple-period"),
        (["--min-signals", "-1"], "--min-signals"),
    ]
    for extra, flag in bad:
        argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused", *extra]
        try:
            with mock.patch.object(demo, "device_path") as device, \
                 contextlib.redirect_stdout(io.StringIO()):
                try:
                    demo.main()
                    message = ""
                except SystemExit as exc:
                    message = str(exc)
        finally:
            sys.argv = argv
        check(f"bad numeric {extra}: named rejection", flag in message, message)
        check(f"bad numeric {extra}: device never reached", not device.called)


def test_empty_and_duplicate_lists_rejected_before_device():
    # #2826: "--modes ," filtered to an empty layout list, so main()
    # stopped the status bar, played nothing, and exited 0;
    # "--signals ," held a blank device for the one-hour step.
    # Duplicates replayed layouts / duplicated signals. All four
    # shapes are named rejections before device_path.
    bad = [
        (["--modes", ","], "--modes"),
        (["--modes", "split,split"], "--modes"),
        (["--signals", ","], "--signals"),
        (["--signals", "error,error"], "--signals"),
    ]
    for extra, flag in bad:
        argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused", *extra]
        try:
            with mock.patch.object(demo, "device_path") as device, \
                 contextlib.redirect_stdout(io.StringIO()):
                try:
                    demo.main()
                    message = ""
                except SystemExit as exc:
                    message = str(exc)
        finally:
            sys.argv = argv
        check(f"bad list {extra}: named rejection", flag in message, message)
        check(f"bad list {extra}: device never reached", not device.called)


def test_stop_failure_is_surfaced():
    fake = FakeRun(5, "launchctl: service not found")
    err = io.StringIO()
    with mocked_run(fake), contextlib.redirect_stderr(err):
        result = demo.launchctl("stop")
    check("stop failure: launchctl returns False", result is False)
    check("stop failure: bootout attempted", fake.commands and "bootout" in fake.commands[0], str(fake.commands))
    check("stop failure: exit surfaced", "exit 5" in err.getvalue(), err.getvalue())
    check("stop failure: stderr surfaced", "service not found" in err.getvalue(), err.getvalue())


def test_successful_stop_and_start():
    fake = FakeRun(0)
    with mocked_run(fake):
        stopped = demo.launchctl("stop")
        started = demo.launchctl("start")
    check("success: stop returns True", stopped is True)
    check("success: start returns True", started is True)
    check("success: bootstrap attempted", len(fake.commands) == 2 and "bootstrap" in fake.commands[1], str(fake.commands))
    check("success: both calls bounded by the timeout",
          fake.timeouts == [demo.LAUNCHCTL_TIMEOUT_SECONDS] * 2, str(fake.timeouts))


def test_stop_timeout_is_surfaced():
    fake = TimeoutRun()
    err = io.StringIO()
    with mocked_run(fake), contextlib.redirect_stderr(err):
        result = demo.launchctl("stop")
    check("stop timeout: launchctl returns False", result is False)
    check("stop timeout: bootout attempted", fake.commands and "bootout" in fake.commands[0], str(fake.commands))
    check("stop timeout: finite timeout passed",
          fake.timeouts == [demo.LAUNCHCTL_TIMEOUT_SECONDS], str(fake.timeouts))
    check("stop timeout: timeout reported distinctly", "timed out" in err.getvalue(), err.getvalue())
    check("stop timeout: no fake exit status", "exit " not in err.getvalue(), err.getvalue())


def test_start_timeout_is_surfaced():
    fake = TimeoutRun()
    err = io.StringIO()
    with mocked_run(fake), contextlib.redirect_stderr(err):
        result = demo.launchctl("start")
    check("start timeout: launchctl returns False", result is False)
    check("start timeout: bootstrap attempted", fake.commands and "bootstrap" in fake.commands[0], str(fake.commands))
    check("start timeout: finite timeout passed",
          fake.timeouts == [demo.LAUNCHCTL_TIMEOUT_SECONDS], str(fake.timeouts))
    check("start timeout: timeout reported distinctly", "timed out" in err.getvalue(), err.getvalue())


def test_restart_timeout_is_reported_accurately():
    with tempfile.TemporaryDirectory() as d:
        target = Path(d)
        fake = TimeoutRun()
        out, err = io.StringIO(), io.StringIO()
        with mocked_run(fake), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            result = demo.restart_status_bar(target)
        check("restart timeout: returns False", result is False)
        check("restart timeout: does not claim restarted", "status bar restarted" not in out.getvalue(), out.getvalue())
        check("restart timeout: failure reported", "restart FAILED" in err.getvalue(), err.getvalue())
        check("restart timeout: timeout reported", "timed out" in err.getvalue(), err.getvalue())


def test_main_does_not_start_demo_when_stop_times_out():
    with tempfile.TemporaryDirectory() as d:
        target = Path(d)
        fake = TimeoutRun()
        argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", str(target)]
        err = io.StringIO()
        try:
            with mocked_run(fake), contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                try:
                    demo.main()
                    raised = None
                except SystemExit as exc:
                    raised = exc
        finally:
            sys.argv = argv
        check("main stop timeout: exits", raised is not None)
        check("main stop timeout: nothing written to LEDS.LED", not (target / "LEDS.LED").exists())
        check("main stop timeout: timeout surfaced", "timed out" in err.getvalue(), err.getvalue())


def test_restart_failure_is_reported_accurately():
    with tempfile.TemporaryDirectory() as d:
        target = Path(d)
        fake = FakeRun(5, "launchctl: bootstrap failed")
        out, err = io.StringIO(), io.StringIO()
        with mocked_run(fake), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            result = demo.restart_status_bar(target)
        check("restart failure: returns False", result is False)
        check("restart failure: does not claim restarted", "status bar restarted" not in out.getvalue(), out.getvalue())
        check("restart failure: failure reported", "restart FAILED" in err.getvalue(), err.getvalue())


def test_restart_success():
    with tempfile.TemporaryDirectory() as d:
        target = Path(d)
        fake = FakeRun(0)
        out = io.StringIO()
        with mocked_run(fake), contextlib.redirect_stdout(out):
            result = demo.restart_status_bar(target)
        check("restart success: returns True", result is True)
        check("restart success: restarted reported", "status bar restarted" in out.getvalue(), out.getvalue())


def test_main_does_not_start_demo_when_stop_fails():
    with tempfile.TemporaryDirectory() as d:
        target = Path(d)
        fake = FakeRun(5, "launchctl: service not found")
        argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", str(target)]
        err = io.StringIO()
        try:
            with mocked_run(fake), contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
                try:
                    demo.main()
                    raised = None
                except SystemExit as exc:
                    raised = exc
        finally:
            sys.argv = argv
        check("main stop failure: exits", raised is not None)
        check("main stop failure: nothing written to LEDS.LED", not (target / "LEDS.LED").exists())
        check("main stop failure: failure surfaced", "exit 5" in err.getvalue(), err.getvalue())


def bootstrapped_jobs(fake):
    return [Path(c[-1]).stem for c in fake.commands if "bootstrap" in c]


BOTH_JOBS = ["io.sidepulse.service", "io.sidepulse.agentstatus"]


def test_both_jobs_stop_before_the_demo_and_restart_after():
    fake = FakeRun(0)
    seen = []
    argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused", "--palette"]
    try:
        with mocked_run(fake), contextlib.redirect_stdout(io.StringIO()), \
             mock.patch.object(demo, "device_path", return_value=Path("/unused")), \
             mock.patch.object(demo, "write_program"), \
             mock.patch.object(demo, "run_palette", side_effect=lambda *_a: seen.extend(fake.commands)), \
             mock.patch.object(demo.signal, "signal"):
            demo.main()
    finally:
        sys.argv = argv
    booted_out = [c[-1].rsplit("/", 1)[-1] for c in seen if "bootout" in c]
    check("both jobs: stopped before playback", sorted(booted_out) == sorted(BOTH_JOBS), str(seen))
    check("both jobs: service restarts first", bootstrapped_jobs(fake) == BOTH_JOBS, str(fake.commands))


def test_service_stop_failure_restores_the_status_bar():
    class ServiceStuck(FakeRun):
        def __call__(self, command, **kwargs):
            result = super().__call__(command, **kwargs)
            stuck = "bootout" in command and command[-1].endswith("io.sidepulse.service")
            result.returncode = 5 if stuck else 0
            return result

    fake = ServiceStuck(0)
    argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused"]
    try:
        with mocked_run(fake), contextlib.redirect_stderr(io.StringIO()), \
             contextlib.redirect_stdout(io.StringIO()), \
             mock.patch.object(demo, "device_path", return_value=Path("/unused")), \
             mock.patch.object(demo, "write_program") as write:
            try:
                demo.main()
                raised = None
            except SystemExit as exc:
                raised = str(exc)
    finally:
        sys.argv = argv
    check("service stuck: demo not started", raised is not None and "background service" in raised, str(raised))
    check("service stuck: nothing written", not write.called)
    check("service stuck: status bar restarted",
          bootstrapped_jobs(fake) == ["io.sidepulse.agentstatus"], str(fake.commands))


def test_double_restore_runs_one_bootstrap():
    """Ctrl-C invokes restore() twice (handler + finally); the second is a no-op (#2141)."""
    fake = FakeRun(0)
    handlers = {}
    argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused", "--palette"]
    out, err = io.StringIO(), io.StringIO()
    try:
        with mocked_run(fake), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
             mock.patch.object(demo, "device_path", return_value=Path("/unused")), \
             mock.patch.object(demo, "write_program"), \
             mock.patch.object(demo, "run_palette", side_effect=KeyboardInterrupt), \
             mock.patch.object(demo.signal, "signal", side_effect=lambda sig, h: handlers.__setitem__(sig, h)):
            try:
                demo.main()
            except KeyboardInterrupt:
                pass
            try:
                handlers[demo.signal.SIGINT](demo.signal.SIGINT, None)
                exited = None
            except SystemExit as exc:
                exited = exc
    finally:
        sys.argv = argv
    check("double restore: SIGINT handler exits 130", exited is not None and exited.code == 130,
          str(getattr(exited, "code", None)))
    check("double restore: one bootstrap per job", bootstrapped_jobs(fake) == BOTH_JOBS, str(fake.commands))
    check("double restore: no false restart failure", "restart FAILED" not in err.getvalue(), err.getvalue())


def test_sigterm_and_sighup_restore_once_and_exit_conventionally():
    for signum in (demo.signal.SIGTERM, demo.signal.SIGHUP):
        fake = FakeRun(0)
        handlers = {}
        argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused", "--palette"]
        out, err = io.StringIO(), io.StringIO()
        try:
            with mocked_run(fake), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
                 mock.patch.object(demo, "device_path", return_value=Path("/unused")), \
                 mock.patch.object(demo, "write_program"), \
                 mock.patch.object(
                     demo,
                     "run_palette",
                     side_effect=lambda *_args, **_kwargs: handlers[signum](signum, None),
                 ), \
                 mock.patch.object(
                     demo.signal,
                     "signal",
                     side_effect=lambda got, handler: handlers.__setitem__(got, handler),
                 ):
                try:
                    demo.main()
                    exited = None
                except SystemExit as exc:
                    exited = exc
        finally:
            sys.argv = argv
        label = demo.signal.Signals(signum).name
        check(f"{label}: exits with 128 + signal", exited is not None and exited.code == 128 + signum,
              str(getattr(exited, "code", None)))
        check(f"{label}: one bootstrap per job", bootstrapped_jobs(fake) == BOTH_JOBS, str(fake.commands))
        check(f"{label}: no false restart failure", "restart FAILED" not in err.getvalue(), err.getvalue())


def _run_palette_until_sigint(fake):
    """Drive main() in palette mode, delivering SIGINT during playback.

    Returns (exit, handlers, out, err): the signal handler's restore() is
    attempt one; the palette finally block's restore() is attempt two.
    """
    handlers = {}
    argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused", "--palette"]
    out, err = io.StringIO(), io.StringIO()
    try:
        with mocked_run(fake), contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), \
             mock.patch.object(demo, "device_path", return_value=Path("/unused")), \
             mock.patch.object(demo, "write_program"), \
             mock.patch.object(
                 demo,
                 "run_palette",
                 side_effect=lambda *_a, **_k: handlers[demo.signal.SIGINT](demo.signal.SIGINT, None),
             ), \
             mock.patch.object(demo.signal, "signal", side_effect=lambda sig, h: handlers.__setitem__(sig, h)):
            try:
                demo.main()
                exited = None
            except SystemExit as exc:
                exited = exc
    finally:
        sys.argv = argv
    return exited, handlers, out, err


def test_restore_retries_after_failed_bootstrap():
    """First bootstrap fails in the signal handler; the finally retry succeeds (#2179)."""
    fake = FlakyBootstrapRun(failures=1)
    exited, handlers, out, err = _run_palette_until_sigint(fake)
    check("retry after failure: SIGINT exits 130", exited is not None and exited.code == 130,
          str(getattr(exited, "code", None)))
    check("retry after failure: only the failed job is retried",
          bootstrapped_jobs(fake) == BOTH_JOBS + BOTH_JOBS[:1], str(fake.commands))
    check("retry after failure: failed attempt reported", "restart FAILED" in err.getvalue(), err.getvalue())
    check("retry after failure: retry reports restarted", "status bar restarted" in out.getvalue(), out.getvalue())
    # Once a restore has succeeded, later calls latch again (#2141).
    with mocked_run(fake), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
        try:
            handlers[demo.signal.SIGINT](demo.signal.SIGINT, None)
        except SystemExit:
            pass
    check("retry after failure: nothing bootstrapped after success", fake.bootstraps == 3, str(fake.commands))


def test_restore_reports_every_failed_attempt():
    """When every bootstrap fails, each restore attempt is tried and reported (#2179)."""
    fake = FlakyBootstrapRun(failures=99)
    exited, _handlers, out, err = _run_palette_until_sigint(fake)
    check("all attempts fail: SIGINT exits 130", exited is not None and exited.code == 130,
          str(getattr(exited, "code", None)))
    check("all attempts fail: each job attempted twice", fake.bootstraps == 4, str(fake.commands))
    check("all attempts fail: both failures reported", err.getvalue().count("restart FAILED") == 2, err.getvalue())
    check("all attempts fail: never claims restarted", "status bar restarted" not in out.getvalue(), out.getvalue())


def test_normal_palette_completion_restores_once():
    fake = FakeRun(0)
    argv, sys.argv = sys.argv, ["sidepulse-led-demo.py", "--device", "/unused", "--palette"]
    try:
        with mocked_run(fake), contextlib.redirect_stdout(io.StringIO()), \
             mock.patch.object(demo, "device_path", return_value=Path("/unused")), \
             mock.patch.object(demo, "write_program"), \
             mock.patch.object(demo, "run_palette"), \
             mock.patch.object(demo.signal, "signal"):
            result = demo.main()
    finally:
        sys.argv = argv
    check("normal completion: returns success", result == 0, str(result))
    check("normal completion: one bootstrap per job", bootstrapped_jobs(fake) == BOTH_JOBS, str(fake.commands))


test_stop_failure_is_surfaced()
test_successful_stop_and_start()
test_stop_timeout_is_surfaced()
test_start_timeout_is_surfaced()
test_restart_timeout_is_reported_accurately()
test_main_does_not_start_demo_when_stop_times_out()
test_restart_failure_is_reported_accurately()
test_restart_success()
test_main_does_not_start_demo_when_stop_fails()
test_both_jobs_stop_before_the_demo_and_restart_after()
test_service_stop_failure_restores_the_status_bar()
test_double_restore_runs_one_bootstrap()
test_sigterm_and_sighup_restore_once_and_exit_conventionally()
test_restore_retries_after_failed_bootstrap()
test_restore_reports_every_failed_attempt()
test_normal_palette_completion_restores_once()
test_recolour_updates_arrival_natives()
test_recolour_repeated_override_last_wins()
test_recolour_reaches_busy_heartbeat()
test_recolour_rejects_non_hex_digits()
test_recolour_rejects_bad_length_and_prefix()
test_recolour_accepts_lowercase_hex()
test_bad_numeric_arguments_rejected_before_device()
test_empty_and_duplicate_lists_rejected_before_device()

if FAILURES:
    print(f"\n{len(FAILURES)} check(s) failed")
    raise SystemExit(1)
print("\nall checks passed")
