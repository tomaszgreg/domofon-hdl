// tb_domofon_cnn_mem_cdc -- isolated CDC correctness check for
// domofon_cnn_mem_cdc: drives the engine-side port from clk_cnn with a
// randomized mix of writes and reads against a behavioral word memory
// living entirely in the clk_axi domain (with randomized accept/response
// latency, to stress the crossing), and checks every read returns exactly
// what was last written. The two clocks are deliberately a non-integer
// ratio (143MHz vs 310MHz) -- the case plain synchronous thinking gets
// wrong.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_mem_cdc;

    // clk_cnn ~143MHz, clk_axi 310MHz (matches the real LPDDR4B s0_axi4
    // clock period used elsewhere in this project), non-integer ratio
    logic clk_cnn = 0;
    logic clk_axi = 0;
    always #(6.99/2)   clk_cnn = ~clk_cnn;
    always #(3.226/2)  clk_axi = ~clk_axi;

    logic rst_cnn_n = 0;
    logic rst_axi_n = 0;
    initial begin
        repeat (5) @(posedge clk_cnn);
        rst_cnn_n = 1;
    end
    initial begin
        repeat (5) @(posedge clk_axi);
        rst_axi_n = 1;
    end

    // engine-side port
    logic         eng_req_valid, eng_req_write;
    logic [31:0]  eng_req_addr;
    logic [255:0] eng_req_wdata;
    logic [31:0]  eng_req_wstrb;
    logic         eng_req_seq_hint;
    logic         eng_req_ready;
    logic         eng_resp_valid;
    logic [255:0] eng_resp_data;
    logic         eng_mem_wr_idle;

    // axi-side port
    logic         axi_req_valid, axi_req_write;
    logic [31:0]  axi_req_addr;
    logic [255:0] axi_req_wdata;
    logic [31:0]  axi_req_wstrb;
    logic         axi_req_seq_hint;
    logic         axi_req_ready;
    logic         axi_resp_valid;
    logic [255:0] axi_resp_data;
    logic         axi_wr_idle;

    domofon_cnn_mem_cdc dut (
        .clk_cnn(clk_cnn), .rst_cnn_n(rst_cnn_n),
        .eng_req_valid(eng_req_valid), .eng_req_ready(eng_req_ready),
        .eng_req_write(eng_req_write), .eng_req_addr(eng_req_addr),
        .eng_req_wdata(eng_req_wdata), .eng_req_wstrb(eng_req_wstrb),
        .eng_req_seq_hint(eng_req_seq_hint),
        .eng_resp_valid(eng_resp_valid), .eng_resp_data(eng_resp_data),
        .eng_mem_wr_idle(eng_mem_wr_idle),
        .clk_axi(clk_axi), .rst_axi_n(rst_axi_n),
        .axi_req_valid(axi_req_valid), .axi_req_ready(axi_req_ready),
        .axi_req_write(axi_req_write), .axi_req_addr(axi_req_addr),
        .axi_req_wdata(axi_req_wdata), .axi_req_wstrb(axi_req_wstrb),
        .axi_req_seq_hint(axi_req_seq_hint),
        .axi_resp_valid(axi_resp_valid), .axi_resp_data(axi_resp_data),
        .axi_wr_idle(axi_wr_idle)
    );

    // ------------------------------------------------------------------
    // behavioral axi-side memory: randomized accept/response latency,
    // byte-strobed 32B-word store, single outstanding (matches the real
    // domofon_cnn_axi/engine contract this bridges)
    // ------------------------------------------------------------------
    logic [255:0] mem [bit [31:0]];
    int unsigned  wr_outstanding_model;

    assign axi_wr_idle = (wr_outstanding_model == 0);

    initial begin
        axi_req_ready  = 1'b0;
        axi_resp_valid = 1'b0;
        axi_resp_data  = '0;
        wr_outstanding_model = 0;
        wait (rst_axi_n);
        forever begin
            @(posedge clk_axi);
            axi_req_ready  <= 1'b0;
            axi_resp_valid <= 1'b0;
            if (axi_req_valid && !axi_req_ready) begin
                // random extra latency before accepting (0..3 cycles)
                automatic int unsigned delay = $urandom_range(0, 3);
                repeat (delay) @(posedge clk_axi);
                axi_req_ready <= 1'b1;
                if (axi_req_write) begin
                    automatic logic [255:0] cur = mem.exists(axi_req_addr) ? mem[axi_req_addr] : '0;
                    for (int b = 0; b < 32; b++)
                        if (axi_req_wstrb[b]) cur[b*8 +: 8] = axi_req_wdata[b*8 +: 8];
                    mem[axi_req_addr] = cur;
                    wr_outstanding_model++;
                    // "B response" a few cycles later
                    fork
                        begin
                            automatic int unsigned bdelay = $urandom_range(1, 4);
                            repeat (bdelay) @(posedge clk_axi);
                            wr_outstanding_model--;
                        end
                    join_none
                end else begin
                    automatic logic [255:0] rdata = mem.exists(axi_req_addr) ? mem[axi_req_addr] : '0;
                    automatic int unsigned rdelay = $urandom_range(1, 5);
                    @(posedge clk_axi);
                    axi_req_ready <= 1'b0;
                    repeat (rdelay) @(posedge clk_axi);
                    axi_resp_valid <= 1'b1;
                    axi_resp_data  <= rdata;
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // engine-side driver: randomized mix of writes (random addr/data) and
    // reads (from a previously-written addr), checked against a shadow
    // model kept in this testbench (independent of the DUT's own axi-side
    // memory access, so a bug that corrupts data in transit is caught)
    // ------------------------------------------------------------------
    logic [255:0] shadow [bit [31:0]];
    bit   [31:0]  written_addrs [$];

    int unsigned n_ops = 1000;
    int unsigned errors = 0;
    int unsigned reads_done = 0;
    int unsigned writes_done = 0;

    task automatic do_write(input logic [31:0] addr, input logic [255:0] data);
        @(posedge clk_cnn);
        eng_req_valid    <= 1'b1;
        eng_req_write    <= 1'b1;
        eng_req_addr     <= addr;
        eng_req_wdata    <= data;
        eng_req_wstrb    <= 32'hFFFF_FFFF;
        eng_req_seq_hint <= 1'b0;
        while (!eng_req_ready) @(posedge clk_cnn);
        eng_req_valid <= 1'b0;
        shadow[addr] = data;
        written_addrs.push_back(addr);
        writes_done++;
    endtask

    task automatic do_read(input logic [31:0] addr);
        @(posedge clk_cnn);
        eng_req_valid    <= 1'b1;
        eng_req_write    <= 1'b0;
        eng_req_addr     <= addr;
        eng_req_seq_hint <= 1'b0;
        while (!eng_req_ready) @(posedge clk_cnn);
        eng_req_valid <= 1'b0;
        while (!eng_resp_valid) @(posedge clk_cnn);
        if (eng_resp_data !== shadow[addr]) begin
            $display("MISMATCH addr=%08h expected=%064h got=%064h", addr, shadow[addr], eng_resp_data);
            errors++;
        end
        reads_done++;
    endtask

    initial begin
        eng_req_valid = 1'b0;
        eng_req_write = 1'b0;
        eng_req_addr  = '0;
        eng_req_wdata = '0;
        eng_req_wstrb = '0;
        eng_req_seq_hint = 1'b0;
        wait (rst_cnn_n && rst_axi_n);
        repeat (10) @(posedge clk_cnn);

        for (int i = 0; i < n_ops; i++) begin
            automatic bit do_wr = (written_addrs.size() == 0) || ($urandom_range(0, 1) == 0);
            if (do_wr) begin
                automatic logic [31:0]  addr = {$urandom_range(0, 15), 5'b0}; // 16 distinct 32B words
                automatic logic [255:0] data = {$urandom, $urandom, $urandom, $urandom,
                                                 $urandom, $urandom, $urandom, $urandom};
                do_write(addr, data);
            end else begin
                automatic int idx = $urandom_range(0, written_addrs.size() - 1);
                do_read(written_addrs[idx]);
            end
        end

        $display("CDC TEST DONE: %0d writes, %0d reads, %0d mismatches", writes_done, reads_done, errors);
        if (errors == 0) $display("CDC TEST PASS");
        else             $display("CDC TEST FAIL");
        $finish;
    end

    // safety timeout
    initial begin
        #6000000;
        $display("CDC TEST TIMEOUT at writes=%0d reads=%0d", writes_done, reads_done);
        $finish;
    end

endmodule

`default_nettype wire
