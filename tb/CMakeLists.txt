# Verilator tests for the SystemVerilog parts of the core. The VHDL core itself is not simulated here.

set(ram_rtl
    ${CMAKE_SOURCE_DIR}/rtl/ram_sdp.sv
    ${CMAKE_SOURCE_DIR}/rtl/ram_tdp.sv
    ${CMAKE_SOURCE_DIR}/rtl/ram_tdp_mixed.sv
)

# ram_sdp in one shape. Half-periods are in testbench ticks.
function(add_ram_sdp_test name addr_width data_width sel_width wr_half rd_half)
    add_executable(tb_${name} tb_ram_sdp.cpp)
    target_compile_definitions(tb_${name} PRIVATE
        TB_ADDR_WIDTH=${addr_width} TB_DATA_WIDTH=${data_width} TB_SEL_WIDTH=${sel_width}
        TB_WR_HALF=${wr_half} TB_RD_HALF=${rd_half})
    verilate(tb_${name} TOP_MODULE ram_sdp PREFIX Vram SOURCES ${ram_rtl}
        VERILATOR_ARGS -Wall -O3
            -Gaddr_width=${addr_width} -Gdata_width=${data_width} -Gsel_width=${sel_width})
    add_test(NAME ${name} COMMAND tb_${name})
endfunction()

# tb_ram_tdp.cpp on `top`; the testbench shape is given by `defines`, the module's by `params`.
function(add_ram_tdp_tb name top defines params)
    add_executable(tb_${name} tb_ram_tdp.cpp)
    target_compile_definitions(tb_${name} PRIVATE ${defines})
    verilate(tb_${name} TOP_MODULE ${top} PREFIX Vram SOURCES ${ram_rtl}
        VERILATOR_ARGS -Wall -O3 ${params})
    add_test(NAME ${name} COMMAND tb_${name})
endfunction()

function(add_ram_tdp_test name addr_width data_width)
    add_ram_tdp_tb(${name} ram_tdp
        "TB_ADDR_WIDTH_A=${addr_width};TB_DATA_WIDTH_A=${data_width};TB_ADDR_WIDTH_B=${addr_width};TB_DATA_WIDTH_B=${data_width}"
        "-Gaddr_width=${addr_width};-Gdata_width=${data_width}")
endfunction()

function(add_ram_tdp_mixed_test name addr_width_a data_width_a addr_width_b data_width_b byteena_a)
    add_ram_tdp_tb(${name} ram_tdp_mixed
        "TB_ADDR_WIDTH_A=${addr_width_a};TB_DATA_WIDTH_A=${data_width_a};TB_ADDR_WIDTH_B=${addr_width_b};TB_DATA_WIDTH_B=${data_width_b};TB_BYTEENA_A=${byteena_a}"
        "-Gaddr_width_a=${addr_width_a};-Gdata_width_a=${data_width_a};-Gaddr_width_b=${addr_width_b};-Gdata_width_b=${data_width_b};-Gwidth_byteena_a=${byteena_a}")
endfunction()

# Shapes follow the core's instances, with the deep ones made shallower so words collide often.
add_ram_sdp_test(ram_sdp_same_clock     6 24 0 2 2)  # VI filter RAM, TMEM, D-cache tags
add_ram_sdp_test(ram_sdp_two_clocks     6 24 0 3 5)  # VI out RAM
add_ram_sdp_test(ram_sdp_half_read      5 64 1 2 3)  # RDP frame buffer, VI line RAM, I-cache
add_ram_sdp_test(ram_sdp_quarter_read   5 64 2 2 4)  # RDP Z buffer
add_ram_sdp_test(ram_sdp_2bit_read      4 32 4 2 2)  # VI 9th-bit line RAM

add_ram_tdp_test(ram_tdp                      5 16)         # 64DD sectors, RSP DMEM
add_ram_tdp_mixed_test(ram_tdp_mixed_32_8     4 32 6  8 1)  # PIF RAM, EEPROM
add_ram_tdp_mixed_test(ram_tdp_mixed_32_16    5 32 6 16 1)  # save sector buffer, flash page
add_ram_tdp_mixed_test(ram_tdp_mixed_64be_32  4 64 5 32 8)  # RSP IMEM

# dcache_data with the CPU clock and the fill clock in the given half-periods, the fill clock
# leading by `fill_phase` ticks. `held_min` below 2 commits too early and expects the module to object.
function(add_dcache_data_test name clock_half fill_half fill_phase held_min)
    add_executable(tb_${name} tb_dcache_data.cpp)
    target_compile_definitions(tb_${name} PRIVATE VL_USER_STOP
        TB_CLOCK_HALF=${clock_half} TB_FILL_HALF=${fill_half} TB_FILL_PHASE=${fill_phase} TB_HELD_MIN=${held_min})
    verilate(tb_${name} TOP_MODULE dcache_data PREFIX Vdcache
        SOURCES ${CMAKE_SOURCE_DIR}/rtl/dcache_data.sv ${CMAKE_SOURCE_DIR}/rtl/ram_tdp.sv
        VERILATOR_ARGS -Wall -O3 --assert)
    add_test(NAME ${name} COMMAND tb_${name})
