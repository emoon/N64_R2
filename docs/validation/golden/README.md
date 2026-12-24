# Golden Validation Logs & Replay 2 SSH Test Runner

This directory stores checked-in **real-N64 golden logs** used by [tools/r2_test_runner/r2_test_runner.py](../../../tools/r2_test_runner/r2_test_runner.py) to verify functional accuracy on Replay 2 (`N64_R2`) without false failures from cycle-timing or benchmark differences.

## Directory Layout & Naming Conventions

Check in golden logs under `docs/validation/golden/` using the naming pattern:

```text
<suite>-<version>-<hardware>.log
```

Examples:
- `hwtest-v1-pal-n64.log` — raw real PAL N64 capture of `n64-r2-hwtest.z64` (v1)
- `hwtest-v1-ntsc-n64.log` — raw real NTSC N64 capture of `n64-r2-hwtest.z64` (v1)
- `nemu64-test-base-pal-n64.log` — raw real PAL N64 capture of `nemu64-test` base suite
- `hwtest-v1-example.log` — partial example log derived from [../hwtest-v1-comparison.md](../hwtest-v1-comparison.md) for offline smoke testing (timing fields and fields omitted from the comparison table are illustrative placeholders, not raw real-N64 captures)

### Capturing a New Golden Log

- **Real N64 + SummerCart64:**
  ```bash
  sc64deployer upload tools/hwtest/target/mips-nintendo64-none/release/n64-r2-hwtest.z64
  sc64deployer debug | tee docs/validation/golden/hwtest-v1-pal-n64.log
  ```
- **Replay 2 (`"N6LG"` RDRAM log buffer capture only, without diffing):**
  ```bash
  python3 tools/r2_test_runner/r2_test_runner.py \
    --ssh-host root@replay2 \
    --rom tools/hwtest/target/mips-nintendo64-none/release/n64-r2-hwtest.z64 \
    --save-log /tmp/r2-capture.log
  ```

## Running Automated Tests on Replay 2 over SSH

The runner requires only **Python 3 standard library** (`ssh` and `scp` on `PATH` for online runs).

### `n64_r2_hwtest` (default `"N6LG"` log at `0x00300000`)

```bash
python3 tools/r2_test_runner/r2_test_runner.py \
  --ssh-host root@replay2 \
  --rom tools/hwtest/target/mips-nintendo64-none/release/n64-r2-hwtest.z64 \
  --golden docs/validation/golden/hwtest-v1-pal-n64.log \
  --ignore-test SYS \
  --start-marker "=== N64_R2_HWTEST"
```

### `nemu64-test` (`"N6LG"` log at `0x00780000`)

```bash
python3 tools/r2_test_runner/r2_test_runner.py \
  --ssh-host root@replay2 \
  --rom /path/to/nemu64-test.z64 \
  --log-addr 0x00780000 \
  --done-marker "" \
  --initial-delay 5.0 \
  --golden docs/validation/golden/nemu64-test-base-pal-n64.log
```

### Environment Variables

All SSH target parameters can be configured via environment variables (CLI flags override env vars):

| Environment Variable | CLI Flag | Default |
|---|---|---|
| `R2_SSH_HOST` | `--ssh-host` | *(required in online mode)* |
| `R2_SSH_PORT` | `--ssh-port` | *(SSH default)* |
| `R2_SSH_IDENTITY` | `--ssh-identity` | *(SSH default)* |
| `R2_SSH_OPTS` | `--ssh-opt` | *(none)* |
| `R2_REMOTE_ROM` | `--remote-rom` | `/tmp/n64-r2-hwtest.z64` |
| `R2_LOADER_CMD` | `--loader-cmd` | `/root/n64_host_pr` |
| `R2_CIC` | `--cic` | *(omitted = auto-detect)* |
| `R2_RUN_CMD` | `--run-cmd` | `<loader-cmd> run` |
| `R2_DUMP_CMD` | `--dump-cmd` | `/root/rdram_log_dump` |
| `R2_LOG_ADDR` | `--log-addr` | `0x00300000` |
| `R2_DONE_MARKER` | `--done-marker` | `=== N64_R2_HWTEST DONE ===` |
| `R2_TIMEOUT` | `--timeout` | `30.0` |
| `R2_POLL_INTERVAL` | `--poll-interval` | `1.0` |
| `R2_INITIAL_DELAY` | `--initial-delay` | `1.0` |

## Offline Diff Mode (`--diff-only`)

Compare two local logs without a Replay 2 board attached:

```bash
python3 tools/r2_test_runner/r2_test_runner.py \
  --diff-only docs/validation/golden/hwtest-v1-example.log /tmp/actual.log
```

Exit codes:
- `0` — all functional lines matched (or capture succeeded without `--golden`)
- `1` — functional value mismatch, missing/extra line, or completion poll timeout
- `2` — CLI usage error, missing file, or SSH/SCP transport failure

## Timing / Benchmark Field Masking

In functional diff mode (default), numeric `key=value` timing fields are replaced with `<TIMING>` before comparison:

- Exact keys: `dt`, `it`, `ticks`, `cycles`, `cyc`, `clk`, `elapsed`, `duration`, `runtime`
- Prefixed/suffixed keys: `dt_*`, `*_dt`, `*_ticks`, `*_cycles`, `*_cyc`, `pgs<N>_aln`, `pgs<N>_coff`, `pgs<N>_doff`
- Non-zero DPC busy-cycle counters on `RDP_DPC_COUNTERS`: non-zero `buf` and `pipe` values are masked to `<TIMING>`, while `0` is preserved so stubbed-at-zero counters still fail functional diff

All other fields (register values, CRCs, pixel colors, exception flags, hit/ok status) are compared verbatim.

- Pass `--mask-field FIELD` (repeatable) to mask additional keys.
- Pass `--ignore-test NAME` (repeatable) to skip hardware-specific metadata lines by exact structured test name (e.g. `--ignore-test SYS` when comparing 4 MiB Jumper Pak vs 8 MiB Replay 2).
- Pass `--no-mask-timing` for strict comparison including cycle/tick counts (also required when verifying timing-only behaviors such as `COP0_CONFIG_K0`'s `dt_k2`/`dt_k3`).
