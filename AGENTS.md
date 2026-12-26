# Agent instructions

## Replay 2 PR Platform

`N64_R2` targets the unified Replay 2 Partial Reconfiguration (PR) platform (`replay_common`, slot ABI `0x52325002`, DDR4-split static platform with Bank 3A for HPS and Bank 3B for dedicated FPGA fabric DDR4).

- Build the N64 PR persona (`runtime_n64.{rbf,dtbo}`) with `replay_common/cores/n64_pr/build.py` against the active static platform QDB (`--snap <path/to/platform-snapshot>` or the builder's default snapshot).
- Do not build or flash the retired monolithic `R2_N64_Block.sv` / standalone HyperRAM flow.

## CodeScene

Applies to the C++ code (the Verilator testbenches in `tb/`). CodeScene does not cover the SystemVerilog or VHDL sources yet, so do not run it on those.

After changing C++ code, run `code_health_review` on the changed files. If Code Health drops, fix the issues, run the review again, and use `code_health_score` to confirm the result. Before finishing, run `pre_commit_code_health_safeguard` and only stop when it passes.
