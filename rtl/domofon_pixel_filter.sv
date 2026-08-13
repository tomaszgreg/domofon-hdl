`timescale 1ns/1ps

// domofon_pixel_filter -- the 3x3 arithmetic of domofon_pixel_core, lifted out
// so a wide core can instantiate it once per pixel lane instead of copying it.
//
// Purely combinational and bit-for-bit the expressions from the original core
// (see domofon_pixel_core.sv, always_comb around the window): same widths,
// same shifts, same order of operations. Anything else and the differential
// testbench between the 1-pixel and 2-pixel cores stops meaning what it says.
//
// The window's column 2 (w02/w12/w22) is the pixel at x, column 1 is x-1 and
// column 0 is x-2, so the result belongs to the centre (x-1, y-1).

`default_nettype none

module domofon_pixel_filter (
    input  wire [7:0]  w00, w01, w02,
    input  wire [7:0]  w10, w11, w12,
    input  wire [7:0]  w20, w21, w22,
    // [15:0] fixed threshold, [31:16] extra per unit of luma in 1/256ths
    input  wire [31:0] cfg_edge_threshold,

    output logic [13:0] sobel_sum,
    output logic        edge_flag,
    output logic signed [13:0] lap,
    output logic [27:0] lap_square
);

    logic [23:0] edge_thr_scaled;
    logic [15:0] edge_threshold_now;

    logic signed [12:0] gx, gy;
    logic signed [12:0] sx00, sx01, sx02, sx10, sx11, sx12, sx20, sx21, sx22;
    logic signed [13:0] lx01, lx10, lx11, lx12, lx21;
    logic [12:0] abs_gx, abs_gy;
    logic [13:0] abs_lap;

    always_comb begin
        // luma-scaled threshold: the centre tap drives it, as in the original
        edge_thr_scaled    = {8'd0, cfg_edge_threshold[31:16]} * {16'd0, w11};
        edge_threshold_now = 16'(cfg_edge_threshold[15:0]) + 16'(edge_thr_scaled[23:8]);

        sx00 = $signed({5'd0, w00});
        sx01 = $signed({5'd0, w01});
        sx02 = $signed({5'd0, w02});
        sx10 = $signed({5'd0, w10});
        sx11 = $signed({5'd0, w11});
        sx12 = $signed({5'd0, w12});
        sx20 = $signed({5'd0, w20});
        sx21 = $signed({5'd0, w21});
        sx22 = $signed({5'd0, w22});
        lx01 = $signed({6'd0, w01});
        lx10 = $signed({6'd0, w10});
        lx11 = $signed({6'd0, w11});
        lx12 = $signed({6'd0, w12});
        lx21 = $signed({6'd0, w21});

        gx = -sx00 + sx02 - (sx10 <<< 1) + (sx12 <<< 1) - sx20 + sx22;
        gy = -sx00 - (sx01 <<< 1) - sx02 + sx20 + (sx21 <<< 1) + sx22;
        lap = lx01 + lx10 - (lx11 <<< 2) + lx12 + lx21;

        abs_gx  = gx[12]  ? -gx  : gx;
        abs_gy  = gy[12]  ? -gy  : gy;
        abs_lap = lap[13] ? -lap : lap;

        lap_square = abs_lap * abs_lap;
        sobel_sum  = {1'b0, abs_gx} + {1'b0, abs_gy};
        edge_flag  = {2'b00, sobel_sum} >= edge_threshold_now;
    end

endmodule

`default_nettype wire
