// tb_domofon_cnn_engine_yunet -- runs the compiled YuNet blob (format v2)
// through domofon_cnn_engine and checks every layer against
// yunet_compile.py's goldens.
//
// This is the gate for the three new primitives (maxpool 2x2/2, resize
// nearest 2x, element-wise add) and for descriptor byte offsets: SFace
// exercises none of them, so realL01/realsface_full passing says nothing
// about whether they work.
//
// Unlike the SFace testbenches this one checks EVERY layer, not just the
// ones whose buffer survives to the end -- yunet_compile.py's allocator
// packs all 61 activations into one buffer at distinct offsets, so nothing
// is overwritten and every golden stays comparable. That is a side benefit
// of the offset addressing, and it is why this testbench can be strict
// where the SFace one had to skip 25 of 28 layers.
//
// Setup (run once):
//   scripts/yunet_compile.py --model face_detection_yunet_2023mar.onnx \
//       --out build/yunet/yunet_blob.bin --golden build/yunet \
//       --h 384 --w 640 --calib build/yunet/calib/*.png
// then run from build/yunet so the .bin files resolve.
//
// The input is fed already im2col-expanded (input_im2col.bin): the engine's
// own expander is hardcoded to SFace's 112x112 (XP_W/XP_H), so YuNet cannot
// use it until that is parameterised. Production must not ship this way --
// expanded is 7.9MB per frame against 0.7MB compact.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_engine_yunet;

    // 64MB: blob + one 3840KB activation buffer + the expanded input
    localparam int MEM_WORDS = 32'h0400_0000 / 32;

    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    initial begin
        repeat (5) @(posedge clk);
        rst_n = 1;
    end

    logic [31:0] cfg_blob_base, cfg_bufa, cfg_bufb, cfg_bufin, cfg_bufout;
    logic        start, busy, done;
    logic [5:0]  status_layer;

    logic         req_valid, req_write;
    logic [31:0]  req_addr;
    logic [255:0] req_wdata;
    logic [31:0]  req_wstrb;
    logic         req_seq_hint;
    logic         req_ready;
    logic         resp_valid;
    logic [255:0] resp_data;
    logic         mem_wr_idle;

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

    localparam logic [31:0] BLOB_BASE = 32'h0000_0000;
    localparam logic [31:0] BUF_A     = 32'h0100_0000;   // 61 tensors by offset
    localparam logic [31:0] BUF_B     = 32'h0300_0000;   // unused by YuNet
    localparam logic [31:0] BUF_IN    = 32'h0200_0000;
    localparam logic [31:0] BUF_OUT   = 32'h0380_0000;

    logic [255:0] mem [0:MEM_WORDS-1];

    assign req_ready = 1'b1;
    assign mem_wr_idle = 1'b1;

    logic        read_pending;
    logic [31:0] read_addr_reg;

    always @(posedge clk) begin
        if (!rst_n) begin
            resp_valid   <= 1'b0;
            read_pending <= 1'b0;
        end else begin
            resp_valid <= 1'b0;
            if (read_pending) begin
                resp_data    <= mem[read_addr_reg >> 5];
                resp_valid   <= 1'b1;
                read_pending <= 1'b0;
            end
            if (req_valid && req_ready) begin
                if (req_write) begin
                    for (int b = 0; b < 32; b++)
                        if (req_wstrb[b])
                            mem[req_addr >> 5][b*8 +: 8] <= req_wdata[b*8 +: 8];
                end else begin
                    read_addr_reg <= req_addr;
                    read_pending  <= 1'b1;
                end
            end
        end
    end

    int unsigned errors = 0;
    int unsigned layers_checked = 0;
    int unsigned ch_bad [32];

    // descriptor fields, read straight back out of the loaded blob so the
    // testbench cannot disagree with the compiler about the layout
    function automatic int desc_field(input int layer, input int word_off);
        logic [31:0] addr;
        addr = 32'h40 + layer*64 + word_off*4;
        desc_field = mem[addr>>5][(addr%32)*8 +: 32];
    endfunction

    task automatic check_layer(input int li);
        int fd, addr, mismatches, kind, out_c, out_h, out_w, dst_sel, dst_off, cpad;
        logic [7:0] gbyte, got;
        logic [31:0] base;
        string fname;

        kind    = desc_field(li, 0);
        out_c   = desc_field(li, 4);
        out_h   = desc_field(li, 5);
        out_w   = desc_field(li, 6);
        dst_sel = desc_field(li, 11);
        dst_off = desc_field(li, 14);
        cpad    = ((out_c + 31) / 32) * 32;

        case (dst_sel)
            0: base = BUF_A;
            1: base = BUF_B;
            2: base = BUF_IN;
            default: base = BUF_OUT;
        endcase
        base = base + dst_off;

        fname = (li < 10) ? $sformatf("layer0%0d_out.bin", li)
                          : $sformatf("layer%0d_out.bin", li);
        fd = $fopen(fname, "rb");
        if (fd == 0) begin
            $display("ERROR: brak %s", fname);
            errors++;
            return;
        end
        addr = 0;
        mismatches = 0;
        for (int c = 0; c < 32; c++) ch_bad[c] = 0;
        while ($fread(gbyte, fd) == 1) begin
            got = mem[(base + addr) >> 5][((base+addr) % 32)*8 +: 8];
            if (got !== gbyte) begin
                if (mismatches < 8)
                    $display("MISMATCH L%02d(kind=%0d) bajt %0d: got=%0d want=%0d (pix=%0d ch=%0d)",
                              li, kind, addr, $signed(got), $signed(gbyte), addr/cpad, addr%cpad);
                mismatches++;
                if ((addr % cpad) < 32) ch_bad[addr % cpad]++;
            end
            addr++;
        end
        if (mismatches > 0 && (li == 37 || li == 38)) begin
            $write("  bledy wg kanalu L%02d:", li);
            for (int c = 0; c < 32; c++) $write(" %0d", ch_bad[c]);
            $display("");
        end
        $fclose(fd);
        layers_checked++;
        if (mismatches > 0)
            $display("L%02d kind=%0d %0dx%0dx%0d: %0d z %0d bajtow ZLE",
                      li, kind, out_c, out_h, out_w, mismatches, addr);
        errors += mismatches;
    endtask

    initial begin
        int fd, addr, n_layers;
        logic [7:0] byte_v;

        start = 1'b0;
        cfg_blob_base = BLOB_BASE;
        cfg_bufa = BUF_A; cfg_bufb = BUF_B;
        cfg_bufin = BUF_IN; cfg_bufout = BUF_OUT;

        for (int i = 0; i < MEM_WORDS; i++) mem[i] = '0;

        fd = $fopen("yunet_blob.bin", "rb");
        if (fd == 0) begin $display("ERROR: brak yunet_blob.bin"); $finish; end
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BLOB_BASE + addr) >> 5][((BLOB_BASE+addr) % 32)*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("blob: %0d bajtow", addr);

        fd = $fopen("input_im2col.bin", "rb");
        if (fd == 0) begin $display("ERROR: brak input_im2col.bin"); $finish; end
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BUF_IN + addr) >> 5][((BUF_IN+addr) % 32)*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("wejscie im2col: %0d bajtow", addr);

        n_layers = mem[(BLOB_BASE+8)>>5][((BLOB_BASE+8)%32)*8 +: 32];
        $display("n_layers = %0d, wersja = %0d", n_layers,
                 mem[(BLOB_BASE+4)>>5][((BLOB_BASE+4)%32)*8 +: 32]);

        @(posedge rst_n);
        repeat (3) @(posedge clk);
        start = 1'b1;
        @(posedge clk);
        start = 1'b0;

        begin
            int timeout_cycles = 0;
            while (!done && timeout_cycles < 200000000) begin
                @(posedge clk);
                timeout_cycles++;
            end
            if (!done) begin
                $display("TIMEOUT (status_layer=%0d)", status_layer);
                $finish;
            end
            $display("gotowe po %0d cyklach", timeout_cycles);
        end

        repeat (5) @(posedge clk);

        // every layer is checkable: the compiler's allocator gives each
        // tensor its own offset, so nothing gets overwritten
        for (int li = 0; li < n_layers; li++) check_layer(li);

        $display("sprawdzono %0d z %0d warstw, bledow: %0d",
                  layers_checked, n_layers, errors);
        if (errors == 0) $display("YUNET TEST PASS");
        else             $display("YUNET TEST FAIL");
        $finish;
    end

endmodule

`default_nettype wire
