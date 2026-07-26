// tb_domofon_cnn_engine_synthetic -- bit-exact test for domofon_cnn_engine's
// sequencer/addressing logic against a small, hand-constructed blob (see
// scripts/gen_synthetic_cnn_blob.py), targeting specifically the parts
// changed this session that never had a dedicated testbench: dw_byteoff_r's
// running-counter tile-boundary reset, the counter narrowing (dw_npix,
// feed_pix, blk/n_blocks), and dv_icp's split multiply
// (S_DERIVE1B/S_DERIVE1C). CDC correctness (domofon_cnn_mem_cdc) is a
// separate, already-verified concern (tb_domofon_cnn_mem_cdc.sv) -- this
// testbench drives the engine directly on one clock, no CDC involved.
//
// Every layer in the generated blob uses a "selector" weight (exactly one
// nonzero weight = 1 per output) and identity requant params, so the
// expected output is a direct index into the input (see the generator's
// header comment) -- golden.txt is read at runtime rather than
// reimplementing the same arithmetic here, so there's only one place the
// expected values come from.
//
// Run (from hdl/): first `python3 scripts/gen_synthetic_cnn_blob.py <dir>`,
// then point GOLDEN_DIR/MEM_IMAGE at that directory when compiling (see
// build/questa_cnn_engine_synthetic/compile.do).

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_engine_synthetic;

    localparam int MEM_WORDS = 'h50000 / 32;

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

    // ------------------------------------------------------------------
    // behavioral memory: preloaded from mem_image.hex (generator output),
    // always-ready, fixed 2-cycle read latency, writes apply instantly
    // (mem_wr_idle tied high -- write-completion timing is
    // domofon_cnn_mem_cdc's concern, already covered by its own tb)
    // ------------------------------------------------------------------
    logic [255:0] mem [0:MEM_WORDS-1];
    initial $readmemh("mem_image.hex", mem);

    assign req_ready = 1'b1;
    assign mem_wr_idle = 1'b1;

    logic        read_pending;
    logic [31:0] read_addr_reg;

    always_ff @(posedge clk or negedge rst_n) begin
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

    // ------------------------------------------------------------------
    // region/selector table -- must match gen_synthetic_cnn_blob.py exactly.
    // ONE start pulse runs the WHOLE blob (all its n_layers descriptors);
    // cfg_bufa/cfg_bufb/cfg_bufin/cfg_bufout are fixed for that entire run,
    // so each group below is its own independent start/done cycle.
    // ------------------------------------------------------------------
    localparam logic [31:0] GROUP_A_BLOB = 32'h0000_0000;
    localparam logic [31:0] GROUP_B_BLOB = 32'h0000_2000;
    localparam logic [31:0] GROUP_C_BLOB = 32'h0000_4000;

    localparam logic [31:0] IN_R0 = 32'h0001_0000;
    localparam logic [31:0] IN_R1 = 32'h0001_1000;
    localparam logic [31:0] A_R0  = 32'h0002_0000;
    localparam logic [31:0] A_R1  = 32'h0003_0000;
    localparam logic [31:0] A_R2  = 32'h0002_1000;
    localparam logic [31:0] B_R0  = 32'h0003_1000;
    localparam logic [31:0] OUT_R = 32'h0004_0000;

    int errors = 0;
    int timeout_cycles;

    // debug: weight-beat accounting for the streamed w ports (a pulse
    // arriving while w_ready is low is a DROPPED beat -- the streaming
    // FSM's contract is that this must never happen)
    int pw_w_acc = 0, pw_w_drop = 0, dw_w_acc = 0, dw_w_drop = 0;
    always_ff @(posedge clk) begin
        if (dut.pw_w_valid &&  dut.pw_w_ready) pw_w_acc++;
        if (dut.pw_w_valid && !dut.pw_w_ready) begin
            pw_w_drop++;
            $display("[%0t] PW WEIGHT BEAT DROPPED (acc so far=%0d)", $time, pw_w_acc);
        end
        if (dut.dw_w_valid &&  dut.dw_w_ready) dw_w_acc++;
        if (dut.dw_w_valid && !dut.dw_w_ready) begin
            dw_w_drop++;
            $display("[%0t] DW WEIGHT BEAT DROPPED (acc so far=%0d)", $time, dw_w_acc);
        end
    end

    task automatic run_group(input string name, input logic [31:0] blob_v,
                              input logic [31:0] bufin_v, input logic [31:0] bufa_v,
                              input logic [31:0] bufb_v, input logic [31:0] bufout_v);
        cfg_blob_base = blob_v;
        cfg_bufin  = bufin_v;
        cfg_bufa   = bufa_v;
        cfg_bufb   = bufb_v;
        cfg_bufout = bufout_v;
        @(posedge clk);
        start = 1'b1;
        @(posedge clk);
        start = 1'b0;
        timeout_cycles = 0;
        while (!done && timeout_cycles < 200000) begin
            @(posedge clk);
            timeout_cycles++;
        end
        if (timeout_cycles >= 200000) begin
            $display("TIMEOUT waiting for %s done (layer status=%0d)", name, status_layer);
            $display("  DBG eng: state=%0d str_active=%b iss=%0d resp=%0d len=%0d rd_req=%b inflight=%b req_valid=%b",
                      dut.state, dut.str_active, dut.str_issue_cnt, dut.str_resp_cnt,
                      dut.str_len_r, dut.rd_req, dut.rd_inflight, dut.req_valid);
            $display("  DBG blk: blk=%0d n_blocks=%0d np=%0d act_pix=%0d act_tile=%0d in_tiles=%0d of_wr=%0d of_rd=%0d",
                      dut.blk, dut.n_blocks, dut.np, dut.act_pix, dut.act_tile,
                      dut.in_tiles, dut.of_wr, dut.of_rd);
            $display("  DBG pw : state=%0d w_ready=%b busy=%b", dut.u_pw.state, dut.pw_w_ready, dut.pw_busy);
            errors++;
        end else begin
            $display("%s done after %0d cycles", name, timeout_cycles);
        end
        // done is a 1-cycle pulse; let busy fully clear before the next group
        while (busy) @(posedge clk);
        repeat (3) @(posedge clk);
    endtask

    // ------------------------------------------------------------------
    // golden.txt reader: "REGION addr_hex y x ch value" per line
    // ------------------------------------------------------------------
    task automatic check_region(input string label, input logic [31:0] base,
                                 input int h, input int w, input int cpad);
        int fd;
        string region;
        int addr_hex_dummy;
        int y, x, ch, val;
        logic [31:0] pix_base;
        logic signed [7:0] got;
        int checked;
        fd = $fopen("golden.txt", "r");
        if (fd == 0) begin
            $display("ERROR: cannot open golden.txt");
            errors++;
            return;
        end
        checked = 0;
        while (!$feof(fd)) begin
            if ($fscanf(fd, "%s %h %d %d %d %d\n", region, addr_hex_dummy, y, x, ch, val) == 6) begin
                if (region == label) begin
                    pix_base = base + (y * w + x) * cpad;
                    got = $signed(mem[(pix_base + ch) >> 5][((pix_base+ch) % 32)*8 +: 8]);
                    if (got !== val[7:0]) begin
                        $display("MISMATCH %s y=%0d x=%0d ch=%0d: got=%0d want=%0d (addr=%08x)",
                                  label, y, x, ch, got, val, pix_base + ch);
                        errors++;
                    end
                    checked++;
                end
            end
        end
        $fclose(fd);
        $display("%s: checked %0d values", label, checked);
    endtask

    task automatic check_fc_output();
        int fd;
        string region;
        int addr_hex_dummy;
        int y, x, ch, val;
        logic [31:0] addr;
        logic signed [31:0] got;
        int checked;
        fd = $fopen("golden.txt", "r");
        checked = 0;
        while (!$feof(fd)) begin
            if ($fscanf(fd, "%s %h %d %d %d %d\n", region, addr_hex_dummy, y, x, ch, val) == 6) begin
                if (region == "L4") begin
                    addr = OUT_R + ch * 4;
                    got = mem[addr >> 5][(addr % 32)*8 +: 32];
                    if (got !== val) begin
                        $display("MISMATCH L4 ch=%0d: got=%0d want=%0d (addr=%08x)", ch, got, val, addr);
                        errors++;
                    end
                    checked++;
                end
            end
        end
        $fclose(fd);
        $display("L4: checked %0d values", checked);
    endtask

    initial begin
        start = 1'b0;
        cfg_blob_base = '0; cfg_bufa = '0; cfg_bufb = '0; cfg_bufin = '0; cfg_bufout = '0;
        @(posedge rst_n);
        repeat (3) @(posedge clk);

        // Group A: L0 then L1, one continuous run -- both DW in_c=8
        // (single-tile), back to back, testing dw_tile_tog's toggle edge
        // case (two single-tile DW layers in a row, both cur_tile==0).
        run_group("GROUP_A(L0+L1)", GROUP_A_BLOB, IN_R0, A_R0, A_R1, 32'h0);
        // Group B: L2 alone -- DW in_c=40 (multi-tile), exercises
        // dw_byteoff_r's tile-boundary reset mid-layer.
        run_group("GROUP_B(L2)", GROUP_B_BLOB, IN_R1, A_R2, 32'h0, 32'h0);
        // Group C: L3 then L4, one continuous run -- PW in_c=40/out_c=64
        // (multi-tile, multi-block) followed by FC reading L3's real
        // output, exercising dv_icp's split multiply.
        run_group("GROUP_C(L3+L4)", GROUP_C_BLOB, IN_R1, 32'h0, B_R0, OUT_R);

        check_region("L0", A_R0, 4, 4, 32);
        check_region("L1", A_R1, 4, 4, 32);
        check_region("L2", A_R2, 4, 4, 64);
        check_region("L3", B_R0, 4, 4, 64);
        check_fc_output();

        if (errors == 0) $display("SYNTHETIC ENGINE TEST PASS");
        else             $display("SYNTHETIC ENGINE TEST FAIL: %0d errors", errors);
        $finish;
    end

endmodule

`default_nettype wire
