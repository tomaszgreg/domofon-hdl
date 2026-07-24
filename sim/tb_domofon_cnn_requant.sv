// tb_domofon_cnn_requant -- bit-exact check for the v2 requant pipeline
// (7 stages: S0a bias-add, S0b sign-select, S1 multiply, S2a operand prep,
// S2b add, S2c coarse shift, S2d fine shift+clamp -- see the module header
// for why it ended up split this many ways). A SystemVerilog reference
// model implements the same spec (docs/cnn_engine_format.md §4) directly
// from mac_sum/bias/m_pos/m_neg/sh_pos/sh_neg with no pipelining, and every
// result is checked against it. Directed cases hit the coarse/fine shift
// split boundary (sh = 7, 8, 9) and sign-select boundary explicitly, since
// those are exactly the two places this session's restructuring touched;
// a randomized sweep covers the rest.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_requant;

    logic clk = 0;
    always #(3.226/2) clk = ~clk;

    logic               in_valid;
    logic signed [31:0] mac_sum;
    logic signed [31:0] bias;
    logic        [15:0] m_pos;
    logic signed [16:0] m_neg;
    logic        [5:0]  sh_pos;
    logic        [5:0]  sh_neg;
    logic               out_valid;
    logic signed [7:0]  out_q;

    domofon_cnn_requant dut (
        .clk(clk), .in_valid(in_valid),
        .mac_sum(mac_sum), .bias(bias),
        .m_pos(m_pos), .m_neg(m_neg), .sh_pos(sh_pos), .sh_neg(sh_neg),
        .out_valid(out_valid), .out_q(out_q)
    );

    // reference model: docs/cnn_engine_format.md §4, bit for bit
    function automatic logic signed [7:0] ref_requant(
        input logic signed [31:0] p_mac_sum,
        input logic signed [31:0] p_bias,
        input logic        [15:0] p_m_pos,
        input logic signed [16:0] p_m_neg,
        input logic        [5:0]  p_sh_pos,
        input logic        [5:0]  p_sh_neg
    );
        logic signed [32:0] acc;
        logic signed [16:0] m;
        logic        [5:0]  sh;
        logic signed [49:0] t;
        logic signed [50:0] rounded, shifted;
        acc = 33'(p_mac_sum) + 33'(p_bias);
        if (acc >= 0) begin
            m  = {1'b0, p_m_pos};
            sh = p_sh_pos;
        end else begin
            m  = p_m_neg;
            sh = p_sh_neg;
        end
        t = acc * m;
        rounded = 51'(t) + (51'sd1 <<< (sh - 6'd1));
        shifted = rounded >>> sh;
        if (shifted > 51'sd127)       return 8'sd127;
        else if (shifted < -51'sd127) return -8'sd127;
        else                          return 8'(shifted);
    endfunction

    // queue of expected results, pushed on issue, popped/checked on out_valid
    logic signed [7:0] expected_q [$];
    int unsigned issued = 0;
    int unsigned checked = 0;
    int unsigned errors = 0;

    task automatic issue(
        input logic signed [31:0] p_mac_sum,
        input logic signed [31:0] p_bias,
        input logic        [15:0] p_m_pos,
        input logic signed [16:0] p_m_neg,
        input logic        [5:0]  p_sh_pos,
        input logic        [5:0]  p_sh_neg
    );
        @(negedge clk);
        in_valid <= 1'b1;
        mac_sum  <= p_mac_sum;
        bias     <= p_bias;
        m_pos    <= p_m_pos;
        m_neg    <= p_m_neg;
        sh_pos   <= p_sh_pos;
        sh_neg   <= p_sh_neg;
        expected_q.push_back(ref_requant(p_mac_sum, p_bias, p_m_pos, p_m_neg, p_sh_pos, p_sh_neg));
        issued++;
        @(negedge clk);
        in_valid <= 1'b0;
    endtask

    // checker: runs continuously, independent of the issue timing
    always @(posedge clk) begin
        if (out_valid) begin
            automatic logic signed [7:0] exp;
            if (expected_q.size() == 0) begin
                $display("UNEXPECTED out_valid with no pending expected result");
                errors++;
            end else begin
                exp = expected_q.pop_front();
                if (out_q !== exp) begin
                    $display("MISMATCH #%0d: expected=%0d got=%0d", checked, exp, out_q);
                    errors++;
                end
                checked++;
            end
        end
    end

    initial begin
        in_valid = 1'b0;
        mac_sum = '0; bias = '0; m_pos = '0; m_neg = '0; sh_pos = '0; sh_neg = '0;
        repeat (5) @(posedge clk);

        // directed: sign-select boundary (acc exactly 0, +1, -1)
        issue(32'sd0,  32'sd0,  16'd1000, -17'sd500, 6'd10, 6'd12);
        issue(32'sd1,  32'sd0,  16'd1000, -17'sd500, 6'd10, 6'd12);
        issue(-32'sd1, 32'sd0,  16'd1000, -17'sd500, 6'd10, 6'd12);

        // directed: coarse/fine shift-split boundary (sh = 7, 8, 9) both signs
        issue(32'sd12345, 32'sd100, 16'd777, -17'sd333, 6'd7, 6'd7);
        issue(32'sd12345, 32'sd100, 16'd777, -17'sd333, 6'd8, 6'd8);
        issue(32'sd12345, 32'sd100, 16'd777, -17'sd333, 6'd9, 6'd9);
        issue(-32'sd12345, 32'sd100, 16'd777, -17'sd333, 6'd7, 6'd7);
        issue(-32'sd12345, 32'sd100, 16'd777, -17'sd333, 6'd8, 6'd8);
        issue(-32'sd12345, 32'sd100, 16'd777, -17'sd333, 6'd9, 6'd9);

        // directed: saturation both directions
        issue(32'sd2000000, 32'sd0, 16'd60000, -17'sd60000, 6'd1, 6'd1);
        issue(-32'sd2000000, 32'sd0, 16'd60000, -17'sd60000, 6'd1, 6'd1);

        // randomized sweep, sh spanning the full 1..40 range (realistic upper
        // bound -- shift amounts near 63 would overflow the 51-bit rounding
        // term in both v1 and v2 alike, a pre-existing non-goal here)
        for (int i = 0; i < 2000; i++) begin
            issue($urandom, $urandom, $urandom, $urandom, $urandom_range(1, 40), $urandom_range(1, 40));
        end

        // drain the paced phase before starting back-to-back issuing
        repeat (20) @(posedge clk);

        // back-to-back: issue every single cycle for many cycles, matching
        // real usage (pw_core/dw_core drain assert rq_issue continuously) --
        // exercises multiple transactions genuinely overlapping across the
        // 7 pipeline stages simultaneously, not just one in flight at a time
        for (int i = 0; i < 500; i++) begin
            automatic logic signed [31:0] p_mac_sum = $urandom;
            automatic logic signed [31:0] p_bias    = $urandom;
            automatic logic        [15:0] p_m_pos   = $urandom;
            automatic logic signed [16:0] p_m_neg   = $urandom;
            automatic logic        [5:0]  p_sh_pos  = $urandom_range(1, 40);
            automatic logic        [5:0]  p_sh_neg  = $urandom_range(1, 40);
            @(negedge clk);
            in_valid <= 1'b1;
            mac_sum  <= p_mac_sum;
            bias     <= p_bias;
            m_pos    <= p_m_pos;
            m_neg    <= p_m_neg;
            sh_pos   <= p_sh_pos;
            sh_neg   <= p_sh_neg;
            expected_q.push_back(ref_requant(p_mac_sum, p_bias, p_m_pos, p_m_neg, p_sh_pos, p_sh_neg));
            issued++;
        end
        @(negedge clk);
        in_valid <= 1'b0;

        // final drain
        repeat (20) @(posedge clk);

        $display("REQUANT TEST DONE: issued=%0d checked=%0d errors=%0d", issued, checked, errors);
        if (checked != issued) $display("REQUANT TEST FAIL (drain incomplete: checked != issued)");
        else if (errors == 0)  $display("REQUANT TEST PASS");
        else                   $display("REQUANT TEST FAIL");
        $finish;
    end

    initial begin
        #200000;
        $display("REQUANT TEST TIMEOUT");
        $finish;
    end

endmodule

`default_nettype wire
