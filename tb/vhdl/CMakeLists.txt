# GHDL VHDL-2008 regression testbenches.
# Skips cleanly when ghdl is not available so Verilator builds remain unaffected.

if(NOT GHDL_EXECUTABLE)
    if(DEFINED ENV{GHDL} AND NOT "$ENV{GHDL}" STREQUAL "")
        if(IS_ABSOLUTE "$ENV{GHDL}")
            if(EXISTS "$ENV{GHDL}" AND NOT IS_DIRECTORY "$ENV{GHDL}")
                set(GHDL_EXECUTABLE "$ENV{GHDL}" CACHE FILEPATH "GHDL executable" FORCE)
            endif()
        else()
            find_program(GHDL_EXECUTABLE NAMES "$ENV{GHDL}")
        endif()
    else()
        find_program(GHDL_EXECUTABLE NAMES ghdl)
    endif()
endif()

if(NOT GHDL_EXECUTABLE)
    message(STATUS "ghdl not found; skipping VHDL testbenches")
    return()
endif()

message(STATUS "Found GHDL: ${GHDL_EXECUTABLE}")

set(GHDL_RUNNER "${CMAKE_CURRENT_SOURCE_DIR}/run_ghdl.sh")
set(GHDL_MEM_ARGS
    --mem "${CMAKE_CURRENT_SOURCE_DIR}/mem/ram_sdp.vhd"
    --mem "${CMAKE_CURRENT_SOURCE_DIR}/mem/RamMLAB.vhd"
    --mem "${CMAKE_CURRENT_SOURCE_DIR}/mem/Shiftreg.vhd"
    --mem "${CMAKE_CURRENT_SOURCE_DIR}/mem/SyncFifoFallThrough.vhd"
    --mem "${CMAKE_SOURCE_DIR}/rtl/SyncFifoFallThroughMLAB.vhd"
)

set(RDP_RTL_SOURCES
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_package.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_command.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_raster_perspcorr.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_raster.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_TexCoordClamp.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_TexTile.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_TexSingle.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_TexFetch.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_FBread.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_DitherFetch.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_CombineColor.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_CombineAlpha.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_BlendColor.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_Zbuffer.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_DitherCalc.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_RGBACorrection.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_PerspCorr.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_LOD.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_pipeline.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP.vhd
)

# Register a VHDL-2008 testbench executed via GHDL.
# Usage: add_ghdl_test(<name> <top_entity> [WITH_MEM] <sources...>)
function(add_ghdl_test name top_entity)
    cmake_parse_arguments(GHDL_TEST "WITH_MEM" "" "" ${ARGN})
    set(mem_args)
    if(GHDL_TEST_WITH_MEM)
        set(mem_args ${GHDL_MEM_ARGS})
    endif()
    add_test(
        NAME vhdl_${name}
        COMMAND ${GHDL_RUNNER}
            --ghdl "${GHDL_EXECUTABLE}"
            --workdir "${CMAKE_CURRENT_BINARY_DIR}/work_${name}"
            --top "${top_entity}"
            ${mem_args}
            -- ${GHDL_TEST_UNPARSED_ARGUMENTS}
    )
endfunction()

add_ghdl_test(mem_ram_sdp tb_mem_ram_sdp WITH_MEM
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_mem_ram_sdp.vhd
)

add_ghdl_test(rdp_combine_color tb_rdp_combine_color
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_package.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDP_CombineColor.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rdp_combine_color.vhd
)

add_ghdl_test(gamepad tb_gamepad
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_SOURCE_DIR}/rtl/Gamepad.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_gamepad.vhd
)

add_ghdl_test(si_pif tb_si_pif WITH_MEM
    ${CMAKE_CURRENT_SOURCE_DIR}/ram_tdp_mixed.vhd
    ${CMAKE_SOURCE_DIR}/rtl/pifrom.vhd
    ${CMAKE_SOURCE_DIR}/rtl/PIF_cic6105.vhd
    ${CMAKE_SOURCE_DIR}/rtl/PIF.vhd
    ${CMAKE_SOURCE_DIR}/rtl/SI.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_si_pif.vhd
)

add_ghdl_test(rdram_regs tb_rdram_regs WITH_MEM
    ${CMAKE_SOURCE_DIR}/rtl/MI.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RDRAMRegs.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rdram_regs.vhd
)

add_ghdl_test(ai tb_ai
    ${CMAKE_SOURCE_DIR}/rtl/AI.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_ai.vhd
)

