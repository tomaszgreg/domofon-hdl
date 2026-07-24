// domofon_cnn_dw_mac_lane -- one channel's depthwise 3x3 MAC lane, v2.
//
// v1 (see hdl/docs/cnn_v1_timing_retro.md) gave each of 32 channels a bare
// single-tap multiply + simple accumulate per cycle (9 cycles/pixel, one
// tap at a time). Quartus's fitter found spare capacity in that shape and
// shared DSP accumulate hardware *across* physically-adjacent-but-
// logically-independent channels -- confirmed unfixable by RTL
// restructuring alone (per-channel generate scoping gave byte-identical
// timing). The fitter never did this to PW core's lanes, which do a
// registered 8-wide reduction per cycle instead of a bare multiply --
// working hypothesis: giving each lane more arithmetic work per cycle
// leaves less exploitable spare DSP capacity.
//
// v2: process one 3x3 kernel ROW (3 taps) per cycle instead of one tap,
// with a registered 2-level reduction tree (product -> pair-sum -> final),
// mirroring PW's s1->s2->s3 shape. 3 cycles/pixel instead of 9 -- fewer
// cycles, not more, despite the "less parallel" framing in the v2 plan;
// what actually changed is each cycle now does 3x the arithmetic instead
// of processing 3x fewer channels.
//
// Also carries forward the OTHER proven-good lesson from this session:
// out-of-bounds (padding) taps must NOT zero the multiplier's input via a
// mux (that was v1's *original*, worst violator -- a mux blocking DSP
// input-register packing). Zero the row's contribution at the reduction
// stage instead, after the multiply, so the multiplier's own inputs stay
// a clean register-to-register hop.
//
// pixel_first marks the row that starts a fresh per-pixel accumulation
// (overwrite acc rather than add to it) -- the caller pipelines this
// alongside valid/oob exactly like the other row-tagged controls.

`default_nettype none

module domofon_cnn_dw_mac_lane (
    input  wire         clk,

    input  wire         valid,        // this cycle presents a valid tap row
    input  wire         pixel_first,  // this row starts a new pixel's accumulation
    input  wire         oob,          // row is fully padding -> contributes zero

    input  wire signed [7:0] a0, a1, a2,   // 3 activations (one kernel row)
    input  wire signed [7:0] w0, w1, w2,   // 3 tap weights (same row)

    output logic signed [31:0] acc,
    output logic                acc_valid   // pulses the cycle acc holds this row's result
);

    // Stage 1: register inputs, form the 3 products (DSP-packable: clean
    // register -> multiply -> register, no mux on the multiplier's input)
    logic         v1, oob_1, first_1;
    logic signed [15:0] p0_1, p1_1, p2_1;
    always_ff @(posedge clk) begin
        v1     <= valid;
        oob_1  <= oob;
        first_1<= pixel_first;
        p0_1   <= a0 * w0;
        p1_1   <= a1 * w1;
        p2_1   <= a2 * w2;
    end

    // Stage 2: pair-sum p0+p1, carry p2 forward (splitting the 3-input
    // reduction into two registered stages, matching PW's pair-sum/tree
    // pattern rather than a single-cycle 3-input add)
    logic         v2, oob_2, first_2;
    logic signed [16:0] pair_2;
    logic signed [15:0] p2_2;
    always_ff @(posedge clk) begin
        v2      <= v1;
        oob_2   <= oob_1;
        first_2 <= first_1;
        pair_2  <= 17'(p0_1) + 17'(p1_1);
        p2_2    <= p2_1;
    end

    // Stage 3: final sum, zeroed post-multiply if this row was padding
    // (not pre-multiply -- that mux-on-the-input shape is exactly what
    // v1's worst violator was)
    logic         v3, first_3;
    logic signed [31:0] sum_3;
    always_ff @(posedge clk) begin
        v3      <= v2;
        first_3 <= first_2;
        sum_3   <= oob_2 ? 32'sd0 : (32'(pair_2) + 32'(p2_2));
    end

    // Stage 4: accumulate (overwrite on pixel_first, add otherwise)
    always_ff @(posedge clk) begin
        acc_valid <= v3;
        if (v3) begin
            if (first_3) acc <= sum_3;
            else         acc <= acc + sum_3;
        end
    end

endmodule

`default_nettype wire
