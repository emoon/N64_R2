"""Structured N64 validation log parser, timing-field masker, and functional differ."""

from __future__ import annotations

import difflib
import re
from dataclasses import dataclass
from typing import Iterable, Sequence

TIMING_PLACEHOLDER = "<TIMING>"

# Matches structured test lines such as:
#   VI_EVEN_V_INTR(100): hit=1 cur=100 dt=12345
#   RSP_BENCH: dual_issue_ticks=2346 vu_raw_ticks=6207
_TEST_LINE_RE = re.compile(r"^([A-Za-z0-9_][A-Za-z0-9_().-]*):\s*(.*)$")
_BANNER_RE = re.compile(r"^===\s.*\s===$")
_SECTION_RE = re.compile(r"^---\s.*\s---$")

# Matches key=value tokens at top level or inside parenthesized/comma-separated groups.
# Only matches numeric (decimal, hex, float) values with optional time/cycle unit suffixes
# so functional string payloads are never touched.
_KV_NUMERIC_RE = re.compile(
    r"(?P<prefix>(?:^|[\s(,]))"
    r"(?P<key>[A-Za-z][A-Za-z0-9_]*)"
    r"="
    r"(?P<val>-?(?:0[xX][0-9a-fA-F]+|\d+(?:\.\d+)?)(?:ns|us|ms|s)?)"
    r"(?=(?:$|[\s),]))"
)

_DEFAULT_TIMING_KEY_RE = re.compile(
    r"^(?:"
    r"dt|it|ticks|cycles|cyc|clk|elapsed|duration|runtime"
    r"|dt_[A-Za-z0-9_]+"
    r"|[A-Za-z0-9_]+_(?:dt|ticks|cycles|cyc)"
    r"|pgs\d+_(?:aln|coff|doff)"
    r")$"
)


@dataclass(frozen=True)
class ParsedLine:
    """Single normalized line extracted from a validation log."""

    line_no: int
    raw: str
    kind: str  # "banner", "section", "test", "text"
    name: str | None
    payload: str


@dataclass(frozen=True)
class DiffEntry:
    """A functional difference between golden and actual logs."""

    kind: str  # "mismatch", "missing", "extra"
    name: str | None
    golden_line: str | None
    actual_line: str | None
    golden_masked: str | None
    actual_masked: str | None
    golden_line_no: int | None
    actual_line_no: int | None


@dataclass(frozen=True)
class DiffResult:
    """Aggregate result of comparing a golden log against an actual log."""

    passed: bool
    total_golden: int
    total_actual: int
    matched_lines: int
    masked_fields_count: int
    entries: tuple[DiffEntry, ...]
    unified_diff: str
    error: str | None = None


_DPC_NONZERO_TIMING_KEYS = frozenset(("buf", "pipe"))


def _is_timing_key(key: str, extra_fields: frozenset[str], mask_timing: bool) -> bool:
    if key in extra_fields:
        return True
    if not mask_timing:
        return False
    return _DEFAULT_TIMING_KEY_RE.match(key) is not None


def mask_timing_fields(
    line: str,
    *,
    mask_timing: bool = True,
    extra_mask_fields: Iterable[str] = (),
    placeholder: str = TIMING_PLACEHOLDER,
) -> tuple[str, int]:
    """Mask cycle-timing / tick benchmark key=value fields in a log line.

    Returns ``(masked_line, masked_count)``.
    """
    extra = frozenset(extra_mask_fields)
    if not mask_timing and not extra:
        return line, 0

    is_dpc_counters = line.startswith("RDP_DPC_COUNTERS:")
    count = 0

    def _replace(match: re.Match[str]) -> str:
        nonlocal count
        key = match.group("key")
        val = match.group("val")
        if _is_timing_key(key, extra, mask_timing) or (
            mask_timing and is_dpc_counters and key in _DPC_NONZERO_TIMING_KEYS and val != "0"
        ):
            count += 1
            return f"{match.group('prefix')}{key}={placeholder}"
        return match.group(0)

    masked = _KV_NUMERIC_RE.sub(_replace, line)
    return masked, count


