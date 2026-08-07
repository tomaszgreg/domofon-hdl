# Two clocks, because the writer straddles them: the gather runs on the pixel
# clock and the memory port on the LPDDR4B s0_axi4 clock, with
# domofon_cnn_mem_cdc between. 10ns matches clk_100 and 3.226ns the 310MHz
# side, the same periods golden_top constrains.
create_clock -name clk_pix -period 10.000 [get_ports clk_pix]
create_clock -name clk_axi -period 3.226  [get_ports clk_axi]
derive_clock_uncertainty

# The bridge is a toggle handshake; its two domains are asynchronous by
# construction and must not be timed against each other.
set_clock_groups -asynchronous -group [get_clocks clk_pix] -group [get_clocks clk_axi]
