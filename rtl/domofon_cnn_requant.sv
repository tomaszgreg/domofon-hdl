// domofon_cnn_requant -- one output channel of the CNN engine's output stage.
//
// Implements docs/cnn_engine_format.md §4 bit for bit (the golden reference
// is sface_compile.py::_requant_ch):
//
//   acc  = mac_sum + bias                        (i32, overflow-free by
//                                                 compiler assertion)
//   m,sh = acc >= 0 ? (m_pos, sh_pos) : (m_neg, sh_neg)
//   t    = acc * m                               (signed 32x17 -> 48)
//   out  = clamp((t + (1 << (sh-1))) >>> sh, -127, 127)
//
// m_pos is unsigned (>= 0); m_neg is SIGNED (PReLU slopes go negative on
// hundreds of channels in SFace). Rounding adds 1<<(sh-1) BEFORE the
// arithmetic shift, also for negative t -- do not "optimize" this into a
// round-to-zero, the goldens will catch it.
//
// v2 vs v1 (see hdl/docs/cnn_v1_timing_retro.md): v1's S2 stage did a
// variable-amount left-shift (rounding bias), a 51-bit add, a
// variable-amount right-shift, AND the clamp compare all combinationally
// in one cycle -- flagged as suspicious in v1 but never isolated/measured
// on its own since it was never the *worst* violator. Standalone Fmax
// testing this time found it needed splitting THREE ways, not one:
//   1st attempt (round-bias-shift+add together, shift+clamp separate):
//     -0.223ns at 310MHz -- the 51-bit add alone, right off the
//     multiplier's registered output, was the bottleneck (~2ns
//     ripple-carry chain + the DSP's uTco).
//   2nd attempt (operand prep / add-alone / shift+clamp): the add-alone
//     stage came out clean, but now EVERY violated path was
//     sh_s3->out_q -- the 0..63 variable right-shift alone, isolated
//     from the add, was STILL its own bottleneck (a real barrel shift
//     over 51 bits, not the cheap operation it looks like on paper).
//   3rd (final): split the shift itself into coarse (multiples of 8,
//     picked by sh[5:3] -- just bit-position selection + sign extension,
//     essentially free) then fine (0..7, picked by sh[2:0] on the
//     already-coarse-shifted value -- a much smaller barrel shift).
//
// 7-stage pipeline: S0a bias add, S0b sign select, S1 multiply,
// S2a operand prep, S2b add, S2c coarse shift, S2d fine shift+clamp.
// (v1 was 4 stages -- S0a/S0b/S1/S2 -- this adds three more.)

`default_nettype none

module domofon_cnn_requant (
    input  wire               clk,

    input  wire               in_valid,
    input  wire signed [31:0] mac_sum,
    input  wire signed [31:0] bias,
    input  wire        [15:0] m_pos,
    input  wire signed [16:0] m_neg,   // i16 sign-extended by the loader
    input  wire        [5:0]  sh_pos,
    input  wire        [5:0]  sh_neg,

    output logic              out_valid,
    output logic signed [7:0] out_q
);

    // S0a: bias add only (splitting add from the sign-select+mux keeps each
    // ~half the delay so requant closes 310MHz). Carries m/sh candidates.
    logic               v_s0;
    logic signed [32:0] acc_s0;
    logic        [15:0] mp_s0;
    logic signed [16:0] mn_s0;
    logic        [5:0]  shp_s0, shn_s0;
    always_ff @(posedge clk) begin
        v_s0   <= in_valid;
        acc_s0 <= 33'(mac_sum) + 33'(bias);
        mp_s0  <= m_pos;  mn_s0 <= m_neg;
        shp_s0 <= sh_pos; shn_s0 <= sh_neg;
    end

    // S0b: sign select
    logic               v_s1;
    logic signed [32:0] acc_s1;
    logic signed [16:0] m_s1;
    logic        [5:0]  sh_s1;
    always_ff @(posedge clk) begin
        v_s1   <= v_s0;
        acc_s1 <= acc_s0;
        if (acc_s0 >= 0) begin
            m_s1  <= {1'b0, mp_s0};
            sh_s1 <= shp_s0;
        end else begin
            m_s1  <= mn_s0;
            sh_s1 <= shn_s0;
        end
    end

    // S1: multiply (33x17 signed -> 50)
    logic               v_s2;
    logic signed [49:0] t_s2;
    logic        [5:0]  sh_s2;
    always_ff @(posedge clk) begin
        v_s2  <= v_s1;
        t_s2  <= acc_s1 * m_s1;
        sh_s2 <= sh_s1;
    end

    // S2a: prep only -- sign-extend t_s2 and compute the rounding-bias
    // barrel shift, but do NOT add them here. Standalone Fmax testing
    // showed the 51-bit add alone (registered DSP output -> ripple-carry
    // chain -> register) was the bottleneck (-0.223ns at 310MHz even
    // after splitting the shifts from the clamp), not the barrel shift
    // itself -- giving the add its own clean stage, fed by two already-
    // registered operands, is the fix.
    logic               v_s2a;
    logic signed [50:0] t_full_s2a;
    logic signed [50:0] round_bias_s2a;
    logic        [5:0]  sh_s2a;
    always_ff @(posedge clk) begin
        v_s2a          <= v_s2;
        t_full_s2a     <= 51'(t_s2);
        round_bias_s2a <= (51'sd1 <<< (sh_s2 - 6'd1));
        sh_s2a         <= sh_s2;
    end

    // S2b: the add alone
    logic               v_s3;
    logic signed [50:0] rounded_s3;
    logic        [5:0]  sh_s3;
    always_ff @(posedge clk) begin
        v_s3       <= v_s2a;
        rounded_s3 <= t_full_s2a + round_bias_s2a;
        sh_s3      <= sh_s2a;
    end

    // S2c: coarse shift only -- multiples of 8 (sh_s3[5:3] selects one of
    // 8 fixed shift amounts: 0/8/16/24/32/40/48/56). A fixed-amount shift
    // is just bit-position selection + sign extension, not a real barrel
    // shifter, so an 8-way mux of those is cheap; isolating it here from
    // the fine shift is what actually fixed the S2c bottleneck (all
    // violated paths after splitting the add from the shift were
    // sh_s3->out_q, i.e. the shift alone, still one full variable-0..63
    // barrel shift, was the remaining problem).
    logic               v_s4;
    logic signed [50:0] coarse_s4;
    logic        [2:0]  sh_fine_s4;
    always_ff @(posedge clk) begin
        v_s4       <= v_s3;
        coarse_s4  <= rounded_s3 >>> {sh_s3[5:3], 3'b000};
        sh_fine_s4 <= sh_s3[2:0];
    end

    // S2d: fine shift (0..7) + clamp
    always_ff @(posedge clk) begin
        out_valid <= v_s4;
        begin
            logic signed [50:0] shifted;
            shifted = coarse_s4 >>> sh_fine_s4;
            if (shifted > 51'sd127)
                out_q <= 8'sd127;
            else if (shifted < -51'sd127)
                out_q <= -8'sd127;
            else
                out_q <= 8'(shifted);
        end
    end

endmodule

`default_nettype wire
