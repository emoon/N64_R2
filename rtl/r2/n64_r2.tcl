# Quartus source list of the N64 core with its R2 wrapper (top: R2_N64_Block), to be sourced from a
# project script. The SDC files listed here name registers only; the project defines the clocks.
# Library "mem": the core instantiates these entities as mem.<name>. Everything else is in "work".

set n64_rtl [file dirname [file dirname [file normalize [info script]]]]

foreach f {
    ram_sdp.sv
} {
    set_global_assignment -name SYSTEMVERILOG_FILE $n64_rtl/$f -library mem
}

foreach f {
    RamMLAB.vhd
    Shiftreg.vhd
    SyncFifoFallThrough.vhd
    SyncFifoFallThroughMLAB.vhd
} {
    set_global_assignment -name VHDL_FILE $n64_rtl/$f -library mem
}

foreach f {
    ram_tdp.sv
    ram_tdp_mixed.sv
    dcache_data.sv
    r2/r2_n64_pkg.sv
    r2/n64_cdc_word.sv
    r2/n64_reset_sync.sv
    r2/r2_n64_regs.sv
    r2/n64_hram_chan.sv
    r2/n64_hram_capsync.sv
    r2/n64_hram_chip.sv
    r2/n64_hram4.sv
    r2/n64_cdc_fifo.sv
    r2/n64_hram_rdram.sv
    r2/n64_hram_cart.sv
    r2/n64_hram_mem.sv
    r2/n64_toggle_sync.sv
    r2/n64_hram_regs_pkg.sv
    r2/n64_hram_regs.sv
    r2/n64_hram_host.sv
    r2/n64_pc_trace.sv
} {
    set_global_assignment -name SYSTEMVERILOG_FILE $n64_rtl/$f
}

# order matters: packages before their users
foreach f {
    functions.vhd
    export.vhd
    cpu_instrcache.vhd
    cpu_datacache.vhd
    divider.vhd
    cpu_TLB_instr.vhd
    cpu_TLB_data.vhd
    cpu_cop0.vhd
    cpu_mul.vhd
    cpu_FPU_sqrt.vhd
    cpu_FPU.vhd
    cpu.vhd
    memorymux.vhd
    Gamepad.vhd
    keyboard_scanner.vhd
    PIF_cic6105.vhd
    pifrom.vhd
    PIF.vhd
    RSP_package.vhd
    RSP_divtable.vhd
    RSP_divsqrt.vhd
    RSP_vector.vhd
    RSP_core.vhd
    RSP.vhd
    PI_DD.vhd
    PI.vhd
    VI_package.vhd
    VI_overlay.vhd
    VI_videoout_async.vhd
    VI_linefetch.vhd
    VI_lineProcess.vhd
    VI_filter_pen.vhd
    VI_filter.vhd
    VI_sqrt.vhd
    VI_outProcess.vhd
    VI_videoout.vhd
    VI.vhd
    AI.vhd
    SI.vhd
    RI.vhd
    MI.vhd
    RDRAMRegs.vhd
    RDP_package.vhd
    RDP_command.vhd
    RDP_raster_perspcorr.vhd
    RDP_raster.vhd
    RDP_TexCoordClamp.vhd
    RDP_TexTile.vhd
    RDP_TexSingle.vhd
    RDP_TexFetch.vhd
    RDP_FBread.vhd
    RDP_DitherFetch.vhd
    RDP_CombineColor.vhd
    RDP_CombineAlpha.vhd
    RDP_BlendColor.vhd
    RDP_Zbuffer.vhd
    RDP_DitherCalc.vhd
    RDP_RGBACorrection.vhd
    RDP_PerspCorr.vhd
    RDP_LOD.vhd
    RDP_pipeline.vhd
    RDP.vhd
    DDR3Mux.vhd
    SDRamMux.vhd
    statemanager.vhd
    savestates.vhd
    savemem.vhd
    n64top.vhd
} {
    set_global_assignment -name VHDL_FILE $n64_rtl/$f
}

set_global_assignment -name SYSTEMVERILOG_FILE $n64_rtl/r2/R2_N64_Block.sv

set_global_assignment -name SDC_FILE $n64_rtl/dcache_data.sdc
set_global_assignment -name SDC_FILE $n64_rtl/r2/n64_r2.sdc
