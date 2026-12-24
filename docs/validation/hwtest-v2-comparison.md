# `n64_r2_hwtest` v2 Hardware Comparison — Real PAL N64 vs `N64_R2`

**Date:** 2026-12-24  
**Test ROM:** `tools/hwtest` (`n64-r2-hwtest.z64`, 271,952 bytes, built from commit `fdabe3a` including `#38`–`#41`)  
**Hardware Oracle:** Real PAL N64 (4 MiB Jumper Pak) + SummerCart64 `v2.20.2` ([golden/hwtest-v2-pal-n64.log](golden/hwtest-v2-pal-n64.log))  
**FPGA Target:** Replay 2 (`N64_R2` PR persona `0x4e363401`, loaded `unified_pr_0189e204`, 8 MiB RDRAM)

> **Note:** Replay 2 was tested with the loaded `unified_pr_0189e204` bitstream (`ID=0x4e363401`). The first ~15 `VI_*`/`MI_*` lines were outside the SC64 capture buffer on the PAL N64 run; all 87 subsequent golden lines up to `=== N64_R2_HWTEST DONE ===` were captured and diffed.

---

## 1. Confirmed Functional Mismatches (Real PAL N64 vs `N64_R2`)

| Test | Real PAL N64 | `N64_R2` (`unified_pr_0189e204`) | Summary |
|---|---|---|---|
| `RDRAM_REGS_MODE_RO` | `m0=0x060080c0` | `m0=0x00000000` | RDRAM `MODE` register reads back 0 instead of silicon value |
| `RDRAM_REGS_BCAST` | `orig0=0x10080300 r0=0x00000000 r400=0x00000000` | `orig0=0x00000000 r0=0x00010000 r400=0x00010000` | RDRAM broadcast/device register behavior mismatch |
| `AI_LEN0_NO_IRQ` | `status=0x031802a4` | `status=0x03100000` | `AI_STATUS` lower status/count bits differ |
| `AI_8KB_CROSS` | `st_immed=0xc3f001f3` | `st_immed=0xc3100001` | Immediate `AI_STATUS` after 8 KiB crossing DMA differs |
| `PI_DMA_OPEN_BUS` | `w0..w3=0x00000000 matched_stale=0` | `w0..w3=0x12401240 matched_stale=1` | Open-bus PI DMA returns stale data (`0x12401240`) instead of `0x00000000` |
| `SI_DMA_4B_EXT` | `wr4_irq=1 wr4_adj=0x1fc007e0` | `wr4_irq=0 wr4_adj=0x5a5aa5a5` | 4-byte SI write DMA IRQ and adjacent PIF word mismatch |
| `COP0_ADEL_SIDE_EFFECTS` | `ctx=0xffffffff80c01720 vs 0xffffffff80800000` | `ctx=0xffffffff80401720 vs 0xffffffff80000000` | `Context.PTEBase` sign/bit difference after `AdEL` |
| `TLB_SUPERPAGE_PFN_OR` | `v0..v3=0x50000000..3 no_carry=1` | `v0..v3=0x50000001..4 no_carry=0` | Superpage PFN OR carries into bit 0 instead of bitwise OR |
| `COP0_WATCH_LO_HI` | `w_on_w=Watch r0_on_r=Watch r4_on_r=Watch hi_probe=Watch exl1_postpone=(Watch,1)` | All `NONE` / `0` | `WatchLo`/`WatchHi` hardware watchpoint exceptions not implemented |
| `TLB_DUPLICATE_TS` | `tlbp_idx=0x1 ts_tlbp=1 load_exc=SKIP load_val=0xffffffff ts_load=1 ts_after_clr=1` | `tlbp_idx=0x0 ts_tlbp=0 load_exc=NONE load_val=0x22220000 ts_load=0 ts_after_clr=0` | Duplicate-entry TLB `Status.TS` shutdown/flag missing |
| `FPU_INVALID_FMT_PROBE` | `fmt=18,22,31` → `exc=FPE unimpl=1 fcsr=0x01020800` | **Hangs at `fmt=18`** | Invalid COP1 format hangs instead of raising `FPE` (`Unimplemented`) |
| `RSP_LTV_ADDR3` | `crc=0x3ed2e14b v0=(0x10040203,0x04050607,...)` | `crc=0x54cc41e1 v0=(0x10040000,0x0,0x0,0x0)` | `RSP` `LTV` unaligned element offset mismatch |
| `RSP_SINGLE_STEP` | `st=0x0023` (`HALT\|BROKE`) | `st=0x0021` (`HALT` only) | `RSP` single-step status register bit difference |
| `RSP_DMA_FULL_PENDING` | `dmem0=0x22222222 dmem100=0x11111111` | `dmem0=0x11111111 dmem100=0x33333333` | Pending RSP DMA overwrite/queue ordering mismatch |
| `RDP_CHROMA_KEY` | `crc=0x9f6e1dcb s0=0xdf1f00e0 s1=0x7f7f00e0 s2=0x00ff00e0 s3=0x00ff00ff` | `crc=0x20eced85 s0..s3=0xff0000e0` | RDP chroma-keying output incorrect |
| `RDP_1C_LOD_DY` | `crc=0x9913bcbf c1_dsdy=0x000000e0 c1_dtdy=0x000000e0` | `crc=0x26238dab c1_dsdy=0xb0b0b0e0 c1_dtdy=0x808080e0` | 1-cycle LOD `dsdy`/`dtdy` mismatch |
| `RDP_YUV_FILTCONV` | `crc=0xa8ced8e6 p11=0xe0e0e0e0` | `crc=0x8c24cc6c p11=0x8e0300e0` | YUV filter/convert pixel mismatch |
| `RDP_BILERP01` | `b01_c1=0x0000ffe0 b10_c1=0x000000e0 crc=0x213b0052` | `b01_c1=0x000000e0 b10_c1=0x0000ffe0 crc=0x65fa2528` | `bilerp_type` 0/1 mode swap/mismatch |
| `RDP_NOISE_LEVELS` | `distinct=8 top3_mask=0xff min=0x10 max=0xf0` | `distinct=4 top3_mask=0x3c min=0x50 max=0xb0` | RDP noise generator range truncated (4 levels vs 8) |
| `RDP_TLUT_EDGE` | `bank_px=0x808000e0 lut8_p0=0xa82b84e0 lut32_p0=0xa82b84e0` | `bank_px=0x80ff80e0 lut8_p0=0x000000e0 lut32_p0=0x000000e0` | TLUT bank/edge lookup returns 0 / wrong color |
| `RDP_COPY_UNALIGN_BACK` | `lft0_crc=0x1a44f5eb w0=0xd0df285a` | `lft0_crc=0x77154cdc w0=0xd0df28c3` | Copy-mode `lft=0` edge pixel mismatch |

