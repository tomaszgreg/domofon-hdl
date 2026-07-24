// domofon_cnn_dw_mac_octet -- 8 parallel domofon_cnn_dw_mac_lane instances,
// purely for standalone Fmax testing. A single isolated lane can't test
// for v1's actual pathology (the fitter sharing DSP accumulate hardware
// *across* physically-adjacent sibling instances) -- that only shows up
// with multiple real instances placed together, competing for the same
// physical DSP columns. This wraps 8 lanes (the planned per-cycle channel
// count for the v2 DW core: 8 lanes x 4x time-multiplexed = 32 channels)
// with independent, unrelated inputs per lane, so if Quartus tries to
// pool them the way it did in v1, it'll show up here as a cross-lane
// setup violation -- exactly like `mult_2` feeding `mult_4` did before.

`default_nettype none

module domofon_cnn_dw_mac_octet (
    input  wire         clk,

    input  wire  [7:0]  valid,
    input  wire  [7:0]  pixel_first,
    input  wire  [2:0]  oob [8],

    input  wire signed [7:0] a0 [8], a1 [8], a2 [8],
    input  wire signed [7:0] w0 [8], w1 [8], w2 [8],

    output logic signed [31:0] acc [8],
    output logic         [7:0] acc_valid
);

    genvar g;
    generate
        for (g = 0; g < 8; g++) begin : g_lane
            domofon_cnn_dw_mac_lane u_lane (
                .clk(clk),
                .valid(valid[g]), .pixel_first(pixel_first[g]), .oob(oob[g]),
                .a0(a0[g]), .a1(a1[g]), .a2(a2[g]),
                .w0(w0[g]), .w1(w1[g]), .w2(w2[g]),
                .acc(acc[g]), .acc_valid(acc_valid[g])
            );
        end
    endgenerate

endmodule

`default_nettype wire
