"""Unit tests for the Replay 2 SSH test runner and golden log functional diff framework."""

from __future__ import annotations

import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

# Support running via `python3 -m unittest discover -s tools/r2_test_runner -v`
_TOOLS_DIR = str(Path(__file__).resolve().parent.parent)
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from r2_test_runner.log_diff import (  # noqa: E402
    TIMING_PLACEHOLDER,
    diff_logs,
    format_diff_report,
    mask_timing_fields,
    parse_log,
)
from r2_test_runner.r2_test_runner import build_parser, main  # noqa: E402
from r2_test_runner.ssh_runner import (  # noqa: E402
    PollTimeoutError,
    RunnerError,
    TargetConfig,
    build_remote_dump_cmd,
    build_remote_load_cmd,
    build_remote_run_cmd,
    build_scp_cmd,
    build_ssh_base_cmd,
    run_on_target,
    validate_log_addr,
)


SAMPLE_GOLDEN_LOG = """\
=== N64_R2_HWTEST v1 ===
--- VI ---
VI_EVEN_V_INTR(100): hit=1 cur=100 dt=42100
VI_ODD_V_INTR(101): hit=1 cur=100 dt=42150
VI_FRAME_PERIOD: vsync=0x271 hit1=1 hit2=1 ticks=937500 cur=2
VI_TYPE0_CURRENT: min=0 max=0 nonzero_samples=0
--- AI ---
AI_LEN0_NO_IRQ: irq=1 status=0x00000000 len_rb=0
AI_DACRATE_64B: d100=(irq=1,it=12,dt=3000000) d200=(irq=1,it=14,dt=3000000) d400=(irq=1,it=16,dt=26696)
AI_BITRATE_64B: br0=(irq=1,dt=14000) brF=(irq=1,dt=3000000)
AI_8KB_CROSS: irq=1 it=18 dt=7500 st_immed=0x40000000
--- PI ---
PI_DMA_PAGE_TIMING: orig=(0x40,0x12,0x7,0x3) pgs7_aln=17581 pgs2_aln=24902 pgs7_coff=17590 pgs7_doff=17585
PI_STATUS_RESET_ABORT: dt=120 words_written=0/16384
--- CPU_FPU_CACHE ---
COP0_CONFIG_K0: orig=0x3 rb_k3=3 rb_k2=2 rb_k5=5 dt_k3=1045 dt_k2=5120 sum=0x12345678
--- RSP_RDP_AUDIT ---
RSP_BENCH: dual_issue_ticks=2346 vu_raw_ticks=6207
RDP_DPC_COUNTERS: ok=1 dt=9010 clk=8498 buf=8087 pipe=8224 tmem=0
RDP_COMBINE_NEG_K4K5: ok=1 px_k4neg=0x303030e0 px_k5neg=0x606060e0
RDP_BENCH_256_8X8_1C: ok=1 ticks=40726
--- TAIL_HAZARD_TESTS ---
=== N64_R2_HWTEST DONE ===
"""


class TestLogParsing(unittest.TestCase):
    def test_parse_classifies_banners_sections_tests_and_text(self) -> None:
        raw = (
            "Heap range: 80020000 to 80280000\r\n"
            "\r\n"
            "=== N64_R2_HWTEST v1 ===\r\n"
            "--- VI ---\n"
            "VI_ODD_V_INTR(101): hit=1 cur=100 dt=123\x00\x00\n"
            "plain text status line\n"
            "=== N64_R2_HWTEST DONE ===\n"
        )
        lines = parse_log(raw)
        self.assertEqual([l.kind for l in lines], ["text", "banner", "section", "test", "text", "banner"])
        self.assertEqual(lines[3].name, "VI_ODD_V_INTR(101)")
        self.assertEqual(lines[3].payload, "hit=1 cur=100 dt=123")
        self.assertNotIn("\x00", lines[3].raw)

    def test_parse_start_end_markers_and_ignore_tests(self) -> None:
        raw = (
            "Heap range: 80020000 to 80280000\n"
            "=== N64_R2_HWTEST v1 ===\n"
            "SYS: mem=4194304 tv=0\n"
            "VI_TYPE0_CURRENT: min=0 max=0 nonzero_samples=0\n"
            "=== N64_R2_HWTEST DONE ===\n"
            "trailing noise after done\n"
        )
        lines = parse_log(
            raw,
            start_marker="=== N64_R2_HWTEST",
            end_marker="=== N64_R2_HWTEST DONE ===",
            ignore_tests=["SYS"],
        )
        self.assertEqual(
            [l.raw for l in lines],
            [
                "=== N64_R2_HWTEST v1 ===",
                "VI_TYPE0_CURRENT: min=0 max=0 nonzero_samples=0",
                "=== N64_R2_HWTEST DONE ===",
            ],
        )


