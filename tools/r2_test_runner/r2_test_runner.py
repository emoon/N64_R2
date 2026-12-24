#!/usr/bin/env python3
"""Replay 2 SSH test runner and golden log functional diff CLI."""

from __future__ import annotations

import argparse
import math
import os
import shlex
import sys
from pathlib import Path
from typing import Callable, Mapping, Sequence, TypeVar

# Allow direct invocation via `python3 tools/r2_test_runner/r2_test_runner.py`
if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from r2_test_runner import log_diff, ssh_runner
else:
    from . import log_diff, ssh_runner

_T = TypeVar("_T")


def _env_parse(
    env: Mapping[str, str],
    name: str,
    conv: Callable[[str], _T],
    default: _T,
    type_label: str,
) -> _T:
    raw = env.get(name)
    if raw is None or raw == "":
        return default
    try:
        return conv(raw)
    except ValueError as exc:
        raise ValueError(f"Environment variable {name}={raw!r} must be {type_label}") from exc


def build_parser(env: Mapping[str, str] | None = None) -> argparse.ArgumentParser:
    """Create the CLI argument parser with environment-variable defaults."""
    environ = os.environ if env is None else env

    parser = argparse.ArgumentParser(
        prog="r2_test_runner.py",
        description=(
            "Drive N64 validation ROMs on a Replay 2 target over SSH, dump the 'N6LG' "
            "RDRAM log buffer, and diff functional output against real-N64 golden logs "
            "(with cycle-timing / tick benchmark fields masked)."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Environment variables (overridden by CLI flags):\n"
            "  R2_SSH_HOST       SSH target (e.g. root@replay2)\n"
            "  R2_SSH_PORT       SSH port\n"
            "  R2_SSH_IDENTITY   SSH private key path (-i)\n"
            "  R2_SSH_OPTS       Extra ssh -o options (shell-quoted list)\n"
            "  R2_REMOTE_ROM     Remote upload path (default: /tmp/n64-r2-hwtest.z64)\n"
            "  R2_LOADER_CMD     Remote PR loader command (default: /root/n64_host_pr)\n"
            "  R2_CIC            Optional CIC override for loader (default: auto-detect)\n"
            "  R2_RUN_CMD        Remote run command (default: '<loader> run')\n"
            "  R2_DUMP_CMD       Remote RDRAM log dump command (default: /root/rdram_log_dump)\n"
            "  R2_LOG_ADDR       RDRAM log base address (default: 0x00300000; nemu64-test: 0x00780000)\n"
            "  R2_DONE_MARKER    Completion marker to poll for (empty disables polling)\n"
            "  R2_TIMEOUT        Poll timeout in seconds (default: 30.0)\n"
            "  R2_POLL_INTERVAL  Seconds between log-dump polls (default: 1.0)\n"
            "  R2_INITIAL_DELAY  Seconds to wait after run before first poll (default: 1.0)\n"
        ),
    )

    mode = parser.add_argument_group("Mode")
    mode.add_argument(
        "--diff-only",
        nargs=2,
        metavar=("GOLDEN", "ACTUAL"),
        help="Offline mode: diff two local log files without connecting over SSH.",
    )
    mode.add_argument(
        "--rom",
        metavar="PATH",
        help="Local .z64 ROM to upload and run on the Replay 2 target.",
    )
    mode.add_argument(
        "--golden",
        metavar="PATH",
        help="Golden log file to compare against after dumping the RDRAM log.",
    )
    mode.add_argument(
        "--save-log",
        metavar="PATH",
        help="Save the captured raw target log to PATH.",
    )

    target = parser.add_argument_group("Replay 2 SSH Target")
    target.add_argument(
        "--ssh-host",
        default=environ.get("R2_SSH_HOST"),
        help="SSH destination (env: R2_SSH_HOST, e.g. root@replay2).",
    )
    target.add_argument(
        "--ssh-port",
        type=int,
        default=_env_parse(environ, "R2_SSH_PORT", int, None, "an integer"),
        help="SSH port (env: R2_SSH_PORT).",
    )
    target.add_argument(
        "--ssh-identity",
        default=environ.get("R2_SSH_IDENTITY"),
        help="Path to SSH identity key (env: R2_SSH_IDENTITY).",
    )
    target.add_argument(
        "--ssh-opt",
        action="append",
        default=None,
        metavar="OPT",
        help="Extra ssh -o option (repeatable; env: R2_SSH_OPTS).",
    )
    target.add_argument(
        "--remote-rom",
        default=environ.get("R2_REMOTE_ROM", ssh_runner.DEFAULT_REMOTE_ROM),
        help=f"Remote ROM upload path (env: R2_REMOTE_ROM, default: {ssh_runner.DEFAULT_REMOTE_ROM}).",
    )
    target.add_argument(
        "--loader-cmd",
        default=environ.get("R2_LOADER_CMD", ssh_runner.DEFAULT_LOADER_CMD),
        help=f"Remote PR loader command (env: R2_LOADER_CMD, default: {ssh_runner.DEFAULT_LOADER_CMD}).",
    )
    target.add_argument(
        "--cic",
        default=environ.get("R2_CIC") or None,
        help="Optional CIC override passed to loader load command (env: R2_CIC; omitted = auto-detect).",
    )
    target.add_argument(
        "--run-cmd",
        default=environ.get("R2_RUN_CMD"),
        help="Remote run command (env: R2_RUN_CMD, default: '<loader-cmd> run').",
    )
    target.add_argument(
        "--dump-cmd",
        default=environ.get("R2_DUMP_CMD", ssh_runner.DEFAULT_DUMP_CMD),
        help=f"Remote log dump command (env: R2_DUMP_CMD, default: {ssh_runner.DEFAULT_DUMP_CMD}).",
    )
    target.add_argument(
        "--log-addr",
        default=environ.get("R2_LOG_ADDR", ssh_runner.DEFAULT_LOG_ADDR),
        help=f"Physical RDRAM log base address (env: R2_LOG_ADDR, default: {ssh_runner.DEFAULT_LOG_ADDR}).",
    )
    target.add_argument(
        "--done-marker",
        default=environ.get("R2_DONE_MARKER", ssh_runner.DEFAULT_DONE_MARKER),
        help=(
            "Completion marker to poll for; pass '' to skip polling and dump once "
            f"(env: R2_DONE_MARKER, default: {ssh_runner.DEFAULT_DONE_MARKER!r})."
        ),
    )
    target.add_argument(
        "--timeout",
        type=float,
        default=_env_parse(environ, "R2_TIMEOUT", float, ssh_runner.DEFAULT_TIMEOUT, "a number"),
        help=f"Max seconds per SSH command / waiting for done marker (env: R2_TIMEOUT, default: {ssh_runner.DEFAULT_TIMEOUT}).",
    )
    target.add_argument(
        "--poll-interval",
        type=float,
        default=_env_parse(environ, "R2_POLL_INTERVAL", float, ssh_runner.DEFAULT_POLL_INTERVAL, "a number"),
        help=f"Seconds between log polls (env: R2_POLL_INTERVAL, default: {ssh_runner.DEFAULT_POLL_INTERVAL}).",
    )
    target.add_argument(
        "--initial-delay",
        type=float,
        default=_env_parse(environ, "R2_INITIAL_DELAY", float, ssh_runner.DEFAULT_INITIAL_DELAY, "a number"),
        help=f"Seconds to wait after run before first poll (env: R2_INITIAL_DELAY, default: {ssh_runner.DEFAULT_INITIAL_DELAY}).",
    )

    diff_grp = parser.add_argument_group("Functional Diff Options")
    diff_grp.add_argument(
        "--no-mask-timing",
        action="store_true",
        help="Disable cycle-timing / tick benchmark field masking (strict diff).",
    )
    diff_grp.add_argument(
        "--mask-field",
        action="append",
        default=[],
        metavar="FIELD",
        help="Additional key=value field name to mask (repeatable).",
    )
    diff_grp.add_argument(
        "--ignore-test",
        action="append",
        default=[],
        metavar="NAME",
        help="Exact structured test name to ignore during diff (e.g. SYS; repeatable).",
    )
    diff_grp.add_argument(
        "--start-marker",
        default=None,
        help="Only compare lines starting at the first line containing this marker.",
    )
    diff_grp.add_argument(
        "--end-marker",
        default=None,
        help="Stop comparing after the first line containing this marker.",
    )
    diff_grp.add_argument(
        "--no-unified",
        action="store_true",
        help="Omit unified diff block from failure output.",
    )
    diff_grp.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="Print SSH commands and polling progress to stderr.",
    )

    return parser


