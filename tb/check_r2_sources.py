#!/usr/bin/env python3
"""Checks that hand-kept copies still match what they copy:
  - tb/n64top_stub.sv has the ports of the n64top entity in rtl/n64top.vhd, with the same widths
  - use2Xclock keeps its VHDL default of '1' (a value set from SystemVerilog reaches the std_logic generic as 'X')
  - every file named in rtl/r2/n64_r2.tcl exists, and every source file in rtl/ is named there
  - the register names rtl/r2/n64_r2.sdc and rtl/dcache_data.sdc match exist in the sources
  - the register offsets in tools/r2_host/n64_host.c are those of rtl/r2/r2_n64_pkg.sv and rtl/r2/n64_hram_regs_pkg.sv
  - the state names that n64_host's dbg prints are in the order of the RTL's enums
Usage: check_r2_sources.py <repository root>
"""
import re
import sys
from pathlib import Path

def strip_vhdl_comments(text):
    return re.sub(r"--.*", "", text)


def strip_sv_comments(text):
    return re.sub(r"//.*", "", text)


root = Path(sys.argv[1])
errors = []


def vhdl_ports():
    text = (root / "rtl/n64top.vhd").read_text()
    text = strip_vhdl_comments(text[text.index("port"):text.index("end entity")])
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


def check_use2xclock():
    vhdl = strip_vhdl_comments((root / "rtl/n64top.vhd").read_text())
    if not re.search(r"use2Xclock\s*:\s*std_logic\s*:=\s*'1'", vhdl):
        errors.append("rtl/n64top.vhd: the generic use2Xclock needs the default := '1'")
    for top in ("rtl/r2/R2_N64_Block.sv", "rtl/r2/r2_n64_persona.sv"):
        block = (root / top).read_text()
        if re.search(r"n64top\s*#", block):
            errors.append(f"{top} sets a parameter of n64top: a SystemVerilog value reaches a std_logic generic as 'X'")


def check_source_list():
    listed = set(re.findall(r"^\s+([\w/]+\.(?:sv|vhd))\s*$", (root / "rtl/r2/n64_r2.tcl").read_text(), re.M))
    listed.update({"r2/R2_N64_Block.sv", "r2/n64_pr_rdram.sv", "r2/n64_pr_cart.sv", "r2/r2_n64_persona.sv"})
    present = {p.relative_to(root / "rtl").as_posix() for p in (root / "rtl").rglob("*") if p.suffix in (".sv", ".vhd")}
    for name in sorted(listed - present):
        errors.append(f"n64_r2.tcl names {name}, which does not exist")
    for name in sorted(present - listed):
        errors.append(f"rtl/{name} is not in n64_r2.tcl")


def check_sdc_names():
    wanted = {
        "rtl/r2/R2_N64_Block.sv": ["u_regs", "u_mem"],
        "rtl/r2/r2_n64_persona.sv": ["u_regs", "u_rdram", "u_cart"],
        "rtl/r2/n64_pr_rdram.sv": ["u_cmd", "u_rsp"],
        "rtl/r2/n64_pr_cart.sv": ["u_req", "u_rsp"],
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
    sdc = ((root / "rtl/r2/n64_r2.sdc").read_text()
           + (root / "rtl/r2/n64_pr.sdc").read_text()
           + (root / "rtl/dcache_data.sdc").read_text())
    for path, names in wanted.items():
        text = (root / path).read_text()
        for name in names:
            if not re.search(rf"\b{name}\b", text, re.I):
                errors.append(f"{path} has no {name}, which an SDC file matches")
            if name not in sdc:
                errors.append(f"no SDC file names {name} any more; update this check")


def package_offsets():
    """REG_ name -> offset. Two names may share an offset (one for the read side, one for the write side)."""
    text = (root / "rtl/r2/r2_n64_pkg.sv").read_text() + (root / "rtl/r2/n64_hram_regs_pkg.sv").read_text()
    return {name: int(value, 16) for name, value in re.findall(r"localparam\s+logic\s*\[7:0\]\s+REG_(\w+)\s*=\s*8'h(\w+)", text)}


def check_host_offsets():
    package = package_offsets()
    host = (root / "tools/r2_host/n64_host.c").read_text()
    # R_CAP_ names are the platform's capture stage, which has no package here.
    found = [(n, int(v, 16)) for n, v in re.findall(r"^#define\s+R_(\w+)\s+0x(\w+?)u\b", host, re.M) if not n.startswith("CAP_")]
    if not found:
        errors.append("n64_host.c: no R_ register defines found; update this check")
    for name, offset in found:
        # the tool leaves HRAM_ out of the memory port's names
        wanted = next((package[n] for n in (name, "HRAM_" + name) if n in package), None)
        if wanted is None:
            errors.append(f"n64_host.c: R_{name} has no REG_{name} in the register packages")
        elif wanted != offset:
            errors.append(f"n64_host.c: R_{name} is 0x{offset:02X}, the package has 0x{wanted:02X}")


def vhdl_enum(path, type_name):
    text = strip_vhdl_comments((root / path).read_text())
    body = re.search(rf"type\s+{type_name}\s+is\s*\(([^)]*)\)", text)
    return re.findall(r"\w+", body.group(1)) if body else []


def sv_enum(path, type_name, prefix):
    text = strip_sv_comments((root / path).read_text())
    body = re.search(rf"typedef\s+enum[^{{]*\{{([^}}]*)\}}\s*{type_name}\s*;", text)
    return [name.removeprefix(prefix) for name in re.findall(r"\w+", body.group(1))] if body else []


def check_host_state_names():
    host = (root / "tools/r2_host/n64_host.c").read_text()
    tables = {
        "kSequencerNames": ("rtl/savestates.vhd", vhdl_enum("rtl/savestates.vhd", "tstate")),
        "kSdramMuxNames": ("rtl/SDRamMux.vhd", vhdl_enum("rtl/SDRamMux.vhd", "tstate")),
        "kChipStateNames": ("rtl/r2/n64_hram_chip.sv", sv_enum("rtl/r2/n64_hram_chip.sv", "tx_state_t", "TX_")),
    }
    for table, (path, states) in tables.items():
        body = re.search(rf"{table}\[\]\s*=\s*\{{([^}}]*)\}}", host)
        names = re.findall(r'"(\w+)"', body.group(1)) if body else []
        if not states or names != states:
            errors.append(f"n64_host.c: {table} is {names}, the states in {path} are {states}")


check_stub()
check_use2xclock()
check_source_list()
check_sdc_names()
check_host_offsets()
check_host_state_names()
for e in errors:
    print("FAIL", e)
sys.exit(1 if errors else 0)
