// domofon_cnn_pw_mac_lane -- one output-channel lane of the pointwise (1x1)
// conv MAC array, v2.
//
// EXPERIMENT (2026-07-25): widened from 8-wide to 16-wide (pw_core's kk
// counter halved from 4 steps to 2) to test whether real DSPs with the
// cross-instance cascade-sharing pathology accepted (relaxed 150MHz Fmax,
// see golden_top.qsf) beat LE-forced-high-Fmax-low-parallelism on real
// measured throughput -- PW is ~92% of total MACs (docs/
// sface_cnn_engine_plan.md), so doubling its per-cycle width is the
// highest-leverage lever available. One more reduction stage added
// (16->8 pair-sum ahead of the existing 8->4->1 shape) to keep each
// stage's combinational depth the same as the already-proven 8-wide
// version, rather than deepening any single stage's tree.
//
// The 8-wide (now 16-wide) dot-product pipeline itself (product -> pair-sum
// -> tree, each its own registered stage) is unchanged in shape from v1 --
// that shape was never a violator (see hdl/docs/cnn_v1_timing_retro.md),
// only the accumulate step was: v1 did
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
// ROUTING FIX (2026-07-26): acc[] moved out of flip-flops into inferred
// 1R1W memory. Two GHRD builds in a row failed routing (Error 170143 /
// congestion 188026) with the SAME congested nodes named in both reports,
// at 97% AND at 86% ALM occupancy: u_pw|g_lane[N].u_lane|acc[...] plus
// pix3. It was never a capacity problem -- 16 lanes x MaxPix x 32b = 8192
// flip-flops, each with a 16:1 read mux and a write decode, is a local
// wiring hairball no amount of freed ALMs elsewhere relieves.
//
// The array was ALREADY RAM-shaped by the time of that build: one
// registered read (sel_acc4 <= acc[pix3]) and one write (acc[pix4] <= ...).
// The single thing blocking inference was the reset:
//     if (clear) for (int p = 0; p < MaxPix; p++) acc[p] <= '0;
// -- writing every slot in one cycle, which no single-write-port memory
// can do, so Quartus had no choice but flip-flops.
//
// So `clear` is gone. Instead the caller tags the first accumulation of
// each output tile (first = ict==0 && kk==0) and that issue OVERWRITES its
// slot rather than adding to it -- exactly the pattern dw_mac_lane already
// uses via pixel_first. Slots that never get a first write (pix >=
// cfg_n_pix, the padding range) keep stale data, which is harmless: the
// drain only ever reads 0..cfg_n_pix-1. acc[] consequently has no reset of
// any kind, which is what makes it inferable.
//
// Because the accumulator is now memory, pw_core can no longer read the
// whole array combinationally for its drain. The drain instead BORROWS the
// same read port (drain_rd/rd_pix -> rd_data), keeping the array strictly
// 1R1W; this is safe because the MAC pipe is fully drained by the time
// S_DRAIN begins (S_FLUSH's 17-cycle param load covers the 8-cycle pipe),
// and pw_core registers drain_rd so the high-fanout state decode does not
// fan out combinationally to 16 address muxes.
//
// Hazard note carried over from v1 (now with two more stages than v1's
// original 4): the caller must keep pix cycling through MaxPix distinct
// values before revisiting any one of them (pix-inner loop structure), so
// the same acc[] slot is never re-read before its previous write-back
// lands. v1 had a 4-stage issue-to-write pipeline against an 8-cycle
// revisit period; the 8-wide v2 was 5 stages; this 16-wide version is 6
// stages (one more for the added 16->8 reduction level) -- still safely
// under 8, but with less margin than before (see pw_core.sv's pix_bound,
// which pads short blocks out to 6). The first-write change does NOT move
// this boundary: the read still happens on every issue at the same stage,
// only its RESULT is discarded when first4 is set.

