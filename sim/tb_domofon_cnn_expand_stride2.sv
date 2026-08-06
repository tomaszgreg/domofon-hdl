`timescale 1ns/1ps

// The im2col pre-pass at YuNet's geometry: 640x384 source, stride 2, a
// 320x192 output grid.
//
// Until this, the expander was locked to SFace's 112x112 stride 1 -- the
// dimensions were compile-time constants -- so YuNet had to be fed a
// pre-expanded tensor built on the host, at 1.97MB of upload against 0.94MB
// and ~27ms of A55 time per detection.
//
// The check is the whole expanded tensor against the compiler's own, byte
// for byte. That is the only comparison worth making here: an expansion with
// the wrong stride, the wrong channel order or an off-by-one at a row
// boundary produces a full tensor of plausible values, the network runs on
// it, and the detections are merely wrong.
//
// Only the pre-pass is simulated. Running all 61 layers would take hours and
// prove nothing this does not.
module tb_domofon_cnn_expand_stride2;

    logic clk = 0;
    logic rst_n = 0;
    always #2.7 clk = ~clk;

    initial begin
        repeat (5) @(posedge clk);
        rst_n = 1;
    end

    localparam logic [31:0] BLOB_BASE  = 32'h0000_0000;
    localparam logic [31:0] BUF_A      = 32'h0200_0000;
    localparam logic [31:0] BUF_IN     = 32'h0300_0000;
    localparam logic [31:0] XP_SRC_OFF = 32'h0020_0000;  // matches the engine

    localparam int SRC_W = 640, SRC_H = 384;
    localparam int OUT_W = 320, OUT_H = 192;
    localparam int EXP_BYTES = OUT_W * OUT_H * 32;

    logic [31:0] cfg_blob_base, cfg_bufa, cfg_bufb, cfg_bufin, cfg_bufout;
    logic        start, busy, done;
    logic [5:0]  status_layer;

    logic         req_valid, req_write, req_ready, req_seq_hint;
    logic [31:0]  req_addr, req_wstrb;
    logic [255:0] req_wdata;
    logic         resp_valid, mem_wr_idle;
    logic [255:0] resp_data;

    domofon_cnn_engine dut (
        .clk(clk), .rst_n(rst_n),
        .cfg_blob_base(cfg_blob_base),
        .cfg_bufa(cfg_bufa), .cfg_bufb(cfg_bufb),
        .cfg_bufin(cfg_bufin), .cfg_bufout(cfg_bufout),
        .start(start), .busy(busy), .done(done),
        .status_layer(status_layer),
        .req_valid(req_valid), .req_ready(req_ready),
        .req_write(req_write), .req_addr(req_addr),
        .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .req_seq_hint(req_seq_hint),
        .resp_valid(resp_valid), .resp_data(resp_data),
        .mem_wr_idle(mem_wr_idle)
    );

    // --- sparse memory model, one 32B word per entry ---
    logic [255:0] mem [logic [31:0]];
    logic [255:0] rdat;
    logic         rvalid;

    assign req_ready   = 1'b1;
    assign resp_valid  = rvalid;
    assign resp_data   = rdat;
    assign mem_wr_idle = 1'b1;

    // Plain always, not always_ff: the initial block preloads this same
    // array, and a strict tool refuses a variable driven from two processes.
    always @(posedge clk) begin
        rvalid <= 1'b0;
        if (req_valid && req_ready) begin
            if (req_write) begin
                for (int b = 0; b < 32; b++)
                    if (req_wstrb[b])
                        mem[req_addr >> 5][b*8 +: 8] = req_wdata[b*8 +: 8];
            end else begin
                rdat   <= mem.exists(req_addr >> 5) ? mem[req_addr >> 5] : '0;
                rvalid <= 1'b1;
            end
        end
    end

    int fd, addr, mismatches, first_bad;
    byte byte_v, got_v;

    initial begin
        cfg_blob_base = BLOB_BASE;
        cfg_bufa = BUF_A; cfg_bufb = BUF_A + 32'h0040_0000;
        cfg_bufout = BUF_A + 32'h0080_0000;
        cfg_bufin = BUF_IN;
        start = 0;
        @(posedge rst_n);
        repeat (5) @(posedge clk);

        fd = $fopen("yunet_blob.bin", "rb");
        if (fd == 0) begin $display("BLAD: brak yunet_blob.bin"); $finish; end
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BLOB_BASE + addr) >> 5][((BLOB_BASE + addr) % 32)*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("blob: %0d bajtow", addr);

        // Compact source, 4 bytes per pixel with the fourth unused -- the
        // format the expander reads and CNNQuantizeInput writes.
        fd = $fopen("compact_yunet.bin", "rb");
        if (fd == 0) begin $display("BLAD: brak compact_yunet.bin"); $finish; end
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BUF_IN + XP_SRC_OFF + addr) >> 5]
               [(((BUF_IN + XP_SRC_OFF + addr) % 32))*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("obraz kompaktowy: %0d bajtow (oczekiwano %0d)", addr, SRC_W*SRC_H*4);

        cfg_bufin = BUF_IN | 32'd1;   // request the pre-pass
        @(posedge clk);
        start = 1; @(posedge clk); start = 0;

        // Wait for the expansion to finish rather than the whole network:
        // xp_done rises when the pre-pass drains, and the layers after it
        // would take hours to simulate.
        wait (dut.xp_done === 1'b1);
        repeat (20) @(posedge clk);
        $display("ekspansja zakonczona, krok2=%0d, siatka %0dx%0d, zrodlo %0dx%0d",
                 dut.xp_stride2, dut.xp_out_w, dut.xp_out_h, dut.xp_src_w, dut.xp_src_h);

        fd = $fopen("input_im2col.bin", "rb");
        if (fd == 0) begin $display("BLAD: brak input_im2col.bin"); $finish; end
        addr = 0; mismatches = 0; first_bad = -1;
        while ($fread(byte_v, fd) == 1) begin
            got_v = mem.exists((BUF_IN + addr) >> 5)
                  ? mem[(BUF_IN + addr) >> 5][(((BUF_IN + addr) % 32))*8 +: 8]
                  : 8'd0;
            if (got_v !== byte_v) begin
                if (first_bad < 0) first_bad = addr;
                mismatches++;
            end
            addr++;
        end
        $fclose(fd);

        if (addr != EXP_BYTES)
            $display("UWAGA: wzorzec ma %0d bajtow, oczekiwano %0d", addr, EXP_BYTES);
        if (mismatchesOK(mismatches))
            $display("EKSPANSJA KROK 2: %0d bajtow, 0 roznic -- TEST PASS", addr);
        else
            $display("EKSPANSJA KROK 2: %0d roznic z %0d, pierwsza na bajcie %0d -- TEST FAIL",
                     mismatches, addr, first_bad);
        $finish;
    end

    function automatic bit mismatchesOK(input int n);
        return n == 0;
    endfunction

    initial begin
        #200ms;
        $display("BLAD: timeout testbencha");
        $finish;
    end

endmodule
