"""SSH transport and Replay 2 target orchestration for N64 validation ROMs."""

from __future__ import annotations

import math
import re
import shlex
import subprocess
import time
from dataclasses import dataclass
from typing import Callable

DEFAULT_REMOTE_ROM = "/tmp/n64-r2-hwtest.z64"
DEFAULT_LOADER_CMD = "/root/n64_host_pr"
DEFAULT_DUMP_CMD = "/root/rdram_log_dump"
DEFAULT_LOG_ADDR = "0x00300000"
DEFAULT_DONE_MARKER = "=== N64_R2_HWTEST DONE ==="
DEFAULT_TIMEOUT = 30.0
DEFAULT_POLL_INTERVAL = 1.0
DEFAULT_INITIAL_DELAY = 1.0

_HEX_OR_DEC_RE = re.compile(r"^(?:0[xX][0-9a-fA-F]+|\d+)$")


class RunnerError(RuntimeError):
    """Raised when an SSH/SCP command or configuration check fails."""


class PollTimeoutError(RunnerError):
    """Raised when the completion marker is not observed before timeout."""

    def __init__(self, message: str, partial_log: str = "") -> None:
        super().__init__(message)
        self.partial_log = partial_log


@dataclass(frozen=True)
class TargetConfig:
    """Connection and remote command configuration for a Replay 2 target."""

    ssh_host: str
    ssh_port: int | None = None
    ssh_identity: str | None = None
    ssh_opts: tuple[str, ...] = ()
    remote_rom: str = DEFAULT_REMOTE_ROM
    loader_cmd: str = DEFAULT_LOADER_CMD
    cic: str | None = None
    run_cmd: str | None = None
    dump_cmd: str = DEFAULT_DUMP_CMD
    log_addr: str = DEFAULT_LOG_ADDR
    done_marker: str = DEFAULT_DONE_MARKER
    timeout: float = DEFAULT_TIMEOUT
    poll_interval: float = DEFAULT_POLL_INTERVAL
    initial_delay: float = DEFAULT_INITIAL_DELAY


def validate_log_addr(addr: str) -> str:
    """Validate that an RDRAM log base address is a hex or decimal integer literal."""
    cleaned = addr.strip()
    if not _HEX_OR_DEC_RE.match(cleaned):
        raise ValueError(f"Invalid RDRAM log address {addr!r}: expected hex (e.g. 0x00300000) or decimal integer")
    return cleaned


def _build_ssh_opts(cfg: TargetConfig, port_flag: str) -> list[str]:
    opts = ["-o", "BatchMode=yes"]
    if cfg.ssh_port is not None:
        opts.extend([port_flag, str(cfg.ssh_port)])
    if cfg.ssh_identity:
        opts.extend(["-i", cfg.ssh_identity])
    for opt in cfg.ssh_opts:
        opts.extend(["-o", opt])
    return opts


def build_ssh_base_cmd(cfg: TargetConfig) -> list[str]:
    """Build the base `ssh` argument list for the configured target."""
    return ["ssh", *_build_ssh_opts(cfg, "-p"), cfg.ssh_host]


def build_scp_cmd(cfg: TargetConfig, local_rom: str) -> list[str]:
    """Build the `scp` argument list to upload a ROM to the target."""
    return ["scp", *_build_ssh_opts(cfg, "-P"), local_rom, f"{cfg.ssh_host}:{cfg.remote_rom}"]


def _format_remote_cmd(base_cmd: str, *extra_args: str) -> str:
    tokens = shlex.split(base_cmd)
    if not tokens:
        raise ValueError("Remote command must not be empty")
    return shlex.join([*tokens, *extra_args])


def build_remote_load_cmd(cfg: TargetConfig) -> str:
    """Build the remote shell command to load the uploaded ROM into Replay 2."""
    args = ["load", cfg.remote_rom]
    if cfg.cic is not None and str(cfg.cic) != "":
        args.append(str(cfg.cic))
    return _format_remote_cmd(cfg.loader_cmd, *args)


def build_remote_run_cmd(cfg: TargetConfig) -> str:
    """Build the remote shell command to start the loaded ROM."""
    if cfg.run_cmd:
        return _format_remote_cmd(cfg.run_cmd)
    return _format_remote_cmd(cfg.loader_cmd, "run")


def build_remote_dump_cmd(cfg: TargetConfig) -> str:
    """Build the remote shell command to dump the N6LG RDRAM log buffer."""
    addr = validate_log_addr(cfg.log_addr)
    return _format_remote_cmd(cfg.dump_cmd, addr)