`default_nettype none

module domofon_cnn_pw_mac_lane #(
    parameter int MaxPix = 8
) (
    input  wire         clk,
    input  wire         rst_n,

    input  wire         valid,        // this cycle presents a valid 16-wide issue
    input  wire         first,        // ...and it is the slot's FIRST accumulation
                                      // (overwrite instead of add -- replaces the
                                      // old whole-array `clear`)
    input  wire  [4:0]  pix,          // which of MaxPix acc slots (0..31)
    input  wire signed [7:0] w [16],
    input  wire signed [7:0] a [16],

    // drain read port: borrows acc[]'s single read port while the MAC pipe
    // is idle (pw_core asserts drain_rd only from late S_FLUSH onward).
    // rd_data is the registered read output -- one cycle after rd_pix.
    input  wire         drain_rd,
    input  wire  [4:0]  rd_pix,
    output logic signed [31:0] rd_data
);

    // s1: register inputs
    logic       v1, first1;
    logic [4:0] pix1;
    logic signed [7:0] w1 [16];
    logic signed [7:0] a1 [16];
    always_ff @(posedge clk) begin
        v1     <= valid;
        first1 <= first;
        pix1   <= pix;
        for (int k = 0; k < 16; k++) begin
            w1[k] <= w[k];
            a1[k] <= a[k];
        end
    end

    // s2: 16 products (DSP-packable)
    logic       v2, first2;
    logic [4:0] pix2;
    logic signed [15:0] prod2 [16];
    always_ff @(posedge clk) begin
        v2     <= v1;
        first2 <= first1;
        pix2   <= pix1;
        for (int k = 0; k < 16; k++)
            prod2[k] <= signed'(w1[k]) * signed'(a1[k]);
    end

    // s2a: pair-sum 16->8 (new stage vs the 8-wide version, keeping each
    // stage's own combinational depth identical to the already-proven shape)
    logic       v2a, first2a;
    logic [4:0] pix2a;
    logic signed [16:0] pair2a [8];
    always_ff @(posedge clk) begin
        v2a     <= v2;
        first2a <= first2;
        pix2a   <= pix2;
        for (int j = 0; j < 8; j++)
            pair2a[j] <= 17'(prod2[2*j]) + 17'(prod2[2*j+1]);
    end

    // s2b: pair-sum 8->4
    logic       v2b, first2b;
    logic [4:0] pix2b;
    logic signed [17:0] pair2b [4];
    always_ff @(posedge clk) begin
        v2b     <= v2a;
        first2b <= first2a;
        pix2b   <= pix2a;
        for (int j = 0; j < 4; j++)
            pair2b[j] <= 18'(pair2a[2*j]) + 18'(pair2a[2*j+1]);
    end

    // s3: 4->1 tree
    logic       v3, first3;
    logic [4:0] pix3;
    logic signed [31:0] sum3;
    always_ff @(posedge clk) begin
        v3     <= v2b;
        first3 <= first2b;
        pix3   <= pix2b;
        sum3   <= (32'(pair2b[0]) + 32'(pair2b[1])) + (32'(pair2b[2]) + 32'(pair2b[3]));
    end

    // ------------------------------------------------------------------
    // acc[]: inferred 1R1W memory (MaxPix x 32b). No reset, no multi-slot
    // write -- see the header. Read address is the MAC pipe's pix3 during
    // compute, the drain's rd_pix while draining; the two never overlap.
    // ------------------------------------------------------------------
    // ramstyle MLAB is deliberate, not decoration. Left to itself Quartus
    // puts this in an M20K (measured: "Total MLAB memory bits: 0", all 16
    // lanes inferred as block RAM), which is the wrong currency here -- the
    // real design sits at 339/358 M20K with ~12-19 free, so 16 more blocks
    // does not fit at all. A MaxPix x 32b 1R1W array is a natural MLAB
    // shape (MLAB is 32x20, so 32 bits wide costs 2 per lane, depth 16 is
    // free), and MLAB spends ALM-memory instead: ~32 MLABs total against
    // the 8192 discrete flip-flops plus 16:1 read muxes this replaces.
    // Single-clock, which MLAB requires -- both ports are on clk.
    (* ramstyle = "MLAB" *)
    logic signed [31:0] acc [MaxPix];

    wire [4:0] rd_addr = drain_rd ? rd_pix : pix3;

    // s3b: register the selected acc slot -- a plain indexed read, its own
    // stage, so it lands as a clean register before the add (and, now that
    // acc[] is memory, this IS the RAM's output register)
    logic       v4, first4;
    logic [4:0] pix4;
    logic signed [31:0] sum4;
    logic signed [31:0] sel_acc4;
    always_ff @(posedge clk) begin
        v4       <= v3;
        first4   <= first3;
        pix4     <= pix3;
        sum4     <= sum3;
        sel_acc4 <= acc[rd_addr];
    end

    assign rd_data = sel_acc4;

    // s4: add (two already-registered operands) + write back, or overwrite
    // outright on the tile's first accumulation. Single write port, no
    // reset -- the two properties acc[] needs to infer as memory.
    always_ff @(posedge clk) begin
        if (v4)
            acc[pix4] <= first4 ? sum4 : (sel_acc4 + sum4);
    end

endmodule

`default_nettype wire
