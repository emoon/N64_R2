# `n64_r2_hwtest`

Bare-metal Rust N64 hardware validation ROM targeting both a **real N64** (4 MiB Jumper Pak + SummerCart64 USB logging) and **`N64_R2`** on Replay 2 (`"N6LG"` RDRAM log buffer at physical `0x0030_0000`).

Covers VI, AI, PI, SI/PIF/Joybus, CPU/COP0/FPU/Cache, RSP, and RDP regressions and cycle-timing benchmarks. See [../../docs/validation/hwtest-v1-comparison.md](../../docs/validation/hwtest-v1-comparison.md) for the recorded baseline.

## Building

Requires `nust64` (`cargo install nust64`) and the nightly Rust toolchain pinned in `rust-toolchain.toml` with `rust-src`:

```bash
cd tools/hwtest
cargo run --release
# Output: target/mips-nintendo64-none/release/n64-r2-hwtest.z64
```

## Running

- **Real N64 + SummerCart64:**
  ```bash
  sc64deployer upload target/mips-nintendo64-none/release/n64-r2-hwtest.z64
  sc64deployer debug   # then press Reset on the N64
  ```
- **Replay 2 (`N64_R2` PR persona):**
  ```bash
  /root/n64_host_pr load /tmp/n64-r2-hwtest.z64 0
  /root/n64_host_pr run
  sleep 2
  /root/rdram_log_dump 0x00300000
  ```
