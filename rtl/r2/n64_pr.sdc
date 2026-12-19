# Clock crossings of the N64 PR persona (r2_n64_persona.sv).
# Clocks and async clock groups are owned by the static platform (R2_common.sdc).

# n64_cdc_word (host -> clk1x register writes)
set cdc_word_from [get_registers -nowarn {*u_persona|u_regs|u_write|data_q[*]}]
set cdc_word_to   [get_registers -nowarn {*u_persona|u_regs|u_write|o_data[*]}]
if {[get_collection_size $cdc_word_from] > 0 && [get_collection_size $cdc_word_to] > 0} {
    set_false_path -from $cdc_word_from -to $cdc_word_to
    set_net_delay  -from $cdc_word_from -to $cdc_word_to -max \
        -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
} else {
    error "n64_pr.sdc: n64_cdc_word registers (*u_persona|u_regs|u_write|data_q/o_data) not found"
}
set_false_path -from [get_registers -nowarn {*u_persona|u_regs|u_write|req_q}] -to [get_registers -nowarn {*u_persona|u_regs|u_write|req_sync[0]}]
set_false_path -from [get_registers -nowarn {*u_persona|u_regs|u_write|ack_q}] -to [get_registers -nowarn {*u_persona|u_regs|u_write|ack_sync[0]}]

# Gray-coded CDC FIFO pointers in n64_pr_rdram (125 MHz <-> 162.5 MHz) and n64_pr_cart (62.5 MHz <-> 100 MHz)
foreach fifo {u_rdram|u_cmd u_rdram|u_rsp u_cart|u_req u_cart|u_rsp} {
    set wsrc [get_registers -nowarn [list "*u_persona|$fifo|wgray\[*\]" "*u_persona|$fifo|wbin\[*\]*"]]
    set wdst [get_registers -nowarn "*u_persona|$fifo|wgray_r1\[*\]"]
    if {[get_collection_size $wsrc] > 0 && [get_collection_size $wdst] > 0} {
        set_max_skew  -from $wsrc -to $wdst 3.0
        set_net_delay -from $wsrc -to $wdst -max 6.0
    } else {
        error "n64_pr.sdc: CDC FIFO write pointer synchronizer *u_persona|$fifo|wgray_r1 not found"
    }
    set rsrc [get_registers -nowarn [list "*u_persona|$fifo|rgray\[*\]" "*u_persona|$fifo|rbin\[*\]*"]]
    set rdst [get_registers -nowarn "*u_persona|$fifo|rgray_w1\[*\]"]
    if {[get_collection_size $rsrc] > 0 && [get_collection_size $rdst] > 0} {
        set_max_skew  -from $rsrc -to $rdst 3.0
        set_net_delay -from $rsrc -to $rdst -max 6.0
    } else {
        error "n64_pr.sdc: CDC FIFO read pointer synchronizer *u_persona|$fifo|rgray_w1 not found"
    }
}

# Async reset synchronizer entries in r2_n64_persona
set_false_path -to [get_pins -nowarn -compatibility_mode {*u_persona|u_rst_*|*|clrn *u_persona|u_rst_*|*|prn}]