endfunction()

add_dcache_data_test(dcache_data_ddr3_clocks    4 3 0 2)  # 93.75 MHz CPU, 125 MHz fill, edges meet every 32 ns
add_dcache_data_test(dcache_data_faster_fill    7 3 0 2)  # fill clock unrelated and faster
add_dcache_data_test(dcache_data_slower_fill    3 5 0 2)  # fill clock slower
add_dcache_data_test(dcache_data_offset_fill    4 3 1 2)  # edges never meet
add_dcache_data_test(dcache_data_early_commit   4 3 0 1)  # commit one edge early: the module must stop it
add_dcache_data_test(dcache_data_unseen_commit  4 3 1 0)  # commit before any edge saw the second word

# r2_n64_regs with the host clock and the core clock in the given half-periods, the core clock
# leading by `core_phase` ticks.
set(r2_n64_regs_rtl
    ${CMAKE_SOURCE_DIR}/rtl/r2/r2_n64_pkg.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_cdc_word.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/r2_n64_regs.sv
)

function(add_r2_n64_regs_test name host_half core_half core_phase)
    add_executable(tb_${name} tb_r2_n64_regs.cpp)
    target_compile_definitions(tb_${name} PRIVATE
        TB_HOST_HALF=${host_half} TB_CORE_HALF=${core_half} TB_CORE_PHASE=${core_phase})
    verilate(tb_${name} TOP_MODULE r2_n64_regs PREFIX Vregs SOURCES ${r2_n64_regs_rtl}
        VERILATOR_ARGS -Wall -O3)
    add_test(NAME ${name} COMMAND tb_${name})
endfunction()

add_r2_n64_regs_test(r2_n64_regs_r2_clocks    5 8 0)  # 100 MHz host, 62.5 MHz core
add_r2_n64_regs_test(r2_n64_regs_offset       5 8 3)  # the same, edges apart
add_r2_n64_regs_test(r2_n64_regs_slow_host    9 4 1)  # host slower than the core
add_r2_n64_regs_test(r2_n64_regs_same_clock   4 4 0)  # every edge shared

# n64_hram4 against four chip models. `cap_phase` is how many quarter clocks the capture clock
# trails the controller clock, `cap_dly` the read delay setting that goes with it. Further
# arguments are definitions for the test (its latencies).
set(n64_hram_rtl
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_chan.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_capsync.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_chip.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram4.sv
)

# The chips' power-up and reset waits are cut short for the tests.
set(n64_hram_verilator_args -Wall -Wno-DECLFILENAME -O3 --assert -GPU_WAIT_CYC=50 -GRST_WAIT_CYC=20)

function(add_n64_hram4_test name cap_phase cap_dly)
    add_executable(tb_${name} tb_n64_hram4.cpp)
    target_compile_definitions(tb_${name} PRIVATE VL_USER_STOP TB_CAP_PHASE=${cap_phase} TB_CAP_DLY=${cap_dly} ${ARGN})
    verilate(tb_${name} TOP_MODULE n64_hram4 PREFIX Vhram4 SOURCES ${n64_hram_rtl}
        VERILATOR_ARGS ${n64_hram_verilator_args})
    add_test(NAME ${name} COMMAND tb_${name})
endfunction()

add_n64_hram4_test(n64_hram4            1 7)
add_n64_hram4_test(n64_hram4_late_clock 3 8)
# read latency 6 (MR0 0x2c), write latency 5 (MR4 0x40), three clocks between commands
add_n64_hram4_test(n64_hram4_latencies  1 7 TB_RLAT=6 TB_MR0=0x2c TB_WLAT=5 TB_MR4=0x40 TB_TCPH=3)

# n64_hram_mem: both memory ports of the core in front of four chip models. `core_phase` moves
# the core clocks against the HyperRAM clock, in quarter nanoseconds. Further arguments are
# definitions for the test (its capture clock).
set(n64_hram_mem_rtl
    ${n64_hram_rtl}
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_cdc_fifo.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_rdram.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_cart.sv
    ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_mem.sv
)

function(add_n64_hram_mem_test name core_phase)
    add_executable(tb_${name} tb_n64_hram_mem.cpp)
    target_compile_definitions(tb_${name} PRIVATE VL_USER_STOP TB_CORE_PHASE=${core_phase} TB_RUN_NS=3000000 ${ARGN})
    verilate(tb_${name} TOP_MODULE n64_hram_mem PREFIX Vmem SOURCES ${n64_hram_mem_rtl}
        VERILATOR_ARGS ${n64_hram_verilator_args} -Wno-PINCONNECTEMPTY)
    add_test(NAME ${name} COMMAND tb_${name})
endfunction()

add_n64_hram_mem_test(n64_hram_mem        0)
add_n64_hram_mem_test(n64_hram_mem_offset 7)
add_n64_hram_mem_test(n64_hram_mem_late_clock 0 TB_CAP_PHASE=15 TB_CAP_DLY=8)  # capture clock 270 degrees behind

