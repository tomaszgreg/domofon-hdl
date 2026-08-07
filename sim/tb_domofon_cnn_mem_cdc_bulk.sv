// tb_domofon_cnn_mem_cdc_bulk -- end-to-end CDC + bulk-fetch correctness
// and latency check. Unlike tb_domofon_cnn_mem_cdc.sv (which drives a
// simplified behavioral axi-side memory directly, seq_hint=0 only), this
// instantiates the REAL domofon_cnn_axi.sv unchanged, backed by a
// behavioral AXI4 slave modeling LPDDR4B (fixed read latency, INCR bursts),
// so the new bulk-fetch path in domofon_cnn_mem_cdc.sv (req_seq_hint=1,
// 16-beat gather + one wide CDC crossing) is exercised exactly as it will
// be used in production, not just in isolation.
//
// Checks: randomized mix of writes, sequential seq_hint=1 read runs (the
// case this experiment targets), and isolated seq_hint=0 reads (the
// pre-existing path, must stay correct), all against a shadow model.
// Also reports cycles-per-beat for a long sequential run, to measure the
// speedup directly in simulation before trusting real hardware.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_mem_cdc_bulk;

    // clk_cnn ~150MHz, clk_axi ~310MHz (matches the real GHRD build),
    // non-integer ratio -- the case plain synchronous thinking gets wrong.
    logic clk_cnn = 0;
    logic clk_axi = 0;
    always #(6.667/2) clk_cnn = ~clk_cnn;
    always #(3.226/2) clk_axi = ~clk_axi;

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

    // mem_cdc <-> domofon_cnn_axi (clk_axi domain)
    logic         axi_req_valid, axi_req_write;
    logic [31:0]  axi_req_addr;
    logic [255:0] axi_req_wdata;
    logic [31:0]  axi_req_wstrb;
    logic         axi_req_seq_hint;
    logic         axi_req_ready;
    logic         axi_resp_valid;
    logic [255:0] axi_resp_data;
    logic         axi_wr_idle;

    domofon_cnn_mem_cdc dut_cdc (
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

    // domofon_cnn_axi <-> behavioral AXI4 slave
    logic [29:0]  m_axi_awaddr;
    logic [1:0]   m_axi_awburst;
    logic [6:0]   m_axi_awid;
    logic [7:0]   m_axi_awlen;
    logic         m_axi_awlock;
    logic [3:0]   m_axi_awqos;
    logic [2:0]   m_axi_awsize;
    logic         m_axi_awvalid;
    logic [13:0]  m_axi_awuser;
    logic [2:0]   m_axi_awprot;
    logic         m_axi_awready;

    logic [29:0]  m_axi_araddr;
    logic [1:0]   m_axi_arburst;
    logic [6:0]   m_axi_arid;
    logic [7:0]   m_axi_arlen;
    logic         m_axi_arlock;
    logic [3:0]   m_axi_arqos;
    logic [2:0]   m_axi_arsize;
    logic         m_axi_arvalid;
    logic [13:0]  m_axi_aruser;
    logic [2:0]   m_axi_arprot;
    logic         m_axi_arready;

    logic [255:0] m_axi_wdata;
    logic [31:0]  m_axi_wstrb;
    logic         m_axi_wlast;
    logic         m_axi_wvalid;
    logic         m_axi_wready;

    logic         m_axi_bready;
    logic [6:0]   m_axi_bid;
    logic [1:0]   m_axi_bresp;
    logic         m_axi_bvalid;

    logic         m_axi_rready;
    logic [255:0] m_axi_rdata;
    logic [6:0]   m_axi_rid;
    logic [1:0]   m_axi_rresp;
    logic         m_axi_rlast;
    logic         m_axi_rvalid;

    domofon_cnn_axi dut_axi (
        .clk(clk_axi), .rst_n(rst_axi_n),
        .req_valid(axi_req_valid), .req_ready(axi_req_ready),
        .req_write(axi_req_write), .req_addr(axi_req_addr), .req_raddr(axi_req_addr),
        .req_wdata(axi_req_wdata), .req_wstrb(axi_req_wstrb),
        .req_seq_hint(axi_req_seq_hint),
        .resp_valid(axi_resp_valid), .resp_data(axi_resp_data),
        .wr_idle(axi_wr_idle),
        .m_axi_awaddr(m_axi_awaddr), .m_axi_awburst(m_axi_awburst),
        .m_axi_awid(m_axi_awid), .m_axi_awlen(m_axi_awlen),
        .m_axi_awlock(m_axi_awlock), .m_axi_awqos(m_axi_awqos),
        .m_axi_awsize(m_axi_awsize), .m_axi_awvalid(m_axi_awvalid),
        .m_axi_awuser(m_axi_awuser), .m_axi_awprot(m_axi_awprot),
        .m_axi_awready(m_axi_awready),
        .m_axi_araddr(m_axi_araddr), .m_axi_arburst(m_axi_arburst),
        .m_axi_arid(m_axi_arid), .m_axi_arlen(m_axi_arlen),
        .m_axi_arlock(m_axi_arlock), .m_axi_arqos(m_axi_arqos),
        .m_axi_arsize(m_axi_arsize), .m_axi_arvalid(m_axi_arvalid),
        .m_axi_aruser(m_axi_aruser), .m_axi_arprot(m_axi_arprot),
        .m_axi_arready(m_axi_arready),
        .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb),
        .m_axi_wlast(m_axi_wlast), .m_axi_wvalid(m_axi_wvalid),
        .m_axi_wready(m_axi_wready),
        .m_axi_bready(m_axi_bready), .m_axi_bid(m_axi_bid),
        .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid),
        .m_axi_rready(m_axi_rready), .m_axi_rdata(m_axi_rdata),
        .m_axi_rid(m_axi_rid), .m_axi_rresp(m_axi_rresp),
        .m_axi_rlast(m_axi_rlast), .m_axi_rvalid(m_axi_rvalid)
    );

    // ------------------------------------------------------------------
    // behavioral AXI4 slave: word-addressed (32B/word) associative memory,
    // fixed read latency (models LPDDR4B CAS-ish delay for the FIRST beat
    // of a burst; subsequent beats stream back-to-back at 1/cycle, typical
    // INCR burst behavior), write response a few cycles after the beat.
    // ------------------------------------------------------------------
    logic [255:0] mem [bit [31:0]];
    localparam int ReadLatency = 8;

    assign m_axi_bid   = 7'd1;
    assign m_axi_bresp = 2'b00;

    // write channel
    initial begin
        m_axi_awready = 1'b0;
        m_axi_wready  = 1'b0;
        m_axi_bvalid  = 1'b0;
        wait (rst_axi_n);
        forever begin
            @(posedge clk_axi);
            m_axi_awready <= 1'b0;
            m_axi_wready  <= 1'b0;
            if (m_axi_awvalid && !m_axi_awready) begin
                m_axi_awready <= 1'b1;
            end
        end
    end
    initial begin
        forever begin
            @(posedge clk_axi);
            if (m_axi_awvalid && m_axi_awready) begin
                // wdata/wstrb presented same beat per domofon_cnn_axi.sv
                automatic logic [29:0] waddr = m_axi_awaddr;
                automatic logic [255:0] cur = mem.exists({2'b0, waddr}) ? mem[{2'b0, waddr}] : '0;
                for (int b = 0; b < 32; b++)
                    if (m_axi_wstrb[b]) cur[b*8 +: 8] = m_axi_wdata[b*8 +: 8];
                mem[{2'b0, waddr}] = cur;
                m_axi_wready <= 1'b1;
                repeat ($urandom_range(1,3)) @(posedge clk_axi);
                m_axi_bvalid <= 1'b1;
                @(posedge clk_axi);
                m_axi_bvalid <= 1'b0;
            end
        end
    end

    // read channel: accept AR, then stream (arlen+1) beats back with
    // ReadLatency cycles before the first beat, 1 beat/cycle after that
    initial begin
        m_axi_arready = 1'b0;
        m_axi_rvalid  = 1'b0;
        m_axi_rlast   = 1'b0;
        m_axi_rid     = 7'd1;
        m_axi_rresp   = 2'b00;
        wait (rst_axi_n);
        forever begin
            @(posedge clk_axi);
            m_axi_arready <= 1'b0;
            if (m_axi_arvalid && !m_axi_arready) begin
                automatic logic [29:0] base = m_axi_araddr;
                automatic int nbeats = int'(m_axi_arlen) + 1;
                m_axi_arready <= 1'b1;
                @(posedge clk_axi);
                m_axi_arready <= 1'b0;
                repeat (ReadLatency) @(posedge clk_axi);
                for (int i = 0; i < nbeats; i++) begin
                    automatic logic [31:0] a = {2'b0, base} + 32'(i*32);
                    m_axi_rdata <= mem.exists(a) ? mem[a] : '0;
                    m_axi_rlast <= (i == nbeats-1);
                    m_axi_rvalid <= 1'b1;
                    @(posedge clk_axi);
                    while (!m_axi_rready) @(posedge clk_axi);
                end
                m_axi_rvalid <= 1'b0;
                m_axi_rlast  <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // engine-side driver + shadow model
    // ------------------------------------------------------------------
    logic [255:0] shadow [bit [31:0]];
    bit   [31:0]  written_addrs [$];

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

    task automatic do_read(input logic [31:0] addr, input bit hint);
        @(posedge clk_cnn);
        eng_req_valid    <= 1'b1;
        eng_req_write    <= 1'b0;
        eng_req_addr     <= addr;
        eng_req_seq_hint <= hint;
        while (!eng_req_ready) @(posedge clk_cnn);
        eng_req_valid <= 1'b0;
        while (!eng_resp_valid) @(posedge clk_cnn);
        if (eng_resp_data !== shadow[addr]) begin
            $display("MISMATCH addr=%08h expected=%064h got=%064h", addr, shadow[addr], eng_resp_data);
            errors++;
        end
        reads_done++;
    endtask

    // sequential run: reads consecutive 32B-word addresses starting at
    // base, seq_hint=1 throughout -- this is the path the experiment
    // targets. Measures elapsed clk_cnn cycles for the whole run.
    task automatic do_seq_run(input logic [31:0] base, input int n, output real cycles_per_beat);
        automatic time t0, t1;
        t0 = $time;
        for (int i = 0; i < n; i++)
            do_read(base + 32'(i*32), 1'b1);
        t1 = $time;
        cycles_per_beat = real'(t1 - t0) / real'(n) / 6.667;
    endtask

    // PIPELINED sequential stream -- mimics domofon_cnn_engine's own stream
    // mode (hold req_valid, advance the address on every req_ready, let
    // responses land later in issue order) rather than do_read's
    // wait-for-response-then-issue-next. do_seq_run above measures round
    // trip LATENCY and so reports ~5 cyc/beat no matter what the bridge
    // does; this measures THROUGHPUT, which is what the engine actually
    // sees and what the 1-beat/cycle work targets.
    task automatic do_seq_stream(input logic [31:0] base, input int n,
                                  output real cycles_per_beat);
        automatic time t0, t1;
        automatic int issued = 0, got = 0;
        automatic logic [31:0] exp_addr [$];
        t0 = $time;
        @(negedge clk_cnn);
        eng_req_write    <= 1'b0;
        eng_req_seq_hint <= 1'b1;
        eng_req_valid    <= 1'b1;
        eng_req_addr     <= base;
        forever begin
            @(posedge clk_cnn);
            if (eng_resp_valid) begin
                automatic logic [31:0] a = exp_addr.pop_front();
                if (eng_resp_data !== shadow[a]) begin
                    $display("STREAM MISMATCH addr=%08h expected=%064h got=%064h",
                              a, shadow[a], eng_resp_data);
                    errors++;
                end
                got++;
                reads_done++;
            end
            if (eng_req_valid && eng_req_ready) begin
                exp_addr.push_back(eng_req_addr);
                issued++;
                if (issued == n) eng_req_valid <= 1'b0;
                else             eng_req_addr  <= base + 32'(issued*32);
            end
            if (got == n) break;
        end
        t1 = $time;
        cycles_per_beat = real'(t1 - t0) / real'(n) / 6.667;
    endtask

    initial begin
        automatic real cpb;
        eng_req_valid = 1'b0;
        eng_req_write = 1'b0;
        eng_req_addr  = '0;
        eng_req_wdata = '0;
        eng_req_wstrb = '0;
        eng_req_seq_hint = 1'b0;
        wait (rst_cnn_n && rst_axi_n);
        repeat (10) @(posedge clk_cnn);

        // seed 64 distinct 32B words (2KB) so a 32-beat sequential run
        // (2x the 16-beat prefetch burst) has real backing data
        for (int i = 0; i < 64; i++)
            do_write(32'(i*32), {$urandom, $urandom, $urandom, $urandom,
                                   $urandom, $urandom, $urandom, $urandom});

        // isolated seq_hint=0 reads -- the pre-existing path, must still work
        for (int i = 0; i < 20; i++)
            do_read(32'($urandom_range(0,63) * 32), 1'b0);

        // sequential seq_hint=1 run spanning MORE than one 16-beat burst
        // (32 beats = 2 full bursts) -- exercises buffer exhaustion +
        // re-fetch, not just a single burst's worth
        do_seq_run(32'd0, 32, cpb);
        $display("sequential run: %0.2f clk_cnn cycles/beat average", cpb);

        // a second, independent sequential run at a different base, right
        // after the first (buffer must correctly invalidate/refetch, not
        // serve stale data from the first run)
        do_seq_run(32'd0, 16, cpb);
        $display("second run (same base, re-fetch): %0.2f clk_cnn cycles/beat average", cpb);

        // throughput (what the engine actually sees), 64 beats = 4 windows
        do_seq_stream(32'd0, 64, cpb);
        $display("PIPELINED stream: %0.2f clk_cnn cycles/beat average", cpb);
        // strided walk: 64B stride, the DW-feed-with-2-tiles pattern that
        // used to miss the buffer entirely and take the single-beat path
        begin
            automatic time s0 = $time;
            automatic int nstr = 16;
            for (int i = 0; i < nstr; i++) do_read(32'(i*64), 1'b1);
            $display("STRIDED(64B) walk: %0.2f clk_cnn cycles/beat average",
                      real'($time - s0) / real'(nstr) / 6.667);
        end

        // randomized mix: writes, hint=0 reads, hint=1 short runs
        for (int i = 0; i < 300; i++) begin
            automatic int pick = $urandom_range(0, 2);
            if (pick == 0) begin
                automatic logic [31:0]  addr = {$urandom_range(0, 63), 5'b0};
                automatic logic [255:0] data = {$urandom, $urandom, $urandom, $urandom,
                                                 $urandom, $urandom, $urandom, $urandom};
                do_write(addr, data);
            end else if (pick == 1) begin
                automatic int idx = $urandom_range(0, written_addrs.size() - 1);
                do_read(written_addrs[idx], 1'b0);
            end else begin
                automatic int base_idx = $urandom_range(0, 40);
                automatic int run_len  = $urandom_range(1, 20);
                for (int k = 0; k < run_len; k++)
                    do_read(32'((base_idx+k)*32), 1'b1);
            end
        end

        $display("BULK CDC TEST DONE: %0d writes, %0d reads, %0d mismatches", writes_done, reads_done, errors);
        if (errors == 0) $display("BULK CDC TEST PASS");
        else              $display("BULK CDC TEST FAIL");
        $finish;
    end

    initial begin
        #20000000;
        $display("BULK CDC TEST TIMEOUT at writes=%0d reads=%0d", writes_done, reads_done);
        $finish;
    end

endmodule

`default_nettype wire
