// tb_domofon_cnn_engine_realsface_full -- runs the REAL, complete 28-layer
// compiled SFace blob through domofon_cnn_engine in simulation and checks
// EVERY layer's output (not just L00/L01, see
// tb_domofon_cnn_engine_realL01.sv for that narrower repro) against the
// compiler's own golden layerNN_out.bin files plus the final raw FC output
// (fc_out_i32.bin), bit-exact. This is the full-network regression check
// for the dw_core acc32-capture-gating fix (row_last/acc_final).
//
// Setup: copy hdl/scripts/sface_compile.py's --golden output (input_int8.bin,
// layer00_out.bin..layer26_out.bin, fc_out_i32.bin) and the unmodified
// sface_blob.bin (all 28 layers, NOT patched) into this build dir.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_engine_realsface_full;

    localparam int MEM_WORDS = 32'h0100_0000 / 32; // 16MB word-addressable space

    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    initial begin
        repeat (5) @(posedge clk);
        rst_n = 1;
    end

    logic [31:0] cfg_blob_base, cfg_bufa, cfg_bufb, cfg_bufin, cfg_bufout;
    logic        start;
    logic        busy, done;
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

    logic [255:0] mem [0:MEM_WORDS-1];

    assign req_ready = 1'b1;
    assign mem_wr_idle = 1'b1;

    logic        read_pending;
    logic [31:0] read_addr_reg;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            resp_valid   <= 1'b0;
            read_pending <= 1'b0;
        end else begin
            resp_valid <= 1'b0;
            if (read_pending) begin
                read_pending <= 1'b0;
                resp_valid   <= 1'b1;
                resp_data    <= mem[read_addr_reg[31:5]];
            end
            if (req_valid) begin
                if (req_write) begin
                    for (int b = 0; b < 32; b++)
                        if (req_wstrb[b]) mem[req_addr[31:5]][b*8 +: 8] <= req_wdata[b*8 +: 8];
                end else begin
                    read_pending  <= 1'b1;
                    read_addr_reg <= req_addr;
                end
            end
        end
    end

    // real production addresses (matches internal/fpgaaccel/cnn.go)
    localparam logic [31:0] BLOB_BASE = 32'h0000_0000;
    localparam logic [31:0] BUF_A     = 32'h00A0_0000;
    localparam logic [31:0] BUF_B     = 32'h00B0_0000;
    localparam logic [31:0] BUF_IN    = 32'h00C0_0000;
    localparam logic [31:0] BUF_OUT   = 32'h00D0_0000;

    int errors = 0;

    // descriptor table read directly from the loaded blob image for
    // per-layer out_c/out_h/out_w/dst_sel (so this testbench doesn't need
    // its own hardcoded copy of the network topology)
    function automatic int desc_field(input int layer, input int word_off);
        logic [31:0] addr;
        addr = 32'h40 + layer*64 + word_off*4;
        desc_field = mem[addr>>5][(addr%32)*8 +: 32];
    endfunction

    task automatic check_layer(input int li);
        int fd;
        logic [7:0] gbyte;
        int addr;
        logic [7:0] got;
        int mismatches;
        int kind, out_c, out_h, out_w, dst_sel, cpad;
        logic [31:0] base;
        string fname;

        kind    = desc_field(li, 0);
        out_c   = desc_field(li, 4);
        out_h   = desc_field(li, 5);
        out_w   = desc_field(li, 6);
        dst_sel = desc_field(li, 11);

        if (kind == 2) return; // FC handled separately (raw i32, not NHWC int8)

        case (dst_sel)
            0: base = BUF_A;
            1: base = BUF_B;
            2: base = BUF_IN;
            default: base = BUF_OUT;
        endcase
        cpad = ((out_c + 31) / 32) * 32;

        fname = $sformatf("layer%02d_out.bin", li);
        fd = $fopen(fname, "rb");
        if (fd == 0) begin
            $display("ERROR: cannot open %s", fname);
            errors++;
            return;
        end
        addr = 0;
        mismatches = 0;
        while ($fread(gbyte, fd) == 1) begin
            got = mem[(base + addr) >> 5][((base+addr) % 32)*8 +: 8];
            if (got !== gbyte) begin
                if (mismatches < 5)
                    $display("MISMATCH L%02d byte %0d: got=%0d want=%0d (pix=%0d ch=%0d)",
                              li, addr, $signed(got), $signed(gbyte), addr/cpad, addr%cpad);
                mismatches++;
            end
            addr++;
        end
        $fclose(fd);
        if (mismatches > 0)
            $display("L%02d (out_c=%0d out_h=%0d out_w=%0d): checked %0d bytes, %0d MISMATCHES",
                      li, out_c, out_h, out_w, addr, mismatches);
        else
            $display("L%02d: checked %0d bytes, OK", li, addr);
        errors += mismatches;
    endtask

    task automatic check_fc(input int li);
        int fd;
        logic [7:0] gbyte4 [4];
        int addr;
        logic signed [31:0] got, want;
        int mismatches;
        fd = $fopen("fc_out_i32.bin", "rb");
        if (fd == 0) begin
            $display("ERROR: cannot open fc_out_i32.bin");
            errors++;
            return;
        end
        addr = 0;
        mismatches = 0;
        while ($fread(gbyte4[0], fd) == 1) begin
            void'($fread(gbyte4[1], fd));
            void'($fread(gbyte4[2], fd));
            void'($fread(gbyte4[3], fd));
            want = {gbyte4[3], gbyte4[2], gbyte4[1], gbyte4[0]};
            got  = mem[(BUF_OUT + addr*4) >> 5][((BUF_OUT+addr*4) % 32)*8 +: 32];
            if (got !== want) begin
                if (mismatches < 10)
                    $display("MISMATCH FC ch=%0d: got=%0d want=%0d", addr, got, want);
                mismatches++;
            end
            addr++;
        end
        $fclose(fd);
        $display("FC output: checked %0d channels, %0d mismatches", addr, mismatches);
        errors += mismatches;
    endtask

    initial begin
        int fd;
        logic [7:0] byte_v;
        int addr;
        int n_layers;

        start = 1'b0;
        cfg_blob_base = BLOB_BASE; cfg_bufa = BUF_A; cfg_bufb = BUF_B;
        cfg_bufin = BUF_IN; cfg_bufout = BUF_OUT;

        fd = $fopen("sface_blob.bin", "rb");
        if (fd == 0) begin
            $display("ERROR: cannot open sface_blob.bin");
            $finish;
        end
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BLOB_BASE + addr) >> 5][((BLOB_BASE+addr) % 32)*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("loaded blob: %0d bytes", addr);

        fd = $fopen("input_int8.bin", "rb");
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BUF_IN + addr) >> 5][((BUF_IN+addr) % 32)*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("loaded input: %0d bytes", addr);

        n_layers = mem[(BLOB_BASE+8)>>5][((BLOB_BASE+8)%32)*8 +: 32];
        $display("n_layers = %0d", n_layers);

        @(posedge rst_n);
        repeat (3) @(posedge clk);
        start = 1'b1;
        @(posedge clk);
        start = 1'b0;

        begin
            int timeout_cycles = 0;
            while (!done && timeout_cycles < 30000000) begin
                @(posedge clk);
                timeout_cycles++;
            end
            if (!done) begin
                $display("TIMEOUT (status_layer=%0d)", status_layer);
                $finish;
            end
            $display("done after %0d cycles", timeout_cycles);
        end

        repeat (5) @(posedge clk);

        for (int li = 0; li < n_layers; li++) begin
            if (desc_field(li, 0) == 2) check_fc(li);
            else                        check_layer(li);
        end

        if (errors == 0) $display("FULL SFACE NETWORK TEST PASS");
        else             $display("FULL SFACE NETWORK TEST FAIL: %0d errors", errors);
        $finish;
    end

endmodule

`default_nettype wire