class TestTimingMasking(unittest.TestCase):
    def test_masks_hwtest_timing_fields_and_preserves_functional_fields(self) -> None:
        cases = [
            (
                "VI_EVEN_V_INTR(100): hit=1 cur=100 dt=42100",
                f"VI_EVEN_V_INTR(100): hit=1 cur=100 dt={TIMING_PLACEHOLDER}",
                1,
            ),
            (
                "AI_DACRATE_64B: d100=(irq=1,it=12,dt=3000000) d400=(irq=1,it=16,dt=26696)",
                f"AI_DACRATE_64B: d100=(irq=1,it={TIMING_PLACEHOLDER},dt={TIMING_PLACEHOLDER}) "
                f"d400=(irq=1,it={TIMING_PLACEHOLDER},dt={TIMING_PLACEHOLDER})",
                4,
            ),
            (
                "PI_DMA_PAGE_TIMING: orig=(0x40,0x12,0x7,0x3) pgs7_aln=17581 pgs2_aln=24902 pgs7_coff=17590 pgs7_doff=17585",
                f"PI_DMA_PAGE_TIMING: orig=(0x40,0x12,0x7,0x3) pgs7_aln={TIMING_PLACEHOLDER} "
                f"pgs2_aln={TIMING_PLACEHOLDER} pgs7_coff={TIMING_PLACEHOLDER} pgs7_doff={TIMING_PLACEHOLDER}",
                4,
            ),
            (
                "COP0_CONFIG_K0: orig=0x3 rb_k3=3 rb_k2=2 rb_k5=5 dt_k3=1045 dt_k2=5120 sum=0x12345678",
                f"COP0_CONFIG_K0: orig=0x3 rb_k3=3 rb_k2=2 rb_k5=5 dt_k3={TIMING_PLACEHOLDER} "
                f"dt_k2={TIMING_PLACEHOLDER} sum=0x12345678",
                2,
            ),
            (
                "RSP_BENCH: dual_issue_ticks=2346 vu_raw_ticks=6207",
                f"RSP_BENCH: dual_issue_ticks={TIMING_PLACEHOLDER} vu_raw_ticks={TIMING_PLACEHOLDER}",
                2,
            ),
            (
                "BENCH_GENERIC: ok=1 cycles=1234 cyc=56 elapsed=1.17s runtime=12ms",
                f"BENCH_GENERIC: ok=1 cycles={TIMING_PLACEHOLDER} cyc={TIMING_PLACEHOLDER} "
                f"elapsed={TIMING_PLACEHOLDER} runtime={TIMING_PLACEHOLDER}",
                4,
            ),
        ]
        for line, expected, expected_count in cases:
            with self.subTest(line=line):
                masked, count = mask_timing_fields(line)
                self.assertEqual(masked, expected)
                self.assertEqual(count, expected_count)

    def test_functional_fields_are_not_masked(self) -> None:
        line = "RDP_COMBINE_NEG_K4K5: ok=1 px_k4neg=0x303030e0 px_k5neg=0x606060e0"
        masked, count = mask_timing_fields(line)
        self.assertEqual(masked, line)
        self.assertEqual(count, 0)

    def test_extra_mask_fields_and_no_mask_timing(self) -> None:
        line = "RDP_DPC_COUNTERS: ok=1 dt=9010 clk=8498 buf=8087 pipe=8224 tmem=0"
        masked_default, count_default = mask_timing_fields(line)
        self.assertEqual(
            masked_default,
            f"RDP_DPC_COUNTERS: ok=1 dt={TIMING_PLACEHOLDER} clk={TIMING_PLACEHOLDER} "
            f"buf={TIMING_PLACEHOLDER} pipe={TIMING_PLACEHOLDER} tmem=0",
        )
        self.assertEqual(count_default, 4)

        # Stubbed-at-zero DPC counters stay 0 so functional diff still catches them
        stubbed = "RDP_DPC_COUNTERS: ok=1 dt=9010 clk=8875 buf=0 pipe=0 tmem=0"
        masked_stubbed, _ = mask_timing_fields(stubbed)
        self.assertEqual(
            masked_stubbed,
            f"RDP_DPC_COUNTERS: ok=1 dt={TIMING_PLACEHOLDER} clk={TIMING_PLACEHOLDER} buf=0 pipe=0 tmem=0",
        )

        # Extra mask field still masks arbitrary keys
        masked_extra, count_extra = mask_timing_fields(stubbed, extra_mask_fields=["tmem"])
        self.assertIn(f"tmem={TIMING_PLACEHOLDER}", masked_extra)
        self.assertEqual(count_extra, 3)

        strict, strict_count = mask_timing_fields(line, mask_timing=False)
        self.assertEqual(strict, line)
        self.assertEqual(strict_count, 0)


