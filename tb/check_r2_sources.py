#!/usr/bin/env python3
"""Checks that hand-kept copies still match what they copy:
  - tb/n64top_stub.sv has the ports of the n64top entity in rtl/n64top.vhd, with the same widths
  - every file named in rtl/r2/n64_r2.tcl exists, and every source file in rtl/ is named there
  - the register names rtl/r2/n64_r2.sdc and rtl/dcache_data.sdc match exist in the sources
Usage: check_r2_sources.py <repository root>
"""
import re
import sys
from pathlib import Path

root = Path(sys.argv[1])
errors = []


def vhdl_ports():
    text = (root / "rtl/n64top.vhd").read_text()
    text = re.sub(r"--.*", "", text[text.index("port"):text.index("end entity")])
    ports = {}
    for name, kind in re.findall(r"(\w+)\s*:\s*(?:in|out)\s+([^;:=]+)", text):
        span = re.search(r"(\d+)\s+downto\s+(\d+)", kind)
        upto = re.search(r"range\s+(\d+)\s+to\s+(\d+)", kind)
        if span:
            ports[name] = int(span.group(1)) - int(span.group(2)) + 1
        elif upto:
            ports[name] = max(1, int(upto.group(2)).bit_length())
        else:
            ports[name] = 1
    return ports


def stub_ports():
    text = (root / "tb/n64top_stub.sv").read_text()
    ports = {}
    for span, name in re.findall(r"^\s*(?:input|output)\s+logic\s*(\[\d+:\d+\])?\s*(\w+)", text, re.M):
        ports[name] = int(span[1:span.index(":")]) + 1 if span else 1
    return ports


def check_stub():
    vhdl, stub = vhdl_ports(), stub_ports()
    for name in sorted(vhdl.keys() | stub.keys()):
        if vhdl.get(name) != stub.get(name):
            errors.append(f"port {name}: {vhdl.get(name)} bits in n64top.vhd, {stub.get(name)} in n64top_stub.sv")


def check_source_list():
    listed = set(re.findall(r"^\s+([\w/]+\.(?:sv|vhd))\s*$", (root / "rtl/r2/n64_r2.tcl").read_text(), re.M))
    listed.add("r2/R2_N64_Block.sv")
    present = {p.relative_to(root / "rtl").as_posix() for p in (root / "rtl").rglob("*") if p.suffix in (".sv", ".vhd")}
    for name in sorted(listed - present):
        errors.append(f"n64_r2.tcl names {name}, which does not exist")
    for name in sorted(present - listed):
        errors.append(f"rtl/{name} is not in n64_r2.tcl")


def check_sdc_names():
    wanted = {
        "rtl/r2/R2_N64_Block.sv": ["u_regs", "u_mem"],
        "rtl/r2/n64_hram_mem.sv": ["u_rdram", "u_cart", "u_hram4"],
        "rtl/r2/n64_hram_rdram.sv": ["u_cmd", "u_rsp"],
        "rtl/r2/n64_hram_cart.sv": ["u_req", "u_rsp"],
        "rtl/r2/n64_cdc_fifo.sv": ["wgray", "wbin", "wgray_r1", "rgray", "rbin", "rgray_w1"],
        "rtl/r2/n64_hram4.sv": ["u_capsync"],
        "rtl/r2/n64_hram_capsync.sv": ["cap_wr_gray", "wr_gray_s0"],
        "rtl/r2/r2_n64_regs.sv": ["u_write"],
        "rtl/r2/n64_cdc_word.sv": ["data_q", "o_data", "req_q", "req_sync", "ack_q", "ack_sync"],
        "rtl/cpu.vhd": ["icpu_datacache"],
        "rtl/cpu_datacache.vhd": ["icache"],
        "rtl/dcache_data.sv": ["fill_arrived", "fill_waiting"],
    }
    sdc = (root / "rtl/r2/n64_r2.sdc").read_text() + (root / "rtl/dcache_data.sdc").read_text()
    for path, names in wanted.items():
        text = (root / path).read_text()
        for name in names:
            if not re.search(rf"\b{name}\b", text, re.I):
                errors.append(f"{path} has no {name}, which an SDC file matches")
            if name not in sdc:
                errors.append(f"no SDC file names {name} any more; update this check")


check_stub()
check_source_list()
check_sdc_names()
for e in errors:
    print("FAIL", e)
sys.exit(1 if errors else 0)
