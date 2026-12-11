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
