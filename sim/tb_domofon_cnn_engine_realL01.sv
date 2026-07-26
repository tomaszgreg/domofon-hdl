// tb_domofon_cnn_engine_realL01 -- runs the REAL compiled SFace blob's
// first two layers (L00 PW, L01 DW) through domofon_cnn_engine in
// simulation and compares against the compiler's own golden
// layer00_out.bin/layer01_out.bin, to reproduce (in simulation, with full
// waveform visibility) a mismatch first observed on real hardware at L01
// -- something the trivial-identity-weight synthetic testbench structurally
// cannot exercise (real MAC sums, real per-channel requant scale/shift).
//
// Setup (run once): copy hdl/scripts/sface_compile.py's --golden output
// (input_int8.bin, layer00_out.bin, layer01_out.bin) and the blob
// (sface_blob.bin) into this build dir, with the blob's header n_layers
// field patched to 2 (a Python one-liner, see comment below).

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_engine_realL01;

    localparam int MEM_WORDS = 32'h0100_0000 / 32; // 32MB word-addressable space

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

    // --- profil stanow rdzenia DW (dodane 2026-07-26) ---
    localparam int NST = 11;
    int unsigned dw_cyc [NST];
    string st_name [NST];
    initial begin
        st_name[0]="S_IDLE"; st_name[1]="S_WEIGHTS"; st_name[2]="S_PRIME";
        st_name[3]="S_ROW_LOAD"; st_name[4]="S_ADDR_SETUP"; st_name[5]="S_COL_READ";
        st_name[6]="S_COL_WAIT"; st_name[7]="S_DONE";
        st_name[8]="(nieuzywany)"; st_name[9]="(nieuzywany)"; st_name[10]="(nieuzywany)";
        for (int i=0;i<NST;i++) dw_cyc[i]=0;
    end
    always @(posedge clk) if (rst_n) dw_cyc[int'(dut.u_dw.state)]++;

    logic [255:0] mem [0:MEM_WORDS-1];

    assign req_ready = 1'b1;
    assign mem_wr_idle = 1'b1;

    logic        read_pending;
    logic [31:0] read_addr_reg;

    // plain always (not always_ff): mem is also preloaded via blocking
    // assignment in the initial block below, which always_ff's stricter
    // single-driver check disallows even though it's not a real conflict
    // (preload happens once before rst_n deasserts, before this process
    // ever fires)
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
    localparam logic [31:0] XP_SRC_OFF = 32'h0008_0000;  // matches the engine
    localparam logic [31:0] BUF_OUT   = 32'h00D0_0000;

    int errors = 0;
    int feed_beat_count = 0;

    // probe: log the first few activation beats domofon_cnn_engine feeds to
    // dw_core (dw_a_valid&&dw_a_ready handshake), to check pixel feed order
    // and byte content against expectation.
    logic dumped_rowinfo = 1'b0;
    int addr_setup_count = 0;
    always_ff @(posedge clk) begin
        if (dut.u_dw.state == 4'd4 /*S_ADDR_SETUP*/ && addr_setup_count < 3) begin
            $display("[addr_setup #%0d] need_top_r=%0d cx=%0d cy=%0d",
                      addr_setup_count, dut.u_dw.need_top_r, dut.u_dw.cx, dut.u_dw.cy);
            addr_setup_count++;
        end
    end
    // dump row_oob/rb_idx_row one cycle after S_ADDR_SETUP (registers land)
    always_ff @(posedge clk) begin
        if (dut.u_dw.state == 4'd7 /*S_COMPUTE*/ && !dumped_rowinfo) begin
            $display("rb_idx_row = %p  row_oob = %p  col_x = %p  col_oob = %p",
                      dut.u_dw.rb_idx_row, dut.u_dw.row_oob, dut.u_dw.col_x, dut.u_dw.col_oob);
            $display("row_word[0] = %p", dut.u_dw.row_word[0]);
            $display("row_word[1] = %p", dut.u_dw.row_word[1]);
            $display("row_word[2] = %p", dut.u_dw.row_word[2]);
            // row_word/row_word_oob gained a buffer dimension when the DW
            // read phase was double-buffered; probe the half being consumed
            $display("row_word_oob[0] = %p", dut.u_dw.row_word_oob[dut.u_dw.win_rd][0]);
            $display("row_word_oob[1] = %p", dut.u_dw.row_word_oob[dut.u_dw.win_rd][1]);
            $display("row_word_oob[2] = %p", dut.u_dw.row_word_oob[dut.u_dw.win_rd][2]);
            // channel 4 byte from each cached word (byte ch*8+:8)
            $display("ch4 bytes: row0={%0d,%0d,%0d} row1={%0d,%0d,%0d} row2={%0d,%0d,%0d}",
                      $signed(dut.u_dw.row_word[dut.u_dw.win_rd][0][0][39:32]), $signed(dut.u_dw.row_word[dut.u_dw.win_rd][0][1][39:32]), $signed(dut.u_dw.row_word[dut.u_dw.win_rd][0][2][39:32]),
                      $signed(dut.u_dw.row_word[dut.u_dw.win_rd][1][0][39:32]), $signed(dut.u_dw.row_word[dut.u_dw.win_rd][1][1][39:32]), $signed(dut.u_dw.row_word[dut.u_dw.win_rd][1][2][39:32]),
                      $signed(dut.u_dw.row_word[dut.u_dw.win_rd][2][0][39:32]), $signed(dut.u_dw.row_word[dut.u_dw.win_rd][2][1][39:32]), $signed(dut.u_dw.row_word[dut.u_dw.win_rd][2][2][39:32]));
            dumped_rowinfo <= 1'b1;
        end
    end

    int lane4_probe_count = 0;
    always_ff @(posedge clk) begin
        if (dut.u_dw.g_lane[4].u_lane.acc_valid || dut.u_dw.lane_valid) begin
            if (lane4_probe_count < 30) begin
                $display("[lane4 @%0t] g_cnt=%0d gr_cnt=%0d lane_valid=%0d lane_first=%0d a0=%0d a1=%0d a2=%0d w0=%0d w1=%0d w2=%0d oob=%b | acc_valid=%0d acc=%0d",
                          $time, dut.u_dw.g_cnt, dut.u_dw.gr_cnt, dut.u_dw.lane_valid, dut.u_dw.lane_first,
                          dut.u_dw.lane_a0[4], dut.u_dw.lane_a1[4], dut.u_dw.lane_a2[4],
                          dut.u_dw.lane_w0[4], dut.u_dw.lane_w1[4], dut.u_dw.lane_w2[4], dut.u_dw.lane_oob[4],
                          dut.u_dw.g_lane[4].u_lane.acc_valid, dut.u_dw.g_lane[4].u_lane.acc);
                lane4_probe_count++;
            end
        end
    end

    // debug probes updated for the 4x-parallel drain (rq_par_d/rq_mac_d/
    // rq_oq are now [4] arrays, rq_ov a [3:0] vector -- probe unit 0)
    int drain_count = 0;
    always_ff @(posedge clk) begin
        if (dut.u_dw.rq_issue_d && drain_count < 40) begin
            $display("[rq in  #%0d] mac=%0d bias=%0d m_pos=%0d m_neg=%0d sh_pos=%0d sh_neg=%0d",
                      drain_count, dut.u_dw.rq_mac_d[0],
                      $signed(dut.u_dw.rq_par_d[0][96:65]), dut.u_dw.rq_par_d[0][64:49],
                      $signed(dut.u_dw.rq_par_d[0][48:32]), dut.u_dw.rq_par_d[0][31:26], dut.u_dw.rq_par_d[0][25:20]);
        end
        if (dut.u_dw.rq_ov[0] && drain_count < 40) begin
            $display("[rq out #%0d] lane_d7=%0d out_q=%0d", drain_count, dut.u_dw.lane_d[7], dut.u_dw.rq_oq[0]);
            drain_count++;
        end
    end

    always_ff @(posedge clk) begin
        if (dut.dw_a_valid && dut.dw_a_ready) begin
            if (feed_beat_count < 5) begin
                $display("[feed %0d] rd_addr_used=%0h feed_addr=%0h dw_a_data[31:0]=%08h ch0..3=%0d,%0d,%0d,%0d",
                          feed_beat_count, dut.rd_addr, dut.feed_addr, dut.dw_a_data[31:0],
                          $signed(dut.dw_a_data[7:0]), $signed(dut.dw_a_data[15:8]),
                          $signed(dut.dw_a_data[23:16]), $signed(dut.dw_a_data[31:24]));
            end
            feed_beat_count++;
        end
    end

    initial begin
        int fd;
        int blob_size;
        logic [7:0] byte_v;
        int addr;

        start = 1'b0;
        cfg_blob_base = BLOB_BASE; cfg_bufa = BUF_A; cfg_bufb = BUF_B;
        cfg_bufin = BUF_IN; cfg_bufout = BUF_OUT;

        // load blob (already patched to n_layers=2) at BLOB_BASE
        fd = $fopen("sface_blob_2layer.bin", "rb");
        if (fd == 0) begin
            $display("ERROR: cannot open sface_blob_2layer.bin");
            $finish;
        end
        addr = 0;
        while ($fread(byte_v, fd) == 1) begin
            mem[(BLOB_BASE + addr) >> 5][(((BLOB_BASE+addr) % 32))*8 +: 8] = byte_v;
            addr++;
        end
        $fclose(fd);
        $display("loaded blob: %0d bytes", addr);

        // Input. Two modes, selected by +EXPAND:
        //  - default: preload the 401KB im2col tensor exactly as the CPU
        //    used to build it.
        //  - +EXPAND: preload only the compact 112x112x4 image and set
        //    cfg_bufin[0], making the engine build the im2col tensor
        //    itself. compact_in.bin is derived from input_int8.bin by
        //    taking the centre tap (channels 12..14), which IS the
        //    original pixel -- so a correct expansion must reproduce
        //    input_int8.bin byte for byte, and the layer checks below then
        //    prove the whole path end to end.
        if ($test$plusargs("EXPAND")) begin
            fd = $fopen("compact_in.bin", "rb");
            if (fd == 0) begin
                $display("ERROR: cannot open compact_in.bin");
                $finish;
            end
            addr = 0;
            while ($fread(byte_v, fd) == 1) begin
                mem[(BUF_IN + XP_SRC_OFF + addr) >> 5]
                   [(((BUF_IN + XP_SRC_OFF + addr) % 32))*8 +: 8] = byte_v;
                addr++;
            end
            $fclose(fd);
            cfg_bufin = BUF_IN | 32'd1;    // request the expansion pre-pass
            $display("loaded COMPACT input: %0d bytes (expand mode)", addr);
        end else begin
            fd = $fopen("input_int8.bin", "rb");
            addr = 0;
            while ($fread(byte_v, fd) == 1) begin
                mem[(BUF_IN + addr) >> 5][((BUF_IN+addr) % 32)*8 +: 8] = byte_v;
                addr++;
            end
            $fclose(fd);
            $display("loaded input: %0d bytes", addr);
        end

        @(posedge rst_n);
        repeat (3) @(posedge clk);
        start = 1'b1;
        @(posedge clk);
        start = 1'b0;

        fork
            begin
                int timeout_cycles = 0;
                while (!done && timeout_cycles < 2000000) begin
                    @(posedge clk);
                    timeout_cycles++;
                end
                if (timeout_cycles >= 2000000) begin
                    $display("TIMEOUT (status_layer=%0d)", status_layer);
                    $finish;
                end
                $display("done after %0d cycles", timeout_cycles);
            end
        join

        repeat (5) @(posedge clk);

        $display("dw_core.taps[4] = %p", dut.u_dw.taps[4]);
        $display("dw_core.taps[0] = %p", dut.u_dw.taps[0]);
        $display("dw_core.taps[5] = %p", dut.u_dw.taps[5]);
        begin
            logic [96:0] p4;
            p4 = dut.u_dw.par_mem[4];
            $display("dw_core.par_mem[4] raw = %h", p4);
            // par_unpack packing: {bias[31:0], m_pos[15:0], m_neg(17b), sh_pos[5:0], sh_neg[5:0], 20'd0}
            // concatenation MSB-first -> bias occupies bits[96:65], etc.
            $display("  bias=%0d m_pos=%0d m_neg=%0d sh_pos=%0d sh_neg=%0d",
                      $signed(p4[96:65]), p4[64:49], $signed(p4[48:32]), p4[31:26], p4[25:20]);
        end

        // L00's output within THIS SAME chained run (not just standalone)
        // In expand mode, first prove the engine rebuilt the im2col tensor
        // exactly. Checking this separately from the layer outputs means a
        // failure points straight at the expander rather than at whichever
        // layer happens to consume the damage.
        if ($test$plusargs("EXPAND")) begin
            int xp_bad = 0;
            fd = $fopen("input_int8.bin", "rb");
            addr = 0;
            while ($fread(byte_v, fd) == 1) begin
                if (mem[(BUF_IN + addr) >> 5][((BUF_IN+addr) % 32)*8 +: 8] !== byte_v) begin
                    if (xp_bad < 8)
                        $display("EXPAND MISMATCH byte %0d (pix %0d ch %0d): got=%0d want=%0d",
                                  addr, addr/32, addr%32,
                                  $signed(mem[(BUF_IN+addr) >> 5][((BUF_IN+addr) % 32)*8 +: 8]),
                                  $signed(byte_v));
                    xp_bad++;
                end
                addr++;
            end
            $fclose(fd);
            $display("expanded im2col tensor: checked %0d bytes, %0d mismatches", addr, xp_bad);
            errors += xp_bad;
        end

        check_region("layer00_out.bin", BUF_A, 112, 112, 32);
        // compare L01 output (DW, 32ch, 112x112, dst=bufB per real descriptor)
        check_region("layer01_out.bin", BUF_B, 112, 112, 32);

        if (errors == 0) $display("REAL-L01 REPRO TEST PASS");
        else             $display("REAL-L01 REPRO TEST FAIL: %0d errors", errors);
        begin
            automatic int unsigned tot = 0;
            for (int i = 1; i < NST; i++) tot += dw_cyc[i];
            $display("=== DW STATE PROFILE (bez S_IDLE), razem %0d cykli ===", tot);
            for (int i = 1; i < NST; i++)
                if (dw_cyc[i] > 0)
                    $display("  %-16s %8d  %5.1f%%", st_name[i], dw_cyc[i], 100.0*dw_cyc[i]/tot);
        end
        $finish;
    end

    task automatic check_region(input string golden_file, input logic [31:0] base,
                                 input int h, input int w, input int cpad);
        int fd;
        logic [7:0] gbyte;
        int addr;
        logic [7:0] got;
        int mismatches;
        addr = 0;
        mismatches = 0;
        fd = $fopen(golden_file, "rb");
        if (fd == 0) begin
            $display("ERROR: cannot open %s", golden_file);
            errors++;
            return;
        end
        while ($fread(gbyte, fd) == 1) begin
            got = mem[(base + addr) >> 5][((base+addr) % 32)*8 +: 8];
            if (got !== gbyte) begin
                if (mismatches < 20)
                    $display("MISMATCH byte %0d: got=%0d want=%0d (pix=%0d ch=%0d)",
                              addr, $signed(got), $signed(gbyte), addr/cpad, addr%cpad);
                mismatches++;
            end
            addr++;
        end
        $fclose(fd);
        $display("%s: checked %0d bytes, %0d mismatches", golden_file, addr, mismatches);
        errors += mismatches;
    endtask

endmodule

`default_nettype wire
