# Block-level constraint for the standalone Hough voter project.
#
# 10ns to match clk_100, which is what the voter runs on in golden_top
# (pll_inst|iopll_0_outclk0, measured Fmax 103.73MHz there). This project
# exists to iterate on the accumulator's memory inference, not on timing --
# but the clock has to be real or the fitter has no reason to place the
# banks as M20K rather than spread them into registers.
create_clock -name clk -period 10.000 [get_ports clk]
derive_clock_uncertainty
