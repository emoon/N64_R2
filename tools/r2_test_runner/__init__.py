"""Host-side Replay 2 SSH test runner and golden log functional diff framework."""

from .log_diff import DiffEntry, DiffResult, ParsedLine, diff_logs, format_diff_report, mask_timing_fields, parse_log
from .ssh_runner import PollTimeoutError, RunnerError, TargetConfig, run_on_target, validate_log_addr

__all__ = [
    "DiffEntry",
    "DiffResult",
    "ParsedLine",
    "PollTimeoutError",
    "RunnerError",
    "TargetConfig",
    "diff_logs",
    "format_diff_report",
    "mask_timing_fields",
    "parse_log",
    "run_on_target",
    "validate_log_addr",
]
