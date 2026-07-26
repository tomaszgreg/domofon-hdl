// tb_domofon_cnn_pw_mac_lane -- bit-exact check for the v2 PW MAC lane.
//
// Originally written for the accumulate-indexing fix (acc[pix] read is its
// own pipeline stage, not a same-cycle indexed read-modify-write).
//
// Updated 2026-07-26 for the acc[]-in-memory change: `clear` is gone (the
// whole-array write was the one thing preventing RAM inference), replaced
// by a per-issue `first` tag that overwrites the slot instead of adding to
// it, and acc[] is no longer exported as an array -- it is read back one
// slot at a time through the drain port (drain_rd/rd_pix -> rd_data,
// registered, one cycle of latency).
//
// The reference model tracks the same 16-wide dot product with zero
// pipeline latency; every slot the test has actually written is re-read
// through the drain port after enough drain cycles. Directed cases hit all
// MaxPix slots, the first-write boundary, and a second accumulating pass;
// a randomized back-to-back sweep (matching real usage, one issue per
// cycle cycling through pix 0..MaxPix-1) covers the rest.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_pw_mac_lane;

    localparam int MaxPix = 16;

    logic clk = 0;
    always #(3.226/2) clk = ~clk;

    logic rst_n = 0;
    logic valid, first;
    logic [4:0] pix;
    logic signed [7:0] w [16];
    logic signed [7:0] a [16];

    logic       drain_rd;
    logic [4:0] rd_pix;
    logic signed [31:0] rd_data;

    domofon_cnn_pw_mac_lane #(.MaxPix(MaxPix)) dut (
        .clk(clk), .rst_n(rst_n),
        .valid(valid), .first(first), .pix(pix),
        .w(w), .a(a),
        .drain_rd(drain_rd), .rd_pix(rd_pix), .rd_data(rd_data)
    );

    // reference model: same 16-wide dot product, same per-slot accumulate
    logic signed [31:0] ref_acc [MaxPix];
    bit                 ref_written [MaxPix];   // slots the test has written
    int unsigned errors = 0;
    int unsigned issues = 0;

    // 6-stage pipeline (v1's 4 + 1 for the acc-select fix + 1 for the
    // 16-wide reduction's extra 16->8 level) -- issue-to-landed-in-acc
    // latency; wait this many cycles after the last issue before reading back
    localparam int LATENCY = 6;

    task automatic issue(input logic [4:0] p_pix, input logic p_first,
                         input logic signed [7:0] p_w [16],
                         input logic signed [7:0] p_a [16]);
        automatic logic signed [31:0] dot;
        dot = 0;
        for (int k = 0; k < 16; k++)
            dot += 32'(16'(signed'(p_w[k])) * 16'(signed'(p_a[k])));
        ref_acc[p_pix]     = p_first ? dot : (ref_acc[p_pix] + dot);
        ref_written[p_pix] = 1'b1;
        issues++;
        @(negedge clk);
        valid <= 1'b1; first <= p_first; pix <= p_pix;
        for (int k = 0; k < 16; k++) begin w[k] <= p_w[k]; a[k] <= p_a[k]; end
    endtask

    // read one acc slot back through the borrowed drain port. rd_data is
    // the RAM's registered output, so the value shows up one clock after
    // the address is presented.
    task automatic read_slot(input logic [4:0] p, output logic signed [31:0] v);
        @(negedge clk);
        drain_rd <= 1'b1; rd_pix <= p;
        @(negedge clk);                 // posedge in between latched the read
        v = rd_data;
    endtask

    task automatic check_all(string label);
        automatic logic signed [31:0] got;
        for (int p = 0; p < MaxPix; p++) begin
            if (!ref_written[p]) continue;   // never written -> undefined by design
            read_slot(5'(p), got);
            if (got !== ref_acc[p]) begin
                $display("MISMATCH [%s] acc[%0d]: expected=%0d got=%0d", label, p, ref_acc[p], got);
                errors++;
            end
        end
        @(negedge clk);
        drain_rd <= 1'b0;
    endtask

    initial begin
        for (int p = 0; p < MaxPix; p++) begin
            ref_acc[p]     = 0;
            ref_written[p] = 1'b0;
        end
        valid = 1'b0; first = 1'b0; pix = '0;
        drain_rd = 1'b0; rd_pix = '0;
        for (int k = 0; k < 16; k++) begin w[k] = '0; a[k] = '0; end
        rst_n = 0;
        repeat (3) @(posedge clk);
        rst_n = 1;
        repeat (3) @(posedge clk);

        // acc[] has no reset of any kind now (that is exactly what makes it
        // inferable as memory) -- the first issue to each slot carries
        // first=1 and overwrites whatever was there.
        for (int p = 0; p < MaxPix; p++) begin
            automatic logic signed [7:0] wv [16], av [16];
            for (int k = 0; k < 16; k++) begin
                wv[k] = 8'(p*10 + k);
                av[k] = 8'(k - p);
            end
            issue(5'(p), 1'b1, wv, av);
        end
        @(negedge clk); valid <= 1'b0;
        repeat (LATENCY + 2) @(posedge clk);
        check_all("directed-first-write");

        // second pass over all slots -- exercises real accumulation (add
        // to existing acc[], first=0)
        for (int p = 0; p < MaxPix; p++) begin
            automatic logic signed [7:0] wv [16], av [16];
            for (int k = 0; k < 16; k++) begin
                wv[k] = 8'sd1 - 8'(k);
                av[k] = 8'(p + k);
            end
            issue(5'(p), 1'b0, wv, av);
        end
        @(negedge clk); valid <= 1'b0;
        repeat (LATENCY + 2) @(posedge clk);
        check_all("directed-second-pass");

        // a fresh first-write pass must DISCARD everything above, not add
        // to it -- this is the property that replaced `clear`
        for (int p = 0; p < MaxPix; p++) begin
            automatic logic signed [7:0] wv [16], av [16];
            for (int k = 0; k < 16; k++) begin
                wv[k] = 8'(k - 3);
                av[k] = 8'(p + 2*k);
            end
            issue(5'(p), 1'b1, wv, av);
        end
        @(negedge clk); valid <= 1'b0;
        repeat (LATENCY + 2) @(posedge clk);
        check_all("first-write-overwrites");

        // randomized back-to-back: cycle pix 0..MaxPix-1 repeatedly
        // (matching real S_RUN usage), issue every single cycle. The first
        // sweep through the slots carries first=1, exactly as pw_core tags
        // ict==0 && kk==0.
        for (int i = 0; i < 3000; i++) begin
            automatic logic signed [7:0] wv [16], av [16];
            for (int k = 0; k < 16; k++) begin
                wv[k] = $urandom;
                av[k] = $urandom;
            end
            issue(5'(i % MaxPix), (i < MaxPix), wv, av);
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
