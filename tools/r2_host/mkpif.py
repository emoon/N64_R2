#!/usr/bin/env python3
"""A minimal PIF ROM image for the N64 core: boot code written from scratch, not the console's.

It does what the console's boot code leaves for the cartridge's IPL3: CPU status set, the first 4 KiB of
the cartridge in the RSP's memory, the registers IPL3 expects, then a jump to 0xA4000040. The core's PIF
state machine answers the CIC exchange by itself. The output is one 2 KiB image; write it with
`n64_host pif <file> <image>` for each region that is used.

Usage: mkpif.py <out.bin> [--cic 0..9] [--tv 0|1|2]    (cic: the core's CICTYPE code; tv: 0 PAL, 1 NTSC, 2 MPAL)
--cic 6 and 7 (the 6105 and 7105 chips) are untested.
"""
import argparse
import struct

# seed of each CIC code, from the table in rtl/PIF.vhd
SEED = {0: 0x3F, 1: 0x3F, 2: 0x3F, 3: 0x3F, 4: 0x78, 5: 0x78, 6: 0x91, 7: 0x91, 8: 0x85, 9: 0x85}

ZERO, T0, T1, T2, T3, T4, S3, S4, S5, S6, S7, SP, RA = 0, 8, 9, 10, 11, 12, 19, 20, 21, 22, 23, 29, 31


def lui(rt, imm): return 0x3C000000 | rt << 16 | imm
def ori(rt, rs, imm): return 0x34000000 | rs << 21 | rt << 16 | imm
def addiu(rt, rs, imm): return 0x24000000 | rs << 21 | rt << 16 | (imm & 0xFFFF)
def lw(rt, base, off): return 0x8C000000 | base << 21 | rt << 16 | off
def sw(rt, base, off): return 0xAC000000 | base << 21 | rt << 16 | off
def bne(rs, rt, off): return 0x14000000 | rs << 21 | rt << 16 | (off & 0xFFFF)
def jr(rs): return rs << 21 | 8
def mtc0(rt, rd): return 0x40800000 | rt << 16 | rd << 11
NOP = 0


def load32(rt, value): return [lui(rt, value >> 16), ori(rt, rt, value & 0xFFFF)]


def program(cic, tv):
    code = []
    code += load32(T0, 0x34000000) + [mtc0(T0, 12)]   # Status
    code += load32(T0, 0x0006E463) + [mtc0(T0, 16)]   # Config
    code += load32(T0, 0xB0000000)                    # cartridge, uncached
    code += load32(T1, 0xA4000000)                    # RSP data memory
    code += load32(T2, 0xA4001000)
    code += [lw(T4, T0, 0), addiu(T0, T0, 4), sw(T4, T1, 0), addiu(T1, T1, 4), bne(T1, T2, -5), NOP]  # back to the lw
    code += load32(T3, 0xA4000040)
    code += [ori(S3, ZERO, 0), ori(S4, ZERO, tv), ori(S5, ZERO, 0), ori(S6, ZERO, SEED[cic]), ori(S7, ZERO, 0)]
    code += load32(SP, 0xA4001FF0) + load32(RA, 0xA4001550)
    code += [jr(T3), NOP]
    return code


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--cic", type=int, default=1, choices=sorted(SEED), help="CICTYPE code; 6 and 7 are untested")
    ap.add_argument("--tv", type=int, default=1, choices=(0, 1, 2), help="0 PAL, 1 NTSC, 2 MPAL")
    a = ap.parse_args()
    code = program(a.cic, a.tv)
    image = b"".join(struct.pack(">I", w) for w in code).ljust(2048, b"\0")
    with open(a.out, "wb") as f:
        f.write(image)
    print(f"{a.out}: {len(code)} instructions, 2048 bytes")


if __name__ == "__main__":
    main()