add_ghdl_test(pi tb_pi WITH_MEM
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/ram_tdp.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/ram_tdp_mixed.vhd
    ${CMAKE_SOURCE_DIR}/rtl/PI_DD.vhd
    ${CMAKE_SOURCE_DIR}/rtl/PI.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_pi.vhd
)

add_ghdl_test(cpu_cop0 tb_cpu_cop0 WITH_MEM
    ${CMAKE_SOURCE_DIR}/rtl/export.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_TLB_instr.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_TLB_data.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_cop0.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_cpu_cop0.vhd
)

set(CPU_RTL_SOURCES
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_SOURCE_DIR}/rtl/export.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/dcache_data.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/cpu_mul_stub.vhd
    ${CMAKE_SOURCE_DIR}/rtl/divider.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_TLB_instr.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_TLB_data.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_cop0.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_instrcache.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_datacache.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_FPU_sqrt.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_FPU.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu.vhd
)

add_ghdl_test(cpu_fpu tb_cpu_fpu WITH_MEM
    ${CPU_RTL_SOURCES}
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_cpu_fpu.vhd
)

add_ghdl_test(cpu_watch_tlb tb_cpu_watch_tlb WITH_MEM
    ${CPU_RTL_SOURCES}
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_cpu_watch_tlb.vhd
)

add_ghdl_test(cpu_re tb_cpu_re WITH_MEM
    ${CPU_RTL_SOURCES}
    ${CMAKE_SOURCE_DIR}/rtl/memorymux.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_cpu_re.vhd
)

add_ghdl_test(vi tb_vi WITH_MEM
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_package.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_filter_pen.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_filter.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_linefetch.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_lineProcess.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_sqrt.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_outProcess.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/vi_overlay_stub.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_videoout_async.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI_videoout.vhd
    ${CMAKE_SOURCE_DIR}/rtl/VI.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_vi.vhd
)

add_ghdl_test(cpu_instrcache tb_cpu_instrcache WITH_MEM
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_instrcache.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_cpu_instrcache.vhd
)

add_ghdl_test(cpu_datacache tb_cpu_datacache WITH_MEM
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/dcache_data.vhd
    ${CMAKE_SOURCE_DIR}/rtl/cpu_datacache.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_cpu_datacache.vhd
)

add_ghdl_test(rdp_dpc tb_rdp_dpc WITH_MEM
    ${RDP_RTL_SOURCES}
    ${CMAKE_CURRENT_SOURCE_DIR}/rdp_tb_pkg.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rdp_dpc.vhd
)

add_ghdl_test(rdp_render tb_rdp_render WITH_MEM
    ${RDP_RTL_SOURCES}
    ${CMAKE_CURRENT_SOURCE_DIR}/rdp_tb_pkg.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rdp_render.vhd
)

add_ghdl_test(rdp_hwtest_v2 tb_rdp_hwtest_v2 WITH_MEM
    ${RDP_RTL_SOURCES}
    ${CMAKE_CURRENT_SOURCE_DIR}/rdp_tb_pkg.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rdp_hwtest_v2.vhd
)

add_ghdl_test(rdp_nosync_env tb_rdp_nosync_env WITH_MEM
    ${RDP_RTL_SOURCES}
    ${CMAKE_CURRENT_SOURCE_DIR}/rdp_tb_pkg.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rdp_nosync_env.vhd
)

add_ghdl_test(rdp_span_test tb_rdp_span_test WITH_MEM
    ${RDP_RTL_SOURCES}
    ${CMAKE_SOURCE_DIR}/rtl/memorymux.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/rdp_tb_pkg.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rdp_span_test.vhd
)

add_ghdl_test(mi_ebus tb_mi_ebus WITH_MEM
    ${RDP_RTL_SOURCES}
    ${CMAKE_SOURCE_DIR}/rtl/MI.vhd
    ${CMAKE_SOURCE_DIR}/rtl/SDRamMux.vhd
    ${CMAKE_SOURCE_DIR}/rtl/memorymux.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/rdp_tb_pkg.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_mi_ebus.vhd
)

add_ghdl_test(rsp tb_rsp WITH_MEM
    ${CMAKE_SOURCE_DIR}/rtl/functions.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/ram_tdp.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/ram_tdp_mixed.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RSP_package.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RSP_divtable.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RSP_divsqrt.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RSP_vector.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RSP_core.vhd
    ${CMAKE_SOURCE_DIR}/rtl/RSP.vhd
    ${CMAKE_CURRENT_SOURCE_DIR}/tb_rsp.vhd
)
