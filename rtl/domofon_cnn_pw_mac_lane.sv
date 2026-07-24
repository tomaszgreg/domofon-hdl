// domofon_cnn_pw_mac_lane -- one output-channel lane of the pointwise (1x1)
// conv MAC array, v2.
//
// The 8-wide dot-product pipeline itself (product -> pair-sum -> tree,
// each its own registered stage) is unchanged from v1 -- that shape was
// never a violator (see hdl/docs/cnn_v1_timing_retro.md), only the
// accumulate step was: v1 did
//   acc[l][s3_pix] <= acc[l][s3_pix] + s3_sum[l];
// where s3_pix is a runtime register value indexing into an 8-deep array
// every cycle in the hot loop -- the fitter's select/decode logic for that
// runtime index fed the add combinationally in the same cycle
// (-1.88ns measured on the real GHRD build). Same class of bug as DW's
// acc[dl]-select issue (which WAS fixed this session), just never applied
// to PW.
//
// Fix: give the indexed READ its own pipeline stage (register the
// selected acc[pix] value before adding), so the add always operates on
// two already-registered operands, matching the general rule from the v2
// plan (any array index/RAM address/mux select feeding arithmetic needs
// its own register boundary before whatever consumes it).
//
// Hazard note carried over from v1 (same margin, now with one more
// stage): the caller must keep pix cycling through MaxPix distinct values
// before revisiting any one of them (pix-inner loop structure), so the
// same acc[] slot is never re-read before its previous write-back lands.
// v1 had a 4-stage issue-to-write pipeline against an 8-cycle revisit
// period; this is now 5 stages (one more, for the indexed read) --
// still safely under 8.
//
// `clear` (like v1's S_IDLE/S_WAIT reset) must only be asserted by the
// caller when no computation is in flight (all pipeline stages drained) --
// asserting it mid-flight would let an in-flight write land after the
// clear and corrupt the fresh state. Same discipline v1 already required.

`default_nettype none

module domofon_cnn_pw_mac_lane #(
    parameter int MaxPix = 8
) (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         clear,        // reset all acc[] slots to 0
    input  wire         valid,        // this cycle presents a valid 8-wide issue
    input  wire  [2:0]  pix,          // which of MaxPix acc slots (0..7)
    input  wire signed [7:0] w [8],
    input  wire signed [7:0] a [8],

    output logic signed [31:0] acc [MaxPix]
);

    // s1: register inputs
    logic       v1;
    logic [2:0] pix1;
    logic signed [7:0] w1 [8];
    logic signed [7:0] a1 [8];
    always_ff @(posedge clk) begin
        v1   <= valid;
        pix1 <= pix;
        for (int k = 0; k < 8; k++) begin
            w1[k] <= w[k];
            a1[k] <= a[k];
        end
    end

    // s2: 8 products (DSP-packable)
    logic       v2;
    logic [2:0] pix2;
    logic signed [15:0] prod2 [8];
    always_ff @(posedge clk) begin
        v2   <= v1;
        pix2 <= pix1;
        for (int k = 0; k < 8; k++)
            prod2[k] <= signed'(w1[k]) * signed'(a1[k]);
    end

    // s2b: pair-sum 8->4
    logic       v2b;
    logic [2:0] pix2b;
    logic signed [17:0] pair2b [4];
    always_ff @(posedge clk) begin
        v2b   <= v2;
        pix2b <= pix2;
        for (int j = 0; j < 4; j++)
            pair2b[j] <= 18'(prod2[2*j]) + 18'(prod2[2*j+1]);
    end

    // s3: 4->1 tree
    logic       v3;
    logic [2:0] pix3;
    logic signed [31:0] sum3;
    always_ff @(posedge clk) begin
        v3   <= v2b;
        pix3 <= pix2b;
        sum3 <= (32'(pair2b[0]) + 32'(pair2b[1])) + (32'(pair2b[2]) + 32'(pair2b[3]));
    end

    // s3b (the fix): register the selected acc slot -- a plain indexed
    // read, its own stage, so it lands as a clean register before the add
    logic       v4;
    logic [2:0] pix4;
    logic signed [31:0] sum4;
    logic signed [31:0] sel_acc4;
    always_ff @(posedge clk) begin
        v4       <= v3;
        pix4     <= pix3;
        sum4     <= sum3;
        sel_acc4 <= acc[pix3];
    end

    // s4: add (two already-registered operands) + write back. Synchronous
    // reset only (via `clear`, already asserted by the caller before any
    // computation is in flight, same as an async reset would need) -- an
    // async reset on this specific register was suspected to be forcing
    // Quartus to pull the accumulate out of the DSP block's own hardened
    // path into fabric logic (Agilex 5 DSP hard registers have no async
    // reset on the internal accumulate/cascade path), which would explain
    // the cross-instance DSP-sharing pathology recurring at full-engine
    // scale even though each core tested clean in isolation.
    always_ff @(posedge clk) begin
        if (clear) begin
            for (int p = 0; p < MaxPix; p++) acc[p] <= '0;
        end else if (v4) begin
            acc[pix4] <= sel_acc4 + sum4;
        end
    end

endmodule

`default_nettype wire
