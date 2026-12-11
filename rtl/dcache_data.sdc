# D-cache line fill, fill_arrived -> fill_waiting in dcache_data.sv: sampled by the CPU clock without a
# synchroniser and only used two CPU clock edges later (see that file), so it is not a single-cycle
# path. The net delay limit keeps the crossing well inside one CPU clock period.
set dcache_fill_from [get_registers {*icpu_datacache|icache|fill_arrived[*][*]}]
set dcache_fill_to   [get_registers {*icpu_datacache|icache|fill_waiting[*][*]}]

set_false_path -from $dcache_fill_from -to $dcache_fill_to
set_net_delay  -from $dcache_fill_from -to $dcache_fill_to -max \
    -get_value_from_clock_period dst_clock_period -value_multiplier 0.8