*(Also observed on Replay 2 before stopping: `CACHE_DCACHE_INDEX_NO_TLB: ok=0 cnt=1 exc=Ok(TLBL) badv=0x00000000`.)*

---

## 2. Environment / Non-Bug Differences

- **`RDRAM_REGS_RAMSIZE`:** 4 MiB Jumper Pak (PAL N64) vs 8 MiB RDRAM (Replay 2).
- **`PIF_EEPROM_WRAP`:** Real cart has no EEPROM (`mutated=0`, `0x88` no-device header); Replay 2 emulates EEPROM (`mutated=1`, `wrapped=0`).
- **`GAMEPAD_NO_PAK_READ_0x02`:** Both recovered cleanly after no-pak read (`pak_wr=1 pak_rd=1 followup_wr=1 followup_rd=1`); only controller ID/button words differed (real pad vs Replay 2 virtual pad).
- **`RDP_ZBUF_4MB_BOUNDARY`:** Skipped on 4 MiB PAL N64; passed (`ok=1 match=1`) on 8 MiB Replay 2.
- **Timing deltas:** `AI_DACRATE_64B`, `AI_BITRATE_64B`, `PI_DMA_PAGE_TIMING`, `PI_DMA_RDRAM_TO_CART_PACING` (`slow_dt=3981` vs `19936`), `CPU_SYNC_WRITEFIFO`, `RSP_BENCH`, `RDP_DPC_COUNTERS`, `RDP_BENCH_256_8X8_1C` (`99966` vs `40745` ticks).

---

## 3. Verified Passing v2 Tests (Matching Real Silicon)

- `MI_REPEAT_SW_OFF0_L16`, `MI_REPEAT_SW_OFF4_L16`, `MI_REPEAT_SW_OFF4_L8`, `MI_REPEAT_SH_OFF2_L12`, `MI_REPEAT_SB_OFF1_L10`
- `PI_DIRECT_READ`, `PI_DMA_UNALIGNED_128B`, `PI_STATUS_RESET_ABORT`
- `RSP_IOFULL`, `RSP_STV_UNALIGNED`, `RSP_RESET_PERSIST`
- `RDP_FORCE_BLEND_A255`, `RDP_COMBINE_NEG_K4K5`, `RDP_COPY_MODE_8B`
- `RDP_FILL16_UNALIGN_CVG`, `RDP_DITHER_MODES`
- `GAMEPAD_PAK_ADDR_CRC5`, `GAMEPAD_RUMBLE_PAK`, `GAMEPAD_TRANSFER_PAK`
