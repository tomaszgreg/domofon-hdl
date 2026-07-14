// Hand-authored stand-in for the qsys-generated altera_clock_bridge
// instance "axi4_clock_bridge" inside domofon_lpddr4b_subsys.qsys
// (see hdl/scripts/create_lpddr4b_subsys.tcl). Platform Designer's own
// generated output for this instance is a single-line passthrough
// (confirmed against domofon_dma_subsystem's own clock bridge,
// hdl/build/platform/ip/domofon_dma_subsystem/domofon_dma_subsystem_clk/synth/domofon_dma_subsystem_clk.v)
// and proved unreliable to regenerate consistently (its per-instance .ip
// path/name varied between otherwise-identical qsys-generate runs,
// leaving the reference dangling).
//
// IMPORTANT: the module name below must match EXACTLY what
// domofon_lpddr4b_subsys's own generated wrapper (synth/domofon_lpddr4b_subsys.v)
// instantiates for this instance -- confirmed to drift between
// otherwise-identical qsys-generate runs (seen both
// "domofon_lpddr4b_subsys_axi4_clock_bridge" and
// "..._axi4_clock_bridge_0"). After any future regeneration of
// domofon_lpddr4b_subsys.qsys, re-check with:
//   grep axi4_clock_bridge hdl/build/platform/domofon_lpddr4b_subsys/synth/domofon_lpddr4b_subsys.v
// and rename this module to match if it changed again.
`timescale 1 ps / 1 ps
module domofon_lpddr4b_subsys_axi4_clock_bridge (
		input  wire  in_clk,
		output wire  out_clk
	);

	assign out_clk = in_clk;

endmodule
