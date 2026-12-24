# `nemu64-test` 4 MiB & `"N6LG"` Patch and Build Guide

Reproducible patch and build instructions for upstream [`thelemmy/nemu64-test`](https://github.com/thelemmy/nemu64-test) so the full base suite (including the TLB section) runs on both a **4 MiB Jumper Pak real N64** and an **8 MiB Replay 2 (`N64_R2`)** target without vendoring the upstream repository.

## Pinned Upstream Commit

- **Repository:** `https://github.com/thelemmy/nemu64-test.git`
- **Commit SHA:** `747bf57cd015a78e08d7e28f6f01dc7808f1fa56`
- **Patch file:** [4mib-and-n6lg.patch](4mib-and-n6lg.patch)

## What the Patch Changes

Upstream `nemu64-test` sets `MemoryMap::HEAP_END = 7 MiB` and `FRAMEBUFFER_ALIGNMENT = 1 MiB`, which exceeds 4 MiB Jumper Pak RDRAM (the TLB tests map and write scratch pages at `HEAP_END`, and two 1 MiB-aligned framebuffers after `__bss_end ≈ 0x8022_C8C0` require `0x8030_0000` and `0x8040_0000`).

`4mib-and-n6lg.patch` makes three minimal edits:

1. **`src/memory_map.rs`**: Lowers `MemoryMap::HEAP_END` from `7 MiB` to `3 MiB` (`0x0030_0000`), automatically updating `HEAP_END_VIRTUAL_UNCACHED` (`0xFFFF_FFFF_A030_0000`).
2. **`src/graphics/vi.rs`**: Lowers `FRAMEBUFFER_ALIGNMENT` from `1 MiB` to `64 KiB` (matching `tools/hwtest/src/graphics/vi.rs`) so both 320×240 RGBA5551 framebuffers fit cleanly below `HEAP_END`.
3. **`src/text_out.rs`**: Mirrors all `text_out` output to an uncached `"N6LG"` RDRAM log buffer at `0xFFFF_FFFF_A034_0000` (physical `0x0034_0000 .. 0x003C_0000`, 512 KiB total: 4-byte `"N6LG"` magic `0x4E36_4C47`, 4-byte `u32` byte length, and up to `512 KiB - 8` UTF-8 payload bytes).

### 4 MiB RDRAM Layout

| Physical Range | Size | Purpose |
|---|---:|---|
| `0x0000_0400 .. ~0x0022_C8C0` | ~2.17 MiB | ROM code, `.rodata`, `.data`, `.bss` |
| `~0x0022_C8C0 .. 0x0030_0000` | ~846 KiB | Heap (two 64 KiB-aligned 150 KiB framebuffers + ~490 KiB contiguous free) |
| `0x0030_0000 .. 0x0034_0000` | 256 KiB | TLB scratch region at `HEAP_END` (writes stay within the first 64 KiB; larger page sizes are only read) |
| `0x0034_0000 .. 0x003C_0000` | 512 KiB | `"N6LG"` RDRAM log buffer (Replay 2 readback) |
| `0x003C_0000 .. 0x0040_0000` | 256 KiB | Spare headroom / stack (per upstream memory map) |

Both `HEAP_END` (`0x0030_0000`) and the `"N6LG"` log buffer (`0x0034_0000 .. 0x003C_0000`) sit strictly below `0x0040_0000` (4 MiB).

## Prerequisites

- **Rust (`rustup`)**: Upstream pins `nightly-2026-07-16` with `rust-src` in its `rust-toolchain.toml` (`rustup` installs it automatically on first build if not already present).
- **`nust64` v0.4.1**:
  ```bash
  cargo +stable install nust64 --version 0.4.1 --locked
  ```

## Reproducible Build Steps

Clone upstream **outside** the `N64_R2` repository, check out the pinned commit, apply the patch, and build the `.z64` ROM:

```bash
N64_R2_ROOT=/path/to/N64_R2
git clone https://github.com/thelemmy/nemu64-test.git /tmp/nemu64-test
cd /tmp/nemu64-test
git checkout 747bf57cd015a78e08d7e28f6f01dc7808f1fa56

git apply --check "$N64_R2_ROOT/tools/nemu64_test/4mib-and-n6lg.patch"
git apply "$N64_R2_ROOT/tools/nemu64_test/4mib-and-n6lg.patch"

# Base suite (default features, includes TLB section):
cargo run --release
# Output: /tmp/nemu64-test/target/mips-nintendo64-none/release/n64-systemtest.z64
```

To build the timing / cycle / CP0-hazards suite instead:

```bash
cargo run --release --no-default-features --features timing,cycle,cop0hazard
```

## Running the Patched ROM

- **Real N64 (4 MiB Jumper Pak) + SummerCart64:**
  ```bash
  sc64deployer upload /tmp/nemu64-test/target/mips-nintendo64-none/release/n64-systemtest.z64
  sc64deployer debug   # then press Reset on the N64
  ```
- **Replay 2 (`N64_R2` PR persona) — manual:**
  ```bash
  /root/n64_host_pr load /tmp/n64-systemtest.z64 0
  /root/n64_host_pr run
  sleep 15
  /root/rdram_log_dump 0x00340000
  ```
- **Replay 2 — automated SSH runner:**
  ```bash
  python3 "$N64_R2_ROOT/tools/r2_test_runner/r2_test_runner.py" \
    --ssh-host root@replay2 \
    --rom /tmp/nemu64-test/target/mips-nintendo64-none/release/n64-systemtest.z64 \
    --cic 0 \
    --log-addr 0x00340000 \
    --done-marker "Finished in" \
    --initial-delay 5.0
  ```
