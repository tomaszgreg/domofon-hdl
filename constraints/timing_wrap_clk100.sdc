# Estimate of what clk_100 will look like once the pre-processor shares it
# with the pixel core. 10ns is the real period; golden_top closes it at
# 106.47MHz today, so this is asking whether adding a second consumer leaves
# anything of that.
create_clock -name clk     -period 10.000 [get_ports clk]
create_clock -name clk_axi -period 3.226  [get_ports clk_axi]
derive_clock_uncertainty
set_clock_groups -asynchronous -group [get_clocks clk] -group [get_clocks clk_axi]
