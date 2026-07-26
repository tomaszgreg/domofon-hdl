// tb_domofon_cnn_dw_mac_lane -- bit-exact check for the v2 DW MAC lane.
// A behavioral reference model tracks the same 3-tap-row dot-product +
// per-tap-oob-zero + pixel_first-overwrite semantics with zero pipeline
// latency; every acc_valid pulse is checked against it. Directed cases
// cover per-tap padding (e.g. only the leftmost tap oob, matching a real
// left-edge output column) explicitly; a randomized sweep (including
// back-to-back issues, matching how the real DW core would drive 3
// rows/pixel back to back) covers the rest.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_dw_mac_lane;

    logic clk = 0;
    always #(3.226/2) clk = ~clk;

    logic valid, pixel_first;
    logic [2:0] oob;
    logic signed [7:0] a0, a1, a2, w0, w1, w2;
    logic signed [31:0] acc;
    logic acc_valid;

    // row_last/acc_final (threaded through the same pipeline as
    // pixel_first/acc_valid, added to fix a caller-side acc32-capture race
    // in domofon_cnn_dw_core -- see that file's history) aren't exercised
    // by this lane-level testbench's own reference model; tie row_last low
    // and leave acc_final unconnected, matching this file's existing scope
    // (acc/acc_valid bit-exactness against the reference model below).
    domofon_cnn_dw_mac_lane dut (
        .clk(clk), .valid(valid), .pixel_first(pixel_first), .row_last(1'b0),
        .oob(oob),
        .a0(a0), .a1(a1), .a2(a2), .w0(w0), .w1(w1), .w2(w2),
        .acc(acc), .acc_valid(acc_valid), .acc_final()
    );

    // reference model
    logic signed [31:0] ref_acc;
    logic signed [31:0] expected_q [$];
    int unsigned issued = 0, checked = 0, errors = 0;

    task automatic issue(
        input logic p_first, input logic [2:0] p_oob,
        input logic signed [7:0] p_a0, p_a1, p_a2,
        input logic signed [7:0] p_w0, p_w1, p_w2
    );
        automatic logic signed [31:0] row_sum;
        row_sum = (p_oob[0] ? 32'sd0 : 32'(16'(p_a0)*16'(p_w0)))
                + (p_oob[1] ? 32'sd0 : 32'(16'(p_a1)*16'(p_w1)))
                + (p_oob[2] ? 32'sd0 : 32'(16'(p_a2)*16'(p_w2)));
        if (p_first) ref_acc = row_sum;
        else         ref_acc = ref_acc + row_sum;
        expected_q.push_back(ref_acc);
        issued++;
        @(negedge clk);
        valid <= 1'b1; pixel_first <= p_first; oob <= p_oob;
        a0 <= p_a0; a1 <= p_a1; a2 <= p_a2;
        w0 <= p_w0; w1 <= p_w1; w2 <= p_w2;
    endtask

    always @(posedge clk) begin
        if (acc_valid) begin
            automatic logic signed [31:0] exp;
            if (expected_q.size() == 0) begin
                $display("UNEXPECTED acc_valid with no pending expected result");
                errors++;
            end else begin
                exp = expected_q.pop_front();
                if (acc !== exp) begin
                    $display("MISMATCH #%0d: expected=%0d got=%0d", checked, exp, acc);
                    errors++;
                end
                checked++;
            end
        end
    end

    initial begin
        valid = 1'b0; pixel_first = 1'b0; oob = 3'b000;
        a0 = '0; a1 = '0; a2 = '0; w0 = '0; w1 = '0; w2 = '0;
        repeat (5) @(posedge clk);

        // directed: one full pixel, 3 rows, no padding
        issue(1'b1, 3'b000, 8'sd10, 8'sd20, 8'sd30, 8'sd1, 8'sd2, 8'sd3);
        issue(1'b0, 3'b000, 8'sd5,  8'sd6,  8'sd7,  8'sd4, 8'sd5, 8'sd6);
        issue(1'b0, 3'b000, -8'sd1, -8'sd2, -8'sd3, 8'sd7, 8'sd8, 8'sd9);

        // directed: fully-padded row (top/bottom edge of image -- the
        // whole kernel row is out of bounds)
        issue(1'b1, 3'b111, 8'sd0, 8'sd0, 8'sd0, 8'sd1, 8'sd2, 8'sd3);
        issue(1'b0, 3'b000, 8'sd10, 8'sd10, 8'sd10, 8'sd4, 8'sd5, 8'sd6);
        issue(1'b0, 3'b111, 8'sd0, 8'sd0, 8'sd0, 8'sd7, 8'sd8, 8'sd9);

        // directed: LEFT-edge output column -- only tap 0 (a0, dx=-1) is
        // oob, taps 1/2 are real data. This is the case a whole-row oob
        // flag would have gotten wrong.
        issue(1'b1, 3'b001, 8'sd99, 8'sd11, 8'sd22, 8'sd1, 8'sd2, 8'sd3);
        // directed: RIGHT-edge output column -- only tap 2 (a2, dx=+1) oob
        issue(1'b0, 3'b100, 8'sd33, 8'sd44, 8'sd99, 8'sd4, 8'sd5, 8'sd6);
        // directed: middle tap oob would never happen for dx (center is
        // always in-bounds for the OUTPUT column itself), but IS possible
        // as a general per-tap mask exercise
        issue(1'b0, 3'b010, 8'sd7, 8'sd99, 8'sd9, 8'sd7, 8'sd8, 8'sd9);

        // directed: negative weights (PReLU-derived taps can be negative)
        issue(1'b1, 3'b000, 8'sd100, -8'sd100, 8'sd50, -8'sd5, 8'sd5, -8'sd3);

        @(negedge clk); valid <= 1'b0;
        repeat (10) @(posedge clk);

        // randomized: mostly back-to-back 3-row pixels, occasional partial
        // and full padding
        for (int p = 0; p < 500; p++) begin
            for (int row = 0; row < 3; row++) begin
                automatic logic [2:0] p_oob;
                automatic int unsigned roll = $urandom_range(0, 9);
                // ~10% fully padded row, ~10% single-tap padded (left or
                // right edge), ~80% no padding
                if (roll == 0)      p_oob = 3'b111;
                else if (roll == 1) p_oob = 3'b001;
                else if (roll == 2) p_oob = 3'b100;
                else                p_oob = 3'b000;
                issue(row == 0, p_oob,
                      $urandom, $urandom, $urandom,
                      $urandom, $urandom, $urandom);
            end
        end
        @(negedge clk); valid <= 1'b0;

        repeat (20) @(posedge clk);

        $display("DW MAC LANE TEST DONE: issued=%0d checked=%0d errors=%0d", issued, checked, errors);
        if (checked != issued) $display("DW MAC LANE TEST FAIL (drain incomplete)");
        else if (errors == 0)  $display("DW MAC LANE TEST PASS");
        else                   $display("DW MAC LANE TEST FAIL");
        $finish;
    end

    initial begin
        #200000;
        $display("DW MAC LANE TEST TIMEOUT");
        $finish;
    end

endmodule

`default_nettype wire