class TestLogDiff(unittest.TestCase):
    def test_passes_when_only_timing_fields_differ(self) -> None:
        actual = (
            SAMPLE_GOLDEN_LOG.replace("dt=42100", "dt=99999")
            .replace("dt=42150", "dt=88888")
            .replace("ticks=937500", "ticks=940000")
            .replace("it=12,dt=3000000", "it=99,dt=6370")
            .replace("it=16,dt=26696", "it=44,dt=15057")
            .replace("pgs7_aln=17581", "pgs7_aln=22726")
            .replace("pgs2_aln=24902", "pgs2_aln=23438")
            .replace("dt_k3=1045 dt_k2=5120", "dt_k3=1045 dt_k2=1045")
            .replace("dual_issue_ticks=2346 vu_raw_ticks=6207", "dual_issue_ticks=3690 vu_raw_ticks=6210")
            .replace("dt=9010 clk=8498 buf=8087 pipe=8224", "dt=11000 clk=8875 buf=8090 pipe=8230")
            .replace("ticks=40726", "ticks=100611")
        )
        result = diff_logs(SAMPLE_GOLDEN_LOG, actual)
        self.assertTrue(result.passed, format_diff_report(result))
        self.assertEqual(result.entries, ())
        self.assertGreater(result.masked_fields_count, 0)

    def test_fails_when_dpc_busy_counters_are_stubbed_at_zero(self) -> None:
        actual = SAMPLE_GOLDEN_LOG.replace("buf=8087 pipe=8224", "buf=0 pipe=0")
        result = diff_logs(SAMPLE_GOLDEN_LOG, actual)
        self.assertFalse(result.passed)
        self.assertEqual([e.name for e in result.entries], ["RDP_DPC_COUNTERS"])

    def test_fails_when_golden_is_empty_or_start_marker_absent(self) -> None:
        empty_res = diff_logs("", "")
        self.assertFalse(empty_res.passed)
        self.assertIn("FAIL:", format_diff_report(empty_res))

        absent_res = diff_logs(SAMPLE_GOLDEN_LOG, "", start_marker="=== NONEXISTENT ===")
        self.assertFalse(absent_res.passed)
        self.assertIn("start marker", format_diff_report(absent_res))

    def test_fails_on_timing_difference_when_masking_disabled(self) -> None:
        actual = SAMPLE_GOLDEN_LOG.replace("ticks=40726", "ticks=100611")
        result = diff_logs(SAMPLE_GOLDEN_LOG, actual, mask_timing=False)
        self.assertFalse(result.passed)
        self.assertEqual(len(result.entries), 1)
        self.assertEqual(result.entries[0].kind, "mismatch")
        self.assertEqual(result.entries[0].name, "RDP_BENCH_256_8X8_1C")

    def test_fails_on_functional_value_mismatch(self) -> None:
        actual = (
            SAMPLE_GOLDEN_LOG.replace(
                "VI_ODD_V_INTR(101): hit=1 cur=100 dt=42150",
                "VI_ODD_V_INTR(101): hit=0 cur=100 dt=2500000",
            )
            .replace("words_written=0/16384", "words_written=6/16384")
            .replace("px_k4neg=0x303030e0", "px_k4neg=0x000000e0")
        )
        result = diff_logs(SAMPLE_GOLDEN_LOG, actual)
        self.assertFalse(result.passed)
        self.assertEqual([e.kind for e in result.entries], ["mismatch", "mismatch", "mismatch"])
        self.assertEqual(
            [e.name for e in result.entries],
            ["VI_ODD_V_INTR(101)", "PI_STATUS_RESET_ABORT", "RDP_COMBINE_NEG_K4K5"],
        )
        report = format_diff_report(result)
        self.assertIn("FAIL: 3 functional difference(s)", report)
        self.assertIn("[MISMATCH] VI_ODD_V_INTR(101)", report)

    def test_fails_on_missing_test_line(self) -> None:
        lines = [l for l in SAMPLE_GOLDEN_LOG.splitlines() if not l.startswith("AI_LEN0_NO_IRQ:")]
        actual = "\n".join(lines) + "\n"
        result = diff_logs(SAMPLE_GOLDEN_LOG, actual)
        self.assertFalse(result.passed)
        self.assertEqual(len(result.entries), 1)
        self.assertEqual(result.entries[0].kind, "missing")
        self.assertEqual(result.entries[0].name, "AI_LEN0_NO_IRQ")

    def test_fails_on_extra_test_line(self) -> None:
        actual = SAMPLE_GOLDEN_LOG.replace(
            "--- TAIL_HAZARD_TESTS ---",
            "UNEXPECTED_TEST: ok=1\n--- TAIL_HAZARD_TESTS ---",
        )
        result = diff_logs(SAMPLE_GOLDEN_LOG, actual)
        self.assertFalse(result.passed)
        self.assertEqual(len(result.entries), 1)
        self.assertEqual(result.entries[0].kind, "extra")
        self.assertEqual(result.entries[0].name, "UNEXPECTED_TEST")

    def test_plain_text_nemu64_style_lines_diff(self) -> None:
        golden = "Running tests...\n[PASS] MULT\n[PASS] LL/SC\nDone (1042/1042)\n"
        actual = "Running tests...\n[FAIL] MULT\n[PASS] LL/SC\nDone (1041/1042)\n"
        result = diff_logs(golden, actual)
        self.assertFalse(result.passed)
        self.assertEqual([e.kind for e in result.entries], ["mismatch", "mismatch"])


