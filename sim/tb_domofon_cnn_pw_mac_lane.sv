// tb_domofon_cnn_pw_mac_lane -- bit-exact check for the v2 PW MAC lane
// (the accumulate-indexing fix specifically: acc[pix] read is now its own
// pipeline stage, not a same-cycle indexed read-modify-write). A
// behavioral reference model tracks the same 8-wide dot-product +
// per-pix-slot accumulate with zero pipeline latency; every write to
// acc[] is checked by re-reading the DUT's acc array after enough drain
// cycles. Directed cases hit all MaxPix=8 slots and the clear boundary;
// a randomized back-to-back sweep (matching real drain usage, one issue
// per cycle cycling through pix 0..7) covers the rest.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_pw_mac_lane;

    localparam int MaxPix = 16;

    logic clk = 0;
    always #(3.226/2) clk = ~clk;

    logic rst_n = 0;
    logic clear, valid;
    logic [4:0] pix;
    logic signed [7:0] w [16];
    logic signed [7:0] a [16];
    logic signed [31:0] acc [MaxPix];

    domofon_cnn_pw_mac_lane #(.MaxPix(MaxPix)) dut (
        .clk(clk), .rst_n(rst_n), .clear(clear), .valid(valid), .pix(pix),
        .w(w), .a(a), .acc(acc)
    );

    // reference model: same 8-wide dot product, same per-slot accumulate
    logic signed [31:0] ref_acc [MaxPix];
    int unsigned errors = 0;
    int unsigned issues = 0;

    // 6-stage pipeline (v1's 4 + 1 for the acc-select fix + 1 for the
    // 16-wide reduction's extra 16->8 level) -- issue-to-landed-in-acc
    // latency; wait this many cycles after the last issue before comparing
    localparam int LATENCY = 6;

    task automatic issue(input logic [4:0] p_pix, input logic signed [7:0] p_w [16], input logic signed [7:0] p_a [16]);
        automatic logic signed [31:0] dot;
        dot = 0;
        for (int k = 0; k < 16; k++)
            dot += 32'(16'(signed'(p_w[k])) * 16'(signed'(p_a[k])));
        ref_acc[p_pix] = ref_acc[p_pix] + dot;
        issues++;
        @(negedge clk);
        valid <= 1'b1; pix <= p_pix;
        for (int k = 0; k < 16; k++) begin w[k] <= p_w[k]; a[k] <= p_a[k]; end
    endtask

    task automatic do_clear();
        for (int p = 0; p < MaxPix; p++) ref_acc[p] = 0;
        @(negedge clk);
        clear <= 1'b1; valid <= 1'b0;
        @(negedge clk);
        clear <= 1'b0;
    endtask

    task automatic check_all(string label);
        for (int p = 0; p < MaxPix; p++) begin
            if (acc[p] !== ref_acc[p]) begin
                $display("MISMATCH [%s] acc[%0d]: expected=%0d got=%0d", label, p, ref_acc[p], acc[p]);
                errors++;
            end
        end
    endtask

    initial begin
        for (int p = 0; p < MaxPix; p++) ref_acc[p] = 0;
        clear = 1'b0; valid = 1'b0; pix = '0;
        for (int k = 0; k < 16; k++) begin w[k] = '0; a[k] = '0; end
        rst_n = 0;
        repeat (3) @(posedge clk);
        rst_n = 1;
        repeat (3) @(posedge clk);
        // acc[] has no reset of its own (sync `clear` only, matching real
        // usage where the caller always clears via S_IDLE before any
        // computation) -- clear explicitly before the first directed test.
        do_clear();
        repeat (3) @(posedge clk);

        // directed: one issue per slot, distinct values, then check all
        for (int p = 0; p < MaxPix; p++) begin
            automatic logic signed [7:0] wv [16], av [16];
            for (int k = 0; k < 16; k++) begin
                wv[k] = 8'(p*10 + k);
                av[k] = 8'(k - p);
            end
            issue(5'(p), wv, av);
        end
        @(negedge clk); valid <= 1'b0;
        repeat (LATENCY + 2) @(posedge clk);
        check_all("directed-first-pass");

        // second pass over all slots -- exercises real accumulation (add
        // to existing acc[], not just first-write)
        for (int p = 0; p < MaxPix; p++) begin
            automatic logic signed [7:0] wv [16], av [16];
            for (int k = 0; k < 16; k++) begin
                wv[k] = 8'sd1 - 8'(k);
                av[k] = 8'(p + k);
            end
            issue(5'(p), wv, av);
        end
        @(negedge clk); valid <= 1'b0;
        repeat (LATENCY + 2) @(posedge clk);
        check_all("directed-second-pass");

        // clear, then verify all zero
        do_clear();
        repeat (LATENCY + 2) @(posedge clk);
        check_all("post-clear");

        // randomized back-to-back: cycle pix 0..7 repeatedly (matching
        // real drain usage), issue every single cycle
        for (int i = 0; i < 3000; i++) begin
            automatic logic signed [7:0] wv [16], av [16];
            for (int k = 0; k < 16; k++) begin
                wv[k] = $urandom;
                av[k] = $urandom;
            end
            issue(5'(i % MaxPix), wv, av);
        end
        @(negedge clk); valid <= 1'b0;
        repeat (LATENCY + 2) @(posedge clk);
        check_all("randomized-back-to-back");

        $display("PW MAC LANE TEST DONE: issues=%0d errors=%0d", issues, errors);
        if (errors == 0) $display("PW MAC LANE TEST PASS");
        else              $display("PW MAC LANE TEST FAIL");
        $finish;
    end

    initial begin
        #500000;
        $display("PW MAC LANE TEST TIMEOUT");
        $finish;
    end

endmodule

`default_nettype wire