def parse_log(
    text: str,
    *,
    start_marker: str | None = None,
    end_marker: str | None = None,
    ignore_tests: Iterable[str] = (),
) -> list[ParsedLine]:
    """Parse raw log text into structured lines, normalizing line endings and NUL bytes."""
    cleaned = text.replace("\x00", "").replace("\r\n", "\n").replace("\r", "\n")
    ignored = frozenset(ignore_tests)

    started = start_marker is None
    parsed: list[ParsedLine] = []

    for idx, raw_line in enumerate(cleaned.split("\n"), start=1):
        line = raw_line.strip()
        if not line:
            continue

        if not started:
            if start_marker in line:
                started = True
            else:
                continue

        if _BANNER_RE.match(line):
            entry = ParsedLine(idx, line, "banner", None, line)
        elif _SECTION_RE.match(line):
            entry = ParsedLine(idx, line, "section", None, line)
        else:
            m = _TEST_LINE_RE.match(line)
            if m:
                name, payload = m.group(1), m.group(2)
                if name in ignored:
                    if end_marker is not None and end_marker in line:
                        break
                    continue
                entry = ParsedLine(idx, line, "test", name, payload)
            else:
                entry = ParsedLine(idx, line, "text", None, line)

        parsed.append(entry)

        if end_marker is not None and end_marker in line:
            break

    return parsed


def _make_entry(
    kind: str,
    golden: tuple[ParsedLine, str] | None = None,
    actual: tuple[ParsedLine, str] | None = None,
) -> DiffEntry:
    g_line, g_masked = golden if golden is not None else (None, None)
    a_line, a_masked = actual if actual is not None else (None, None)
    name = g_line.name if g_line is not None else (a_line.name if a_line is not None else None)
    return DiffEntry(
        kind=kind,
        name=name,
        golden_line=g_line.raw if g_line is not None else None,
        actual_line=a_line.raw if a_line is not None else None,
        golden_masked=g_masked,
        actual_masked=a_masked,
        golden_line_no=g_line.line_no if g_line is not None else None,
        actual_line_no=a_line.line_no if a_line is not None else None,
    )


def _classify_replace_block(
    g_slice: Sequence[tuple[ParsedLine, str]],
    a_slice: Sequence[tuple[ParsedLine, str]],
) -> list[DiffEntry]:
    """Pair same-named test lines inside a replace hunk as mismatches; flag rest missing/extra."""
    entries: list[DiffEntry] = []
    used_actual: set[int] = set()

    actual_by_name: dict[str, list[int]] = {}
    for j, (a_line, _) in enumerate(a_slice):
        if a_line.name is not None:
            actual_by_name.setdefault(a_line.name, []).append(j)

    # First pass: pair lines that share the exact same structured test name.
    unmatched_golden: list[int] = []
    for i, g_item in enumerate(g_slice):
        g_name = g_item[0].name
        if g_name is not None and actual_by_name.get(g_name):
            j = actual_by_name[g_name].pop(0)
            used_actual.add(j)
            entries.append(_make_entry("mismatch", g_item, a_slice[j]))
        else:
            unmatched_golden.append(i)

    unmatched_actual = [j for j in range(len(a_slice)) if j not in used_actual]

    # Second pass: for remaining unnamed lines (e.g. banners/plain text), pair 1-to-1 when both
    # sides are unnamed lines of the same kind; otherwise emit missing/extra.
    rem_golden: list[int] = []
    rem_actual = list(unmatched_actual)
    for i in unmatched_golden:
        g_line = g_slice[i][0]
        if g_line.name is None:
            match_j = next(
                (j for j in rem_actual if a_slice[j][0].name is None and a_slice[j][0].kind == g_line.kind),
                None,
            )
            if match_j is not None:
                rem_actual.remove(match_j)
                entries.append(_make_entry("mismatch", g_slice[i], a_slice[match_j]))
                continue
        rem_golden.append(i)

    for i in rem_golden:
        entries.append(_make_entry("missing", golden=g_slice[i]))

    for j in rem_actual:
        entries.append(_make_entry("extra", actual=a_slice[j]))

    return entries