class TestSshRunner(unittest.TestCase):
    def test_validate_log_addr(self) -> None:
        self.assertEqual(validate_log_addr("0x00300000"), "0x00300000")
        self.assertEqual(validate_log_addr("0x00780000"), "0x00780000")
        self.assertEqual(validate_log_addr("3145728"), "3145728")
        with self.assertRaises(ValueError):
            validate_log_addr("0x300000; rm -rf /")
        with self.assertRaises(ValueError):
            validate_log_addr("not_an_addr")

    def test_command_builders(self) -> None:
        cfg = TargetConfig(
            ssh_host="root@replay2",
            ssh_port=2222,
            ssh_identity="/home/user/.ssh/id_r2",
            ssh_opts=("StrictHostKeyChecking=no",),
            remote_rom="/tmp/my rom.z64",
            loader_cmd="/root/n64_host_pr",
            dump_cmd="/root/rdram_log_dump",
            log_addr="0x00780000",
        )
        self.assertEqual(
            build_ssh_base_cmd(cfg),
            [
                "ssh",
                "-o",
                "BatchMode=yes",
                "-p",
                "2222",
                "-i",
                "/home/user/.ssh/id_r2",
                "-o",
                "StrictHostKeyChecking=no",
                "root@replay2",
            ],
        )
        self.assertEqual(
            build_scp_cmd(cfg, "/local/test.z64"),
            [
                "scp",
                "-o",
                "BatchMode=yes",
                "-P",
                "2222",
                "-i",
                "/home/user/.ssh/id_r2",
                "-o",
                "StrictHostKeyChecking=no",
                "/local/test.z64",
                "root@replay2:/tmp/my rom.z64",
            ],
        )
        self.assertEqual(build_remote_load_cmd(cfg), "/root/n64_host_pr load '/tmp/my rom.z64'")
        cfg_with_cic = TargetConfig(ssh_host="root@replay2", remote_rom="/tmp/a.z64", cic="2")
        self.assertEqual(build_remote_load_cmd(cfg_with_cic), "/root/n64_host_pr load /tmp/a.z64 2")
        self.assertEqual(build_remote_run_cmd(cfg), "/root/n64_host_pr run")
        self.assertEqual(build_remote_dump_cmd(cfg), "/root/rdram_log_dump 0x00780000")

    def test_run_on_target_polls_until_done_marker(self) -> None:
        cfg = TargetConfig(
            ssh_host="root@replay2",
            log_addr="0x00300000",
            done_marker="=== N64_R2_HWTEST DONE ===",
            timeout=10.0,
            poll_interval=0.5,
            initial_delay=0.25,
        )
        calls: list[list[str]] = []
        dump_responses = [
            subprocess.CompletedProcess([], 0, stdout="=== N64_R2_HWTEST v1 ===\n--- VI ---\n", stderr=""),
            subprocess.CompletedProcess([], 0, stdout=SAMPLE_GOLDEN_LOG, stderr=""),
        ]

        def fake_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            calls.append(argv)
            if argv[-1].startswith("/root/rdram_log_dump"):
                return dump_responses.pop(0)
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        now = [0.0]
        sleeps: list[float] = []

        def fake_sleep(sec: float) -> None:
            sleeps.append(sec)
            now[0] += sec

        out = run_on_target(
            cfg,
            "/tmp/local.z64",
            run_proc=fake_run,
            sleep_fn=fake_sleep,
            monotonic_fn=lambda: now[0],
        )
        self.assertEqual(out, SAMPLE_GOLDEN_LOG)
        self.assertEqual(len(calls), 5)  # scp, load, run, poll1, poll2
        self.assertEqual(calls[0][0], "scp")
        self.assertEqual(calls[1][-1], "/root/n64_host_pr load /tmp/n64-r2-hwtest.z64")
        self.assertEqual(calls[2][-1], "/root/n64_host_pr run")
        self.assertEqual(calls[3][-1], "/root/rdram_log_dump 0x00300000")
        self.assertEqual(sleeps, [0.25, 0.5])

    def test_run_on_target_hung_dump_translates_timeout_expired(self) -> None:
        cfg = TargetConfig(
            ssh_host="root@replay2",
            done_marker="=== N64_R2_HWTEST DONE ===",
            timeout=5.0,
            poll_interval=1.0,
            initial_delay=0.0,
        )
        partial = "=== N64_R2_HWTEST v1 ===\n"
        poll_timeouts: list[object] = []

        def fake_run(argv: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            if argv[-1].startswith("/root/rdram_log_dump"):
                poll_timeouts.append(kwargs.get("timeout"))
                if len(poll_timeouts) == 1:
                    return subprocess.CompletedProcess(argv, 0, stdout=partial, stderr="")
                raise subprocess.TimeoutExpired(argv, kwargs.get("timeout", 0))
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        now = [0.0]

        def fake_sleep(sec: float) -> None:
            now[0] += sec

        with self.assertRaises(PollTimeoutError) as ctx:
            run_on_target(
                cfg,
                "/tmp/local.z64",
                run_proc=fake_run,
                sleep_fn=fake_sleep,
                monotonic_fn=lambda: now[0],
            )
        self.assertEqual(ctx.exception.partial_log, partial)
        self.assertEqual(poll_timeouts, [5.0, 4.0])

    def test_run_on_target_poll_oserror_raises_runner_error(self) -> None:
        cfg = TargetConfig(ssh_host="root@replay2", initial_delay=0.0)

        def fake_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if argv[-1].startswith("/root/rdram_log_dump"):
                raise OSError("ssh not found")
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        with self.assertRaises(RunnerError):
            run_on_target(cfg, "/tmp/local.z64", run_proc=fake_run, sleep_fn=lambda _s: None)

    def test_run_on_target_decodes_non_utf8_bytes_with_replacement(self) -> None:
        cfg = TargetConfig(ssh_host="root@replay2", done_marker="", initial_delay=0.0)

        def fake_run(argv: list[str], **kwargs: object) -> subprocess.CompletedProcess[str]:
            if argv[-1].startswith("/root/rdram_log_dump"):
                return subprocess.run(
                    [sys.executable, "-c", "import sys; sys.stdout.buffer.write(b'ok=1 \\xff\\xfe\\n')"],
                    **kwargs,
                )
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        out = run_on_target(cfg, "/tmp/local.z64", run_proc=fake_run, sleep_fn=lambda _s: None)
        self.assertIn("ok=1", out)
        self.assertIn("\ufffd", out)

    def test_run_on_target_rejects_late_marker_and_nonpositive_timeout(self) -> None:
        with self.assertRaises(ValueError):
            run_on_target(TargetConfig(ssh_host="root@replay2", timeout=0.0), "/tmp/local.z64")

        cfg = TargetConfig(
            ssh_host="root@replay2",
            done_marker="=== N64_R2_HWTEST DONE ===",
            timeout=2.0,
            poll_interval=1.0,
            initial_delay=0.0,
        )
        now = [0.0]

        def late_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if argv[-1].startswith("/root/rdram_log_dump"):
                now[0] += 3.0  # exceeds deadline before returning
                return subprocess.CompletedProcess(argv, 0, stdout=SAMPLE_GOLDEN_LOG, stderr="")
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        with self.assertRaises(PollTimeoutError) as ctx:
            run_on_target(
                cfg,
                "/tmp/local.z64",
                run_proc=late_run,
                sleep_fn=lambda _s: None,
                monotonic_fn=lambda: now[0],
            )
        self.assertEqual(ctx.exception.partial_log, SAMPLE_GOLDEN_LOG)

    def test_run_on_target_timeout_preserves_partial_log(self) -> None:
        cfg = TargetConfig(
            ssh_host="root@replay2",
            done_marker="=== N64_R2_HWTEST DONE ===",
            timeout=2.0,
            poll_interval=1.0,
            initial_delay=0.0,
        )
        partial = "=== N64_R2_HWTEST v1 ===\n--- VI ---\n"

        def fake_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if argv[-1].startswith("/root/rdram_log_dump"):
                return subprocess.CompletedProcess(argv, 0, stdout=partial, stderr="")
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        now = [0.0]

        def fake_sleep(sec: float) -> None:
            now[0] += sec

        with self.assertRaises(PollTimeoutError) as ctx:
            run_on_target(
                cfg,
                "/tmp/local.z64",
                run_proc=fake_run,
                sleep_fn=fake_sleep,
                monotonic_fn=lambda: now[0],
            )
        self.assertEqual(ctx.exception.partial_log, partial)

    def test_run_on_target_without_done_marker_dumps_once(self) -> None:
        cfg = TargetConfig(
            ssh_host="root@replay2",
            log_addr="0x00780000",
            done_marker="",
            initial_delay=2.0,
        )
        calls: list[list[str]] = []

        def fake_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            calls.append(argv)
            if argv[-1].startswith("/root/rdram_log_dump"):
                return subprocess.CompletedProcess(argv, 0, stdout="PASS: 1042/1042\n", stderr="")
            return subprocess.CompletedProcess(argv, 0, stdout="", stderr="")

        out = run_on_target(cfg, "/tmp/nemu.z64", run_proc=fake_run, sleep_fn=lambda _s: None)
        self.assertEqual(out, "PASS: 1042/1042\n")
        self.assertEqual(len(calls), 4)
        self.assertEqual(calls[3][-1], "/root/rdram_log_dump 0x00780000")

    def test_run_on_target_raises_on_scp_failure(self) -> None:
        cfg = TargetConfig(ssh_host="root@replay2")

        def fake_run(argv: list[str], **_kwargs: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess(argv, 1, stdout="", stderr="Permission denied")

        with self.assertRaises(RunnerError):
            run_on_target(cfg, "/tmp/local.z64", run_proc=fake_run, sleep_fn=lambda _s: None)


class TestCli(unittest.TestCase):
    def test_env_var_defaults_and_cli_override(self) -> None:
        env = {
            "R2_SSH_HOST": "root@192.168.1.99",
            "R2_SSH_PORT": "2200",
            "R2_LOADER_CMD": "/opt/custom_pr",
            "R2_DUMP_CMD": "/opt/custom_dump",
            "R2_LOG_ADDR": "0x00780000",
            "R2_TIMEOUT": "45.5",
        }
        parser = build_parser(env)
        args = parser.parse_args([])
        self.assertEqual(args.ssh_host, "root@192.168.1.99")
        self.assertEqual(args.ssh_port, 2200)
        self.assertEqual(args.loader_cmd, "/opt/custom_pr")
        self.assertEqual(args.dump_cmd, "/opt/custom_dump")
        self.assertEqual(args.log_addr, "0x00780000")
        self.assertEqual(args.timeout, 45.5)

        overridden = parser.parse_args(["--ssh-host", "root@other", "--log-addr", "0x00300000"])
        self.assertEqual(overridden.ssh_host, "root@other")
        self.assertEqual(overridden.log_addr, "0x00300000")

    def test_diff_only_cli_pass_and_fail_exit_codes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            golden_path = Path(tmp) / "golden.log"
            match_path = Path(tmp) / "match.log"
            mismatch_path = Path(tmp) / "mismatch.log"
            missing_path = Path(tmp) / "missing.log"

            golden_path.write_text(SAMPLE_GOLDEN_LOG, encoding="utf-8")
            match_path.write_text(
                SAMPLE_GOLDEN_LOG.replace("ticks=40726", "ticks=100611").replace("dt=42100", "dt=99999"),
                encoding="utf-8",
            )
            mismatch_path.write_text(
                SAMPLE_GOLDEN_LOG.replace("hit=1 cur=100 dt=42150", "hit=0 cur=100 dt=2500000"),
                encoding="utf-8",
            )
            missing_path.write_text(
                "\n".join(l for l in SAMPLE_GOLDEN_LOG.splitlines() if not l.startswith("RSP_BENCH:")) + "\n",
                encoding="utf-8",
            )

            out = io.StringIO()
            with redirect_stdout(out):
                rc_pass = main(["--diff-only", str(golden_path), str(match_path)], env={})
            self.assertEqual(rc_pass, 0)
            self.assertIn("PASS:", out.getvalue())

            out = io.StringIO()
            with redirect_stdout(out):
                rc_mismatch = main(["--diff-only", str(golden_path), str(mismatch_path)], env={})
            self.assertEqual(rc_mismatch, 1)
            self.assertIn("FAIL:", out.getvalue())

            out = io.StringIO()
            with redirect_stdout(out):
                rc_missing = main(["--diff-only", str(golden_path), str(missing_path)], env={})
            self.assertEqual(rc_missing, 1)
            self.assertIn("[MISSING]  RSP_BENCH", out.getvalue())

    def test_online_cli_requires_rom_and_ssh_host(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            rc = main([], env={})
        self.assertEqual(rc, 2)
        self.assertIn("--rom", err.getvalue())

    def test_online_cli_end_to_end_with_mocked_target(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom_path = Path(tmp) / "test.z64"
            golden_path = Path(tmp) / "golden.log"
            saved_path = Path(tmp) / "captured.log"
            rom_path.write_bytes(b"\x80\x37\x12\x40")
            golden_path.write_text(SAMPLE_GOLDEN_LOG, encoding="utf-8")

            captured = SAMPLE_GOLDEN_LOG.replace("dual_issue_ticks=2346", "dual_issue_ticks=3690")
            out = io.StringIO()
            with mock.patch("r2_test_runner.ssh_runner.run_on_target", return_value=captured):
                with redirect_stdout(out):
                    rc = main(
                        [
                            "--ssh-host",
                            "root@replay2",
                            "--rom",
                            str(rom_path),
                            "--golden",
                            str(golden_path),
                            "--save-log",
                            str(saved_path),
                        ],
                        env={},
                    )
            self.assertEqual(rc, 0)
            self.assertIn("PASS:", out.getvalue())
            self.assertEqual(saved_path.read_text(encoding="utf-8"), captured)

    def test_cli_error_exit_codes_and_timeout_partial_save(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rom_path = Path(tmp) / "test.z64"
            rom_path.write_bytes(b"\x80\x37\x12\x40")
            golden_path = Path(tmp) / "golden.log"
            golden_path.write_text(SAMPLE_GOLDEN_LOG, encoding="utf-8")

            # Absent --start-marker must fail (exit 1), not vacuously pass 0/0
            empty_actual = Path(tmp) / "empty.log"
            empty_actual.write_text("", encoding="utf-8")
            out = io.StringIO()
            with redirect_stdout(out):
                rc = main(["--diff-only", str(golden_path), str(empty_actual), "--start-marker", "NO_SUCH_BANNER"], env={})
            self.assertEqual(rc, 1)
            self.assertIn("FAIL:", out.getvalue())

            # Unbalanced R2_SSH_OPTS -> exit 2
            err = io.StringIO()
            with redirect_stderr(err):
                rc = main(["--ssh-host", "root@replay2", "--rom", str(rom_path)], env={"R2_SSH_OPTS": "'unterminated"})
            self.assertEqual(rc, 2)

            # Empty --loader-cmd -> exit 2 before upload
            err = io.StringIO()
            with redirect_stderr(err):
                rc = main(["--ssh-host", "root@replay2", "--rom", str(rom_path), "--loader-cmd", "   "], env={})
            self.assertEqual(rc, 2)

            # Non-positive / non-finite timing CLI & env values -> exit 2 before upload
            for cli_args, env_map in (
                (["--ssh-host", "root@replay2", "--rom", str(rom_path), "--timeout", "0"], {}),
                (["--ssh-host", "root@replay2", "--rom", str(rom_path), "--timeout", "nan"], {}),
                (["--ssh-host", "root@replay2", "--rom", str(rom_path)], {"R2_TIMEOUT": "inf"}),
                (["--ssh-host", "root@replay2", "--rom", str(rom_path), "--poll-interval", "nan"], {}),
                (["--ssh-host", "root@replay2", "--rom", str(rom_path), "--initial-delay", "-1"], {}),
            ):
                err = io.StringIO()
                with redirect_stderr(err):
                    rc = main(cli_args, env=env_map)
                self.assertEqual(rc, 2)

            # PollTimeoutError -> exit 1 and saves partial log
            partial_path = Path(tmp) / "partial.log"
            err = io.StringIO()
            with mock.patch(
                "r2_test_runner.ssh_runner.run_on_target",
                side_effect=PollTimeoutError("timed out", partial_log="PARTIAL\n"),
            ):
                with redirect_stderr(err):
                    rc = main(
                        ["--ssh-host", "root@replay2", "--rom", str(rom_path), "--save-log", str(partial_path)],
                        env={},
                    )
            self.assertEqual(rc, 1)
            self.assertEqual(partial_path.read_text(encoding="utf-8"), "PARTIAL\n")

            # Unwritable --save-log path -> exit 2 (not traceback)
            bad_save = Path(tmp) / "no_such_dir" / "out.log"
            err = io.StringIO()
            with mock.patch("r2_test_runner.ssh_runner.run_on_target", return_value=SAMPLE_GOLDEN_LOG):
                with redirect_stderr(err):
                    rc = main(
                        ["--ssh-host", "root@replay2", "--rom", str(rom_path), "--save-log", str(bad_save)],
                        env={},
                    )
            self.assertEqual(rc, 2)

    def test_checked_in_example_golden_log_diff_only(self) -> None:
        repo_root = Path(__file__).resolve().parent.parent.parent
        example_golden = repo_root / "docs" / "validation" / "golden" / "hwtest-v1-example.log"
        self.assertTrue(example_golden.is_file())
        with tempfile.TemporaryDirectory() as tmp:
            actual = Path(tmp) / "actual.log"
            actual.write_text(
                example_golden.read_text(encoding="utf-8").replace("ticks=40726", "ticks=100611"),
                encoding="utf-8",
            )
            out = io.StringIO()
            with redirect_stdout(out):
                rc = main(["--diff-only", str(example_golden), str(actual)], env={})
            self.assertEqual(rc, 0)
            self.assertIn("PASS:", out.getvalue())


if __name__ == "__main__":
    unittest.main()
