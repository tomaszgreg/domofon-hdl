// tb_domofon_cnn_engine -- full-network run: blob + im2col input in a
// behavioral 32B-word memory, sequencer executes all 28 layers, final FC
// result compared word for word against the compiler golden.
//
//   vsim +BLOB=<blob> +GOLD=<dir>

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_engine;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    localparam logic [31:0] BLOB_BASE = 32'h0000_0000;
    localparam logic [31:0] BUFA      = 32'h00A0_0000;
    localparam logic [31:0] BUFB      = 32'h00B0_0000;
    localparam logic [31:0] BUFIN     = 32'h00C0_0000;
    localparam logic [31:0] BUFOUT    = 32'h00D0_0000;
    localparam int          MEM_BYTES = 32'h00E0_0000;

    logic         start, busy, done;
    logic [5:0]   status_layer;
    logic         req_valid, req_ready, req_write;
    logic [31:0]  req_addr;
    logic [255:0] req_wdata;
    logic [31:0]  req_wstrb;
    logic         req_seq_hint;
    logic         resp_valid;
    logic [255:0] resp_data;
    logic         wr_idle;

    domofon_cnn_engine dut (
        .clk(clk), .rst_n(rst_n),
        .cfg_blob_base(BLOB_BASE), .cfg_bufa(BUFA), .cfg_bufb(BUFB),
        .cfg_bufin(BUFIN), .cfg_bufout(BUFOUT),
        .start(start), .busy(busy), .done(done), .status_layer(status_layer),
        .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write),
        .req_addr(req_addr), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .req_seq_hint(req_seq_hint),
        .resp_valid(resp_valid), .resp_data(resp_data),
        .mem_wr_idle(wr_idle)
    );

    // AXI wires between adapter and the behavioral slave
    logic [29:0]  axi_awaddr;
    logic [1:0]   axi_awburst;
    logic [6:0]   axi_awid;
    logic [7:0]   axi_awlen;
    logic         axi_awlock;
    logic [3:0]   axi_awqos;
    logic [2:0]   axi_awsize;
    logic         axi_awvalid;
    logic [13:0]  axi_awuser;
    logic [2:0]   axi_awprot;
    logic         axi_awready;
    logic [29:0]  axi_araddr;
    logic [1:0]   axi_arburst;
    logic [6:0]   axi_arid;
    logic [7:0]   axi_arlen;
    logic         axi_arlock;
    logic [3:0]   axi_arqos;
    logic [2:0]   axi_arsize;
    logic         axi_arvalid;
    logic [13:0]  axi_aruser;
    logic [2:0]   axi_arprot;
    logic         axi_arready;
    logic [255:0] axi_wdata;
    logic [31:0]  axi_wstrb;
    logic         axi_wlast;
    logic         axi_wvalid;
    logic         axi_wready;
    logic         axi_bready;
    logic [6:0]   axi_bid;
    logic [1:0]   axi_bresp;
    logic         axi_bvalid;
    logic         axi_rready;
    logic [255:0] axi_rdata;
    logic [6:0]   axi_rid;
    logic [1:0]   axi_rresp;
    logic         axi_rlast;
    logic         axi_rvalid;

    domofon_cnn_axi u_axi (
        .clk(clk), .rst_n(rst_n),
        .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write),
        .req_addr(req_addr), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .req_seq_hint(req_seq_hint),
        .resp_valid(resp_valid), .resp_data(resp_data), .wr_idle(wr_idle),
        .m_axi_awaddr(axi_awaddr), .m_axi_awburst(axi_awburst),
        .m_axi_awid(axi_awid), .m_axi_awlen(axi_awlen),
        .m_axi_awlock(axi_awlock), .m_axi_awqos(axi_awqos),
        .m_axi_awsize(axi_awsize), .m_axi_awvalid(axi_awvalid),
        .m_axi_awuser(axi_awuser), .m_axi_awprot(axi_awprot),
        .m_axi_awready(axi_awready),
        .m_axi_araddr(axi_araddr), .m_axi_arburst(axi_arburst),
        .m_axi_arid(axi_arid), .m_axi_arlen(axi_arlen),
        .m_axi_arlock(axi_arlock), .m_axi_arqos(axi_arqos),
        .m_axi_arsize(axi_arsize), .m_axi_arvalid(axi_arvalid),
        .m_axi_aruser(axi_aruser), .m_axi_arprot(axi_arprot),
        .m_axi_arready(axi_arready),
        .m_axi_wdata(axi_wdata), .m_axi_wstrb(axi_wstrb),
        .m_axi_wlast(axi_wlast), .m_axi_wvalid(axi_wvalid),
        .m_axi_wready(axi_wready),
        .m_axi_bready(axi_bready), .m_axi_bid(axi_bid),
        .m_axi_bresp(axi_bresp), .m_axi_bvalid(axi_bvalid),
        .m_axi_rready(axi_rready), .m_axi_rdata(axi_rdata),
        .m_axi_rid(axi_rid), .m_axi_rresp(axi_rresp),
        .m_axi_rlast(axi_rlast), .m_axi_rvalid(axi_rvalid)
    );

    // ------------------------------------------------------------------
    // behavioral AXI slave: strobed single-beat writes, INCR read bursts,
    // randomized latency/stalls to shake out handshake bugs
    // ------------------------------------------------------------------
    byte unsigned mem [0:MEM_BYTES-1];

    assign axi_awready = 1'b1;
    assign axi_wready  = 1'b1;
    assign axi_bid     = 7'd1;
    assign axi_bresp   = 2'b00;
    assign axi_rid     = 7'd1;
    assign axi_rresp   = 2'b00;

    // B responses must be COUNTED: the adapter posts up to 8 writes, a
    // single pending-flag here silently coalesced them and deadlocked the
    // wr_outstanding counter
    logic [29:0] wr_addr_q;
    int          b_owed = 0;
    always @(posedge clk) begin
        automatic int owed = b_owed;
        axi_bvalid <= 1'b0;
        if (axi_awvalid && axi_awready)
            wr_addr_q <= axi_awaddr;
        if (axi_wvalid && axi_wready) begin
            // strobed write against the address of the matching AW: with the
            // adapter's lockstep AW+W issue, wr_addr_q is captured the same
            // cycle W lands, so use the live AW address when both fire now
            automatic logic [29:0] a =
                (axi_awvalid && axi_awready) ? axi_awaddr : wr_addr_q;
            for (int b = 0; b < 32; b++)
                if (axi_wstrb[b])
                    mem[a + b] <= axi_wdata[b*8 +: 8];
            owed = owed + 1;
        end
        if (owed > 0 && ($urandom_range(0, 2) == 0)) begin
            axi_bvalid <= 1'b1;
            owed = owed - 1;
        end
        b_owed <= owed;
    end

    logic [29:0] rd_addr_q;
    logic [8:0]  beats_total;
    logic [8:0]  beat_idx;
    logic        rd_active = 1'b0;
    always @(posedge clk) begin
        if (!rd_active) begin
            axi_rvalid <= 1'b0;
            axi_arready <= 1'b1;
            if (axi_arvalid && axi_arready) begin
                rd_addr_q   <= axi_araddr;
                beats_total <= 9'(axi_arlen) + 9'd1;
                beat_idx    <= '0;
                rd_active   <= 1'b1;
                axi_arready <= 1'b0;
            end
        end else begin
            automatic logic [8:0] idx;
            if (axi_rvalid && axi_rready) begin
                beat_idx <= beat_idx + 9'd1;
                axi_rvalid <= 1'b0;
                if (beat_idx + 9'd1 == beats_total)
                    rd_active <= 1'b0;
            end
            idx = (axi_rvalid && axi_rready) ? beat_idx + 9'd1 : beat_idx;
            if ((!axi_rvalid || axi_rready) && idx < beats_total
                && ($urandom_range(0, 3) != 0)) begin
                for (int b = 0; b < 32; b++)
                    axi_rdata[b*8 +: 8] <= mem[32'(rd_addr_q) + 32'(idx) * 32 + b];
                axi_rvalid <= 1'b1;
                axi_rlast  <= (idx + 9'd1 == beats_total);
            end
        end
    end

    // ------------------------------------------------------------------
    function automatic void load_at(input string path, input int unsigned base);
        int fd, sz, got;
        byte unsigned tmp [];
        fd = $fopen(path, "rb");
        if (fd == 0) $fatal(1, "cannot open %s", path);
        void'($fseek(fd, 0, 2));
        sz = $ftell(fd);
        void'($fseek(fd, 0, 0));
        tmp = new [sz];
        got = $fread(tmp, fd);
        if (got != sz) $fatal(1, "short read %s", path);
        $fclose(fd);
        for (int i = 0; i < sz; i++) mem[base + i] = tmp[i];
    endfunction

    byte unsigned exp_fc [];
    time t_start;

    initial begin
        string blob_path, gold_dir;
        int errors = 0;

        if (!$value$plusargs("BLOB=%s", blob_path)) $fatal(1, "+BLOB= required");
        if (!$value$plusargs("GOLD=%s", gold_dir))  $fatal(1, "+GOLD= required");

        load_at(blob_path, BLOB_BASE);
        load_at({gold_dir, "/input_int8.bin"}, BUFIN);
        begin
            int fd, sz, got;
            fd = $fopen({gold_dir, "/fc_out_i32.bin"}, "rb");
            if (fd == 0) $fatal(1, "cannot open golden fc");
            void'($fseek(fd, 0, 2)); sz = $ftell(fd); void'($fseek(fd, 0, 0));
            exp_fc = new [sz];
            got = $fread(exp_fc, fd);
            $fclose(fd);
        end

        start = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);
        start = 1;
        t_start = $time;
        @(negedge clk);
        start = 0;

        wait (done);
        begin
            automatic real cyc = real'(($time - t_start)) / 10.0; // 10ns/cycle
            $display("INFERENCE CYCLES: %.0f (@310MHz=%.2fms @150MHz=%.2fms)",
                     cyc, cyc/310.0e3, cyc/150.0e3);
        end
        @(negedge clk);

        for (int unsigned i = 0; i < exp_fc.size(); i++) begin
            if (mem[BUFOUT + i] !== exp_fc[i]) begin
                if (errors < 10)
                    $display("FC MISMATCH @%0d: got %02x exp %02x",
                             i, mem[BUFOUT + i], exp_fc[i]);
                errors++;
            end
        end
        if (errors == 0)
            $display("FULL NET PASS (%0d fc bytes)", exp_fc.size());
        else
            $display("FULL NET FAIL: %0d mismatches", errors);
        $finish;
    end

    // progress + generous timeout (single-outstanding memory is slow)
    initial begin
        forever begin
            #2ms;
            $display("progress: layer=%0d state=busy=%0d t=%0t", status_layer, busy, $time);
        end
    end

    initial begin
        #400ms;
        $fatal(1, "timeout");
    end

endmodule

`default_nettype wire
