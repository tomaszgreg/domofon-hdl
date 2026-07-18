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
// 3-stage pipeline: S0 bias+select, S1 multiply, S2 round/shift/clamp.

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

    // S0: bias add + branch select
    logic               v_s1;
    logic signed [32:0] acc_s1;
    logic signed [16:0] m_s1;
    logic        [5:0]  sh_s1;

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

    // S2: round, arithmetic shift, clamp
    always_ff @(posedge clk) begin
        out_valid <= v_s2;
        begin
            logic signed [50:0] rounded;
            logic signed [50:0] shifted;
            rounded = 51'(t_s2) + (51'sd1 <<< (sh_s2 - 6'd1));
            shifted = rounded >>> sh_s2;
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