def diff_logs(
    golden_text: str,
    actual_text: str,
    *,
    mask_timing: bool = True,
    extra_mask_fields: Iterable[str] = (),
    ignore_tests: Iterable[str] = (),
    start_marker: str | None = None,
    end_marker: str | None = None,
) -> DiffResult:
    """Compare golden and actual log text with optional timing-field masking."""
    golden_parsed = parse_log(
        golden_text,
        start_marker=start_marker,
        end_marker=end_marker,
        ignore_tests=ignore_tests,
    )
    actual_parsed = parse_log(
        actual_text,
        start_marker=start_marker,
        end_marker=end_marker,
        ignore_tests=ignore_tests,
    )

    if not golden_parsed:
        reason = (
            f"start marker {start_marker!r} not found in golden log (or golden log is empty)"
            if start_marker is not None
            else "golden log contains no comparable lines"
        )
        return DiffResult(
            passed=False,
            total_golden=0,
            total_actual=len(actual_parsed),
            matched_lines=0,
            masked_fields_count=0,
            entries=(),
            unified_diff="",
            error=reason,
        )

    extra = frozenset(extra_mask_fields)
    golden_items: list[tuple[ParsedLine, str]] = []
    actual_items: list[tuple[ParsedLine, str]] = []
    masked_total = 0

    for line in golden_parsed:
        masked, n = mask_timing_fields(line.raw, mask_timing=mask_timing, extra_mask_fields=extra)
        golden_items.append((line, masked))
        masked_total += n

    for line in actual_parsed:
        masked, n = mask_timing_fields(line.raw, mask_timing=mask_timing, extra_mask_fields=extra)
        actual_items.append((line, masked))
        masked_total += n

    g_seq = [m for _, m in golden_items]
    a_seq = [m for _, m in actual_items]

    matcher = difflib.SequenceMatcher(a=g_seq, b=a_seq, autojunk=False)
    entries: list[DiffEntry] = []
    matched_lines = 0

    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            matched_lines += i2 - i1
        elif tag == "delete":
            for i in range(i1, i2):
                entries.append(_make_entry("missing", golden=golden_items[i]))
        elif tag == "insert":
            for j in range(j1, j2):
                entries.append(_make_entry("extra", actual=actual_items[j]))
        elif tag == "replace":
            entries.extend(_classify_replace_block(golden_items[i1:i2], actual_items[j1:j2]))

    udiff = (
        "\n".join(
            difflib.unified_diff(
                g_seq,
                a_seq,
                fromfile="golden (masked)" if mask_timing else "golden",
                tofile="actual (masked)" if mask_timing else "actual",
                lineterm="",
            )
        )
        if entries
        else ""
    )

    return DiffResult(
        passed=len(entries) == 0,
        total_golden=len(golden_items),
        total_actual=len(actual_items),
        matched_lines=matched_lines,
        masked_fields_count=masked_total,
        entries=tuple(entries),
        unified_diff=udiff,
    )


def format_diff_report(
    result: DiffResult,
    *,
    golden_label: str = "golden",
    actual_label: str = "actual",
    show_unified: bool = True,
) -> str:
    """Format a human-readable summary and diff breakdown."""
    if result.error:
        return f"FAIL: {result.error} [{golden_label} vs {actual_label}]"

    if result.passed:
        return (
            f"PASS: {result.matched_lines}/{result.total_golden} lines matched "
            f"({result.masked_fields_count} timing field occurrences masked) "
            f"[{golden_label} vs {actual_label}]"
        )

    mismatches = sum(1 for e in result.entries if e.kind == "mismatch")
    missing = sum(1 for e in result.entries if e.kind == "missing")
    extra = sum(1 for e in result.entries if e.kind == "extra")

    lines = [
        f"FAIL: {len(result.entries)} functional difference(s) "
        f"(mismatch={mismatches}, missing={missing}, extra={extra}; "
        f"{result.matched_lines}/{result.total_golden} golden lines matched) "
        f"[{golden_label} vs {actual_label}]",
        "",
    ]

    for entry in result.entries:
        label = entry.name or "<line>"
        if entry.kind == "mismatch":
            lines.append(f"[MISMATCH] {label} (golden:{entry.golden_line_no} vs actual:{entry.actual_line_no})")
            lines.append(f"  expected: {entry.golden_masked}")
            lines.append(f"  actual:   {entry.actual_masked}")
        elif entry.kind == "missing":
            lines.append(f"[MISSING]  {label} (golden:{entry.golden_line_no})")
            lines.append(f"  expected: {entry.golden_masked}")
        elif entry.kind == "extra":
            lines.append(f"[EXTRA]    {label} (actual:{entry.actual_line_no})")
            lines.append(f"  actual:   {entry.actual_masked}")

    if show_unified and result.unified_diff:
        lines.append("")
        lines.append("Unified diff (after masking):")
        lines.append(result.unified_diff)

    return "\n".join(lines)