def _exec_checked(
    argv: list[str],
    *,
    step: str,
    run_proc: Callable[..., subprocess.CompletedProcess[str]],
    timeout: float | None = None,
) -> subprocess.CompletedProcess[str]:
    try:
        proc = run_proc(
            argv,
            capture_output=True,
            encoding="utf-8",
            errors="replace",
            check=False,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as exc:
        raise RunnerError(f"{step} timed out after {timeout}s") from exc
    except OSError as exc:
        raise RunnerError(f"{step} failed to launch {argv[0]!r}: {exc}") from exc

    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip()
        raise RunnerError(f"{step} failed (exit {proc.returncode}): {detail}")
    return proc


def run_on_target(
    cfg: TargetConfig,
    local_rom: str,
    *,
    run_proc: Callable[..., subprocess.CompletedProcess[str]] = subprocess.run,
    sleep_fn: Callable[[float], None] = time.sleep,
    monotonic_fn: Callable[[], float] = time.monotonic,
    verbose: bool = False,
    log_fn: Callable[[str], None] | None = None,
) -> str:
    """Upload ROM, load and run it on Replay 2 over SSH, poll for completion, and return log text."""
    validate_log_addr(cfg.log_addr)
    if not math.isfinite(cfg.timeout) or cfg.timeout <= 0:
        raise ValueError(f"timeout must be finite and > 0, got {cfg.timeout!r}")
    if not math.isfinite(cfg.poll_interval) or cfg.poll_interval <= 0:
        raise ValueError(f"poll_interval must be finite and > 0, got {cfg.poll_interval!r}")
    if not math.isfinite(cfg.initial_delay) or cfg.initial_delay < 0:
        raise ValueError(f"initial_delay must be finite and >= 0, got {cfg.initial_delay!r}")

    load_remote = build_remote_load_cmd(cfg)
    run_remote = build_remote_run_cmd(cfg)
    dump_remote = build_remote_dump_cmd(cfg)

    emit = log_fn if (verbose and log_fn is not None) else (lambda _msg: None)
    cmd_timeout = cfg.timeout

    scp_cmd = build_scp_cmd(cfg, local_rom)
    emit(f"[upload] {' '.join(scp_cmd)}")
    _exec_checked(scp_cmd, step="ROM upload (scp)", run_proc=run_proc, timeout=cmd_timeout)

    ssh_base = build_ssh_base_cmd(cfg)

    emit(f"[load]   {load_remote}")
    _exec_checked([*ssh_base, load_remote], step="ROM load", run_proc=run_proc, timeout=cmd_timeout)

    emit(f"[run]    {run_remote}")
    _exec_checked([*ssh_base, run_remote], step="ROM run", run_proc=run_proc, timeout=cmd_timeout)

    if cfg.initial_delay > 0:
        sleep_fn(cfg.initial_delay)

    dump_argv = [*ssh_base, dump_remote]

    if not cfg.done_marker:
        emit(f"[dump]   {dump_remote}")
        proc = _exec_checked(dump_argv, step="RDRAM log dump", run_proc=run_proc, timeout=cmd_timeout)
        return proc.stdout

    deadline = monotonic_fn() + cfg.timeout
    last_log = ""
    poll_count = 0

    while True:
        remaining = deadline - monotonic_fn()
        if remaining <= 0:
            raise PollTimeoutError(
                f"Timed out after {cfg.timeout:.1f}s waiting for {cfg.done_marker!r}",
                partial_log=last_log,
            )

        poll_count += 1
        emit(f"[poll #{poll_count}] {dump_remote}")
        try:
            proc = run_proc(
                dump_argv,
                capture_output=True,
                encoding="utf-8",
                errors="replace",
                check=False,
                timeout=remaining,
            )
        except subprocess.TimeoutExpired as exc:
            raise PollTimeoutError(
                f"Timed out after {cfg.timeout:.1f}s waiting for {cfg.done_marker!r} (dump command hung)",
                partial_log=last_log,
            ) from exc
        except OSError as exc:
            raise RunnerError(f"RDRAM log dump failed to launch {dump_argv[0]!r}: {exc}") from exc

        now = monotonic_fn()
        if proc.returncode == 0:
            last_log = proc.stdout
            if now <= deadline and cfg.done_marker in last_log:
                return last_log

        if now >= deadline:
            detail = ""
            if proc.returncode != 0:
                err_txt = (proc.stderr or proc.stdout or "").strip()
                detail = f" (last dump exit={proc.returncode}: {err_txt})"
            raise PollTimeoutError(
                f"Timed out after {cfg.timeout:.1f}s waiting for {cfg.done_marker!r}{detail}",
                partial_log=last_log,
            )

        sleep_fn(min(cfg.poll_interval, deadline - now))
