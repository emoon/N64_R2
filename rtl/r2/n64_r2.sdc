# Clock crossings of the R2 wrapper. Registers are named, clocks are not: the project that owns the
# PLLs defines the clocks and their relations.

# n64_cdc_word: the stored word is only read after the request flag has passed a synchroniser, so
# it gets a net delay limit instead of a setup check (as the D-cache fill in dcache_data.sdc). The
# request and acknowledge flags go into synchronisers.
set cdc_word_from [get_registers {*u_regs|u_write|data_q[*]}]
set cdc_word_to   [get_registers {*u_regs|u_write|o_data[*]}]

set_false_path -from $cdc_word_from -to $cdc_word_to
set_net_delay  -from $cdc_word_from -to $cdc_word_to -max \
    -get_value_from_clock_period dst_clock_period -value_multiplier 0.8

set_false_path -from [get_registers {*u_regs|u_write|req_q}] -to [get_registers {*u_regs|u_write|req_sync[0]}]
set_false_path -from [get_registers {*u_regs|u_write|ack_q}] -to [get_registers {*u_regs|u_write|ack_sync[0]}]

# Gray pointers between clocks that the project puts in asynchronous groups: the FIFOs between the
# core clocks and the HyperRAM clock (n64_cdc_fifo) and the write pointer of the read capture
# rings (n64_hram_capsync). A pointer is one gray word into a synchroniser; its bits must arrive
# within half a HyperRAM clock period of each other and within one period in all.
proc n64_gray_crossing {from to} {
    set hram_period 5.0  ;# ns, 200 MHz: follows the HyperRAM PLL of the platform
    set src [get_registers $from]
    set dst [get_registers $to]
    set_max_skew  -from $src -to $dst [expr {$hram_period / 2}]
    set_net_delay -from $src -to $dst -max $hram_period
}

# The top bit of a gray pointer equals the top bit of the binary one, and synthesis keeps one
# register for both under the binary name (the fitter may add a copy with a suffix): both names
# are given as the source.
foreach fifo {u_rdram|u_cmd u_rdram|u_rsp u_cart|u_req u_cart|u_rsp} {
    n64_gray_crossing [list "*u_mem|$fifo|wgray\[*\]" "*u_mem|$fifo|wbin\[*\]*"] "*u_mem|$fifo|wgray_r1\[*\]"
    n64_gray_crossing [list "*u_mem|$fifo|rgray\[*\]" "*u_mem|$fifo|rbin\[*\]*"] "*u_mem|$fifo|rgray_w1\[*\]"
}
n64_gray_crossing {*u_mem|u_hram4|u_capsync|cap_wr_gray[*]} {*u_mem|u_hram4|u_capsync|wr_gray_s0[*]}
