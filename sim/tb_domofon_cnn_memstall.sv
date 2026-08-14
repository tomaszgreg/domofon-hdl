`timescale 1ns/1ps

// How much of an inference is the engine waiting for LPDDR4B?
//
// The existing engine testbenches answer 8.8M cycles for SFace, and the
// hardware takes about twice that. The gap is entirely in what they do not
// model: they drive the engine's memory port directly, with req_ready tied
// high and a response every next cycle, so neither domofon_cnn_axi's
// prefetcher nor the memory's latency exists in them at all. Every estimate
// this project has made for the CNN path came from that number and was
// therefore wrong by 2x at the root.
//
// This one instantiates the whole stack -- engine, CDC, AXI adapter -- with
// a slave that answers on a configurable delay, and counts where the cycles
// go. The point is a loop measured in minutes: a 40-minute fabric build per
// experiment is why the prefetcher has never been tuned against anything.
//
// +LAT=<n> sets the read latency in AXI clocks (default 40, roughly what an
// EMIF round trip costs at 310MHz).
module tb_domofon_cnn_memstall;

    logic clk_axi = 0;
    logic clk_cnn = 0;
    logic rst_n = 0;
    always #1.61 clk_axi = ~clk_axi;   // ~310MHz
    always #2.63 clk_cnn = ~clk_cnn;   // ~190MHz

    initial begin
        repeat (10) @(posedge clk_axi);
        rst_n = 1;
    end

    localparam logic [31:0] BLOB_BASE = 32'h0000_0000;
    logic [31:0] BUF_A_SEL;
    localparam logic [31:0] BUF_B     = 32'h00B0_0000;
    localparam logic [31:0] BUF_IN    = 32'h00C0_0000;
    localparam logic [31:0] BUF_OUT   = 32'h00F0_0000;

    logic        start, busy, done;
    logic [5:0]  layer;
    logic [31:0] words_count;

    logic [29:0]  awaddr, araddr;
    logic [7:0]   arlen;
    logic         awvalid, awready, arvalid, arready;
    logic [255:0] wdata, rdata;
    logic [31:0]  wstrb;
    logic         wvalid, wready, wlast, rvalid, rready, rlast, bvalid, bready;

    // Pre-processor client. It writes the NEXT detection's input while the
    // engine runs this one -- the two are concurrent by design, since the host
    // starts SFace inside the same frame pass the pre-processor feeds off.
    // Nothing else simulates that overlap, and leaving these ports
    // unconnected made pre_req_valid an X that poisoned the arbiter.
    logic         pre_req_valid;
    wire          pre_req_ready;
    logic [31:0]  pre_req_addr;
    logic [255:0] pre_req_wdata;
    int           pre_sent, pre_landed, pre_gap;
    bit           pre_on;

    domofon_cnn_top dut (
        .pre_req_valid(pre_req_valid), .pre_req_ready(pre_req_ready),
        .pre_req_addr(pre_req_addr), .pre_req_wdata(pre_req_wdata),
        .pre_req_wstrb(32'hffff_ffff), .pre_wr_idle(),
        .clk_axi(clk_axi), .rst_n(rst_n), .clk_cnn(clk_cnn), .rst_cnn_n(rst_n),
        .cnn_start_seq(start),
        .cnn_blob_base(BLOB_BASE), .cnn_bufa(BUF_A_SEL), .cnn_bufb(BUF_B),
        .cnn_bufin(BUF_IN), .cnn_bufout(BUF_OUT),
        .cnn_mem_addr(32'd0), .cnn_mem_wdata(32'd0),
        .cnn_mem_wseq(1'b0), .cnn_mem_rseq(1'b0), .cnn_mem_flush_seq(1'b0),
        .cnn_soft_rst(1'b0),
        .cnn_busy(busy), .cnn_done(done), .cnn_layer(layer),
        .cnn_mem_rdata(), .cnn_mem_rack_seq(), .cnn_words_count(words_count),

        .m_axi_awaddr(awaddr), .m_axi_awburst(), .m_axi_awid(), .m_axi_awlen(),
        .m_axi_awlock(), .m_axi_awqos(), .m_axi_awsize(), .m_axi_awvalid(awvalid),
        .m_axi_awuser(), .m_axi_awprot(), .m_axi_awready(awready),
        .m_axi_araddr(araddr), .m_axi_arburst(), .m_axi_arid(), .m_axi_arlen(arlen),
        .m_axi_arlock(), .m_axi_arqos(), .m_axi_arsize(), .m_axi_arvalid(arvalid),
        .m_axi_aruser(), .m_axi_arprot(), .m_axi_arready(arready),
        .m_axi_wdata(wdata), .m_axi_wstrb(wstrb), .m_axi_wlast(wlast),
        .m_axi_wvalid(wvalid), .m_axi_wready(wready),
        .m_axi_bready(bready), .m_axi_bid(7'd0), .m_axi_bresp(2'd0), .m_axi_bvalid(bvalid),
        .m_axi_rready(rready), .m_axi_rdata(rdata), .m_axi_rid(7'd0), .m_axi_rresp(2'd0),
        .m_axi_rlast(rlast), .m_axi_rvalid(rvalid)
    );

    // ---- pre-processor write generator ----
    // Paced like the real thing rather than as fast as it is granted: the
    // block emits one 32-byte line per output pixel-octet, which the pixel
    // rate spaces about 24 clk_100 cycles apart -- roughly 74 clk_axi. Held
    // valid until ready, and every line carries its own address in its data so
    // the check at the end is per line rather than a count.
    localparam logic [31:0] PRE_BASE = 32'h0310_0000;
    localparam int          PRE_LINES = 2000;

    initial begin
        pre_req_valid = 1'b0;
        pre_req_addr  = '0;
        pre_req_wdata = '0;
        pre_sent      = 0;
        pre_gap       = 74;
        wait (pre_on);
        for (int i = 0; i < PRE_LINES; i++) begin
            repeat (pre_gap) @(posedge clk_axi);
            pre_req_addr  <= PRE_BASE + 32'(i) * 32'd32;
            pre_req_wdata <= {224'hA5, 32'(i)};
            pre_req_valid <= 1'b1;
            @(posedge clk_axi);
            while (!pre_req_ready) @(posedge clk_axi);
            pre_req_valid <= 1'b0;
            pre_sent = i + 1;
        end
    end

    // ---- memory with latency ----
    logic [255:0] mem [logic [31:0]];
    longint rd_burst_blob, rd_beats_blob, rd_burst_act, rd_beats_act;
    longint rd_burst_in, rd_beats_in;
    longint blob_bytes;
    int LAT, WIN;

    // read burst state
    logic [29:0] r_addr;
    int          r_beats, r_left, r_delay;
    logic        r_active;

    assign arready = !r_active;
    assign awready = 1'b1;
    assign wready  = 1'b1;

    always @(posedge clk_axi or negedge rst_n) begin
        if (!rst_n) begin
            r_active <= 1'b0; rvalid <= 1'b0; rlast <= 1'b0;
            bvalid <= 1'b0; r_left <= 0; r_delay <= 0;
        end else begin
            // writes: accepted immediately, B one cycle later
            bvalid <= wvalid && wready && wlast;
            if (wvalid && wready) begin
                for (int b = 0; b < 32; b++)
                    if (wstrb[b]) mem[{2'b0, awaddr} >> 5][b*8 +: 8] = wdata[b*8 +: 8];
            end

            rvalid <= 1'b0;
            rlast  <= 1'b0;
            if (arvalid && arready) begin
                r_active <= 1'b1;
                r_addr   <= araddr;
                r_left   <= arlen + 1;
                r_delay  <= LAT;
                // Where the reads go. The blob is the weights, everything
                // above BUF_A_SEL is activations -- the split decides whether
                // parking the weights in on-chip memory is worth anything.
                // Bucket by the real bases, not by "below BUF_A_SEL": BUF_IN
                // and BUF_B both sit below it, so that split counted the
                // input image as weights and reported 100% blob.
                if ({2'b00, araddr} < blob_bytes) begin
                    rd_burst_blob <= rd_burst_blob + 1;
                    rd_beats_blob <= rd_beats_blob + (arlen + 1);
                end else if ({2'b00, araddr} >= BUF_IN && {2'b00, araddr} < BUF_OUT) begin
                    rd_burst_in <= rd_burst_in + 1;
                    rd_beats_in <= rd_beats_in + (arlen + 1);
                end else begin
                    rd_burst_act <= rd_burst_act + 1;
                    rd_beats_act <= rd_beats_act + (arlen + 1);
                end
            end else if (r_active) begin
                if (r_delay > 0) begin
                    r_delay <= r_delay - 1;
                end else if (rready || !rvalid) begin
                    // one beat per cycle once the first has landed, which is
                    // what an EMIF does for an INCR burst
                    rdata  <= mem.exists({2'b0, r_addr} >> 5) ? mem[{2'b0, r_addr} >> 5] : '0;
                    rvalid <= 1'b1;
                    rlast  <= (r_left == 1);
                    r_addr <= r_addr + 30'd32;
                    r_left <= r_left - 1;
                    if (r_left == 1) r_active <= 1'b0;
                end
            end
        end
    end

    // ---- where the cycles go ----
    // Counted in the AXI domain because that is where the adapter lives.
    longint cyc_total, cyc_arwait, cyc_rdata, cyc_reqstall;
    // Output beats written: progress that does not depend on which layer the
    // engine happens to be in, which matters because YuNet's first layer is
    // long enough to fill the whole window.
    longint wr_beats;
    always @(posedge clk_axi) begin
        if (rst_n && busy) begin
            cyc_total <= cyc_total + 1;
            // The stall that matters is NOT req_valid && !req_ready -- the
            // adapter accepts essentially every request, so that counter
            // reads 0.0% and says nothing. What costs is the gap between
            // accepting a read and returning its data.
            if (dut.u_axi.single_pending || dut.u_axi.first_pending)
                cyc_reqstall <= cyc_reqstall + 1;
            // AR issued, no data back yet: raw memory latency
            if (dut.u_axi.ar_busy && !rvalid)
                cyc_arwait <= cyc_arwait + 1;
            if (rvalid) cyc_rdata <= cyc_rdata + 1;
            if (wvalid && wready) wr_beats <= wr_beats + 1;
        end
    end

    int fd, addr;
    string blob_file, in_file;
    bit use_yunet = 0;
    byte byte_v;
    longint t0, t1;

    initial begin
        if (!$value$plusargs("LAT=%d", LAT)) LAT = 40;
        if (!$value$plusargs("WIN=%d", WIN)) WIN = 1;
        cyc_total = 0; cyc_arwait = 0; cyc_rdata = 0; cyc_reqstall = 0; wr_beats = 0;
        rd_burst_blob = 0; rd_beats_blob = 0; rd_burst_act = 0; rd_beats_act = 0;
        rd_burst_in = 0; rd_beats_in = 0; blob_bytes = 0;
        start = 0;
        @(posedge rst_n);
        repeat (10) @(posedge clk_axi);

        if (!$value$plusargs("BLOB=%s", blob_file)) blob_file = "sface_blob.bin";
        if (!$value$plusargs("IN=%s", in_file))     in_file   = "input_int8.bin";
        // YuNet places every activation inside one buffer via byte offsets;
        // 3.75MB of it, which will not fit between SFace's A and B bases.
        use_yunet = $test$plusargs("YUNET");
        BUF_A_SEL = use_yunet ? 32'h0200_0000 : 32'h00A0_0000;
        fd = $fopen(blob_file, "rb");
        if (fd == 0) begin $display("BLAD: brak sface_blob.bin"); $finish; end
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BLOB_BASE + addr) >> 5][((BLOB_BASE + addr) % 32)*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        blob_bytes = addr;
        $display("blob: %0d bajtow, opoznienie odczytu: %0d taktow AXI", addr, LAT);

        fd = $fopen(in_file, "rb");
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BUF_IN + addr) >> 5][((BUF_IN + addr) % 32)*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("wejscie: %0d bajtow (rozwiniete)", addr);

        @(posedge clk_axi);
        start = 1;
        t0 = $time;
        wait (busy === 1'b1);
        // Only once the engine is actually running: the point is contention,
        // and starting the generator earlier would mostly measure an idle port.
        pre_on = $test$plusargs("PREPROC");
        // A window, not the whole inference: 60ms of simulated time takes
        // hours of wall clock, and the ratios are what this measures.
        fork
            wait (done === 1'b1);
            #(WIN * 1ms);
        join_any
        t1 = $time;

        $display("\n--- gdzie ida cykle (domena AXI, %0d MHz) ---", 310);
        $display("  calosc          %0d cykli", cyc_total);
        $display("  czekanie na AR  %0d (%0.1f%%)  <- surowe opoznienie pamieci",
                 cyc_arwait, 100.0*cyc_arwait/cyc_total);
        $display("  dane wracaja    %0d (%0.1f%%)", cyc_rdata, 100.0*cyc_rdata/cyc_total);
        $display("  odczyt w locie, dane jeszcze nie wrocily %0d (%0.1f%%)",
                 cyc_reqstall, 100.0*cyc_reqstall/cyc_total);
        $display("  zapisane beaty wyniku %0d  <- przepustowosc", wr_beats);
        $display("  odczyty wag (blob)      %0d burstow, %0d beatow (%0.2f MB)",
                 rd_burst_blob, rd_beats_blob, rd_beats_blob*32.0/1048576.0);
        $display("  odczyty wejscia         %0d burstow, %0d beatow (%0.2f MB)",
                 rd_burst_in, rd_beats_in, rd_beats_in*32.0/1048576.0);
        $display("  odczyty aktywacji       %0d burstow, %0d beatow (%0.2f MB)",
                 rd_burst_act, rd_beats_act, rd_beats_act*32.0/1048576.0);
        if (rd_beats_blob + rd_beats_act + rd_beats_in > 0)
            $display("  wagi to %0.1f%% beatow odczytu i %0.1f%% burstow",
                     100.0*rd_beats_blob/(rd_beats_blob+rd_beats_act+rd_beats_in),
                     100.0*rd_burst_blob/(rd_burst_blob+rd_burst_act+rd_burst_in));
        $display("  czas symulowany %0.2f ms, warstwa %0d", (t1-t0)/1000000.0, layer);

        if (pre_on) begin
            // Every line the generator handshaked away must be in memory, at
            // its own address, with its own payload. A count would pass on a
            // client that got granted but wrote to the wrong place -- which is
            // exactly what a broken three-way mux does.
            pre_landed = 0;
            for (int i = 0; i < pre_sent; i++) begin
                automatic logic [31:0] a = PRE_BASE + 32'(i) * 32'd32;
                if (mem.exists(a >> 5) && mem[a >> 5] === {224'hA5, 32'(i)})
                    pre_landed++;
                else if (pre_landed == i)
                    $display("BLAD: linia %0d preprocesora nie dotarla pod %08h", i, a);
            end
            $display("  preprocesor: wyslane %0d, w pamieci %0d", pre_sent, pre_landed);
            if (pre_landed != pre_sent) begin
                $display("TEST FAIL: %0d z %0d linii preprocesora przepadlo w trakcie pracy silnika",
                         pre_sent - pre_landed, pre_sent);
                $finish;
            end
            if (pre_sent < 100) begin
                $display("TEST FAIL: preprocesor dostal tylko %0d grantow -- port go glodzi", pre_sent);
                $finish;
            end
            $display("TEST PASS: preprocesor pisze w trakcie pracy silnika, nic nie ginie");
        end
        $finish;
    end

    initial begin
        #400ms;
        $display("BLAD: timeout");
        $finish;
    end

endmodule