def _resolve_ssh_opts(cli_opts: Sequence[str] | None, env: Mapping[str, str]) -> tuple[str, ...]:
    if cli_opts is not None:
        return tuple(cli_opts)
    raw = env.get("R2_SSH_OPTS", "").strip()
    return tuple(shlex.split(raw)) if raw else ()


def _read_text_file(path_str: str, label: str) -> str:
    path = Path(path_str)
    if not path.is_file():
        raise FileNotFoundError(f"{label} file not found: {path_str}")
    return path.read_text(encoding="utf-8", errors="replace")


def _run_diff(
    args: argparse.Namespace,
    golden_text: str,
    actual_text: str,
    *,
    golden_label: str,
    actual_label: str,
) -> int:
    result = log_diff.diff_logs(
        golden_text,
        actual_text,
        mask_timing=not args.no_mask_timing,
        extra_mask_fields=args.mask_field,
        ignore_tests=args.ignore_test,
        start_marker=args.start_marker,
        end_marker=args.end_marker,
    )
    print(
        log_diff.format_diff_report(
            result,
            golden_label=golden_label,
            actual_label=actual_label,
            show_unified=not args.no_unified,
        )
    )
    return 0 if result.passed else 1


def main(argv: Sequence[str] | None = None, *, env: Mapping[str, str] | None = None) -> int:
    """CLI entry point. Returns 0 on pass, 1 on diff/timeout failure, 2 on usage/transport error."""
    environ = os.environ if env is None else env
    try:
        parser = build_parser(environ)
        args = parser.parse_args(argv)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.diff_only:
        golden_path, actual_path = args.diff_only
        try:
            golden_text = _read_text_file(golden_path, "Golden log")
            actual_text = _read_text_file(actual_path, "Actual log")
        except OSError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2

        return _run_diff(args, golden_text, actual_text, golden_label=golden_path, actual_label=actual_path)

    # Online Replay 2 SSH mode
    if not args.rom:
        print("error: --rom is required unless --diff-only is specified", file=sys.stderr)
        return 2
    if not Path(args.rom).is_file():
        print(f"error: ROM file not found: {args.rom}", file=sys.stderr)
        return 2
    if not args.ssh_host:
        print("error: --ssh-host (or R2_SSH_HOST) is required unless --diff-only is specified", file=sys.stderr)
        return 2

    if not math.isfinite(args.timeout) or args.timeout <= 0:
        print("error: --timeout must be finite and > 0", file=sys.stderr)
        return 2
    if not math.isfinite(args.poll_interval) or args.poll_interval <= 0:
        print("error: --poll-interval must be finite and > 0", file=sys.stderr)
        return 2
    if not math.isfinite(args.initial_delay) or args.initial_delay < 0:
        print("error: --initial-delay must be finite and >= 0", file=sys.stderr)
        return 2

    try:
        ssh_opts = _resolve_ssh_opts(args.ssh_opt, environ)
    except ValueError as exc:
        print(f"error: invalid R2_SSH_OPTS: {exc}", file=sys.stderr)
        return 2

    golden_text: str | None = None
    if args.golden:
        try:
            golden_text = _read_text_file(args.golden, "Golden log")
        except OSError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2

    cfg = ssh_runner.TargetConfig(
        ssh_host=args.ssh_host,
        ssh_port=args.ssh_port,
        ssh_identity=args.ssh_identity,
        ssh_opts=ssh_opts,
        remote_rom=args.remote_rom,
        loader_cmd=args.loader_cmd,
        cic=args.cic,
        run_cmd=args.run_cmd,
        dump_cmd=args.dump_cmd,
        log_addr=args.log_addr,
        done_marker=args.done_marker,
        timeout=args.timeout,
        poll_interval=args.poll_interval,
        initial_delay=args.initial_delay,
    )

    try:
        ssh_runner.build_remote_load_cmd(cfg)
        ssh_runner.build_remote_run_cmd(cfg)
        ssh_runner.build_remote_dump_cmd(cfg)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    try:
        actual_text = ssh_runner.run_on_target(
            cfg,
            args.rom,
            verbose=args.verbose,
            log_fn=lambda msg: print(msg, file=sys.stderr),
        )
    except ssh_runner.PollTimeoutError as exc:
        if args.save_log and exc.partial_log:
            try:
                Path(args.save_log).write_text(exc.partial_log, encoding="utf-8")
            except OSError as save_exc:
                print(f"error: failed to save partial log to {args.save_log}: {save_exc}", file=sys.stderr)
                return 2
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    except ssh_runner.RunnerError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.save_log:
        try:
            Path(args.save_log).write_text(actual_text, encoding="utf-8")
        except OSError as exc:
            print(f"error: failed to write log to {args.save_log}: {exc}", file=sys.stderr)
            return 2

    if golden_text is None:
        sys.stdout.write(actual_text)
        if actual_text and not actual_text.endswith("\n"):
            sys.stdout.write("\n")
        return 0

    return _run_diff(
        args,
        golden_text,
        actual_text,
        golden_label=args.golden,
        actual_label=f"{args.ssh_host}:{args.log_addr}",
    )


if __name__ == "__main__":
    raise SystemExit(main())