# R2_N64_Block around a port-compatible stand-in for the VHDL core.
add_executable(tb_r2_n64_block tb_r2_n64_block.cpp)
verilate(tb_r2_n64_block TOP_MODULE R2_N64_Block PREFIX Vblock
    SOURCES ${r2_n64_regs_rtl} ${n64_hram_mem_rtl} ${CMAKE_SOURCE_DIR}/rtl/r2/n64_reset_sync.sv
            ${CMAKE_SOURCE_DIR}/rtl/r2/n64_toggle_sync.sv
            ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_regs_pkg.sv ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_regs.sv
            ${CMAKE_SOURCE_DIR}/rtl/r2/n64_hram_host.sv ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pc_trace.sv
            ${CMAKE_CURRENT_SOURCE_DIR}/n64top_stub.sv ${CMAKE_SOURCE_DIR}/rtl/r2/R2_N64_Block.sv
    VERILATOR_ARGS -Wall -Wno-PINCONNECTEMPTY -Wno-DECLFILENAME -Wno-PROCASSINIT -O3 --public-flat-rw)
add_test(NAME r2_n64_block COMMAND tb_r2_n64_block)

# Unified PR memory bridges (n64_pr_rdram + n64_pr_cart).
add_executable(tb_n64_pr_mem n64_pr_mem_tb.cpp)
verilate(tb_n64_pr_mem TOP_MODULE n64_pr_rdram PREFIX Vn64_pr_rdram
    SOURCES ${CMAKE_SOURCE_DIR}/rtl/r2/n64_cdc_fifo.sv ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pr_rdram.sv
    VERILATOR_ARGS -Wall -O3)
verilate(tb_n64_pr_mem TOP_MODULE n64_pr_cart PREFIX Vn64_pr_cart
    SOURCES ${CMAKE_SOURCE_DIR}/rtl/r2/n64_cdc_fifo.sv ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pr_cart.sv
    VERILATOR_ARGS -Wall -O3)
add_test(NAME n64_pr_mem COMMAND tb_n64_pr_mem)

# Pipelined read burst throughput regression test for n64_pr_rdram (#34).
add_executable(tb_n64_pr_rdram_pipe tb_n64_pr_rdram_pipe.cpp)
verilate(tb_n64_pr_rdram_pipe TOP_MODULE n64_pr_rdram PREFIX Vn64_pr_rdram
    SOURCES ${CMAKE_SOURCE_DIR}/rtl/r2/n64_cdc_fifo.sv ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pr_rdram.sv
    VERILATOR_ARGS -Wall -O3)
add_test(NAME n64_pr_rdram_pipe COMMAND tb_n64_pr_rdram_pipe)

# Unified PR persona wrapper (r2_n64_persona.sv) around n64top_stub.
add_executable(tb_r2_n64_persona tb_r2_n64_persona.cpp)
verilate(tb_r2_n64_persona TOP_MODULE R2_Amiga_Block PREFIX Vpersona
    SOURCES ${r2_n64_regs_rtl} ${CMAKE_SOURCE_DIR}/rtl/r2/n64_reset_sync.sv
            ${CMAKE_SOURCE_DIR}/rtl/r2/n64_cdc_fifo.sv ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pc_trace.sv
            ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pr_rdram.sv ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pr_cart.sv
            ${CMAKE_CURRENT_SOURCE_DIR}/n64top_stub.sv ${CMAKE_SOURCE_DIR}/rtl/r2/r2_n64_persona.sv
    VERILATOR_ARGS -Wall -Wno-PINCONNECTEMPTY -Wno-DECLFILENAME -Wno-PROCASSINIT -Wno-SYNCASYNCNET -O3)
add_test(NAME r2_n64_persona COMMAND tb_r2_n64_persona)

# The PC trace against a model, in each of its modes.
add_executable(tb_n64_pc_trace tb_n64_pc_trace.cpp)
verilate(tb_n64_pc_trace TOP_MODULE n64_pc_trace PREFIX Vtrace SOURCES ${CMAKE_SOURCE_DIR}/rtl/r2/n64_pc_trace.sv
    VERILATOR_ARGS -Wall -O3)
add_test(NAME n64_pc_trace COMMAND tb_n64_pc_trace)

# The host tool's choice of a read capture setting (tools/r2_host/capture_eye.h), no Verilator model.
add_executable(tb_capture_eye tb_capture_eye.cpp)
add_test(NAME capture_eye COMMAND tb_capture_eye)

# The host tool's reading of a ROM image (tools/r2_host/rom_format.h), no Verilator model.
add_executable(tb_rom_format tb_rom_format.cpp)
add_test(NAME rom_format COMMAND tb_rom_format)

# Hand-kept copies: the stand-in's ports, the Quartus source list and the names the SDC files match.
find_package(Python3 REQUIRED COMPONENTS Interpreter)
add_test(NAME r2_sources COMMAND Python3::Interpreter ${CMAKE_CURRENT_SOURCE_DIR}/check_r2_sources.py ${CMAKE_SOURCE_DIR})

add_subdirectory(vhdl)
