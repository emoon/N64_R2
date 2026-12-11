# Agent instructions

`TASKS.md` is the bring-up checklist for this port. Read it first and keep it ticked.

## CodeScene

Applies to the C++ code (the Verilator testbenches in `tb/`). CodeScene does not cover the SystemVerilog or VHDL sources yet, so do not run it on those.

After changing C++ code, run `code_health_review` on the changed files. If Code Health drops, fix the issues, run the review again, and use `code_health_score` to confirm the result. Before finishing, run `pre_commit_code_health_safeguard` and only stop when it passes.
