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
