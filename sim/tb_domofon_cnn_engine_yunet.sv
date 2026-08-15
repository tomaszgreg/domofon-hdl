// tb_domofon_cnn_engine_yunet -- runs the compiled YuNet blob (format v2)
// through domofon_cnn_engine and checks every layer against
// yunet_compile.py's goldens.
//
// This is the gate for the three new primitives (maxpool 2x2/2, resize
// nearest 2x, element-wise add) and for descriptor byte offsets: SFace
// exercises none of them, so realL01/realsface_full passing says nothing
// about whether they work.
//
// Layers are checked AS THEY ARE PRODUCED, from a monitor on status_layer,
// not after the run.
//
// This header used to say the allocator gives every tensor its own offset so
// nothing is overwritten and everything stays comparable at the end. That was
// FALSE and it cost days. Decode the blob's own descriptors: 57 of the 60
// later layers overlap layer 0's region, and L2 writes the same offset with
// the same size, obliterating it. Checking after the run compared one layer's
// golden against a patchwork of everyone else's output and reported 43 of 61
// "failing" -- on an engine that was never implicated. Three engine revisions
// gave byte-identical error counts, which should have been the tell: the
// corruption is deterministic, so it cannot be the thing that varied.
//
// status_layer advances only after the sequencer has drained the finished
// layer's writes, so the cycle it changes is exactly when that layer is
// readable and before anyone has overwritten it.
//
// Setup (run once):
//   scripts/yunet_compile.py --model face_detection_yunet_2023mar.onnx \
//       --out build/yunet/yunet_blob.bin --golden build/yunet \
//       --h 384 --w 640 --calib build/yunet/calib/*.png
// then run from build/yunet so the .bin files resolve.
//
// Default: COMPACT input (compact_yunet.bin) at XP_SRC_OFF with cfg_bufin's low
// bit set, so the engine's own expander builds the patches -- what production
// does. +IM2COL feeds the pre-expanded tensor with the expander off instead.
//
// The two are equivalent and that is checked, not assumed: compact_yunet.bin
// expanded by yunet_compile.py's own formula reproduces input_im2col.bin byte
// for byte. The input form was never why this bench failed.
//
// Do NOT regenerate the goldens to make this pass. They come from
// yunet_compile.py's numpy reference, independent of the engine, which is the
// only reason this bench can catch an engine bug at all.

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

  
  // ---- instrumentacja: gdzie naprawde stoi silnik -------------------------
  // Cel: rozstrzygnac PRZED buildem, czy drenaz requantyzacji jest jeszcze
  // sufitem po prefetchu 32. Model kosztu przewidzial czas na plytce z 5%
  // bledem dwukrotnie, wiec cykle stad x 5,24 ns to wiarygodna prognoza.
  longint unsigned c_total, c_dw_drain, c_dw_block, c_pw_drain;
  longint unsigned c_rd_single, c_rd_burst, c_rd_hit, c_wr;
  longint unsigned c_pw_busy, c_pw_work, c_dw_busy, c_idle;
  // Histogram stanow w taktach, w ktorych NIC nie liczy -- 19,9% calosci,
  // ~10,4 ms z 52,3. To najwiekszy pojedynczy bucket i nie wiadomo, co w nim
  // jest, dopoki sie go nie rozbije.
  longint unsigned c_idle_st [64];
  // Odczyty wg celu: wagi (blob) czy aktywacje (bufA/bufB). Rozstrzyga, czy
  // wyprzedzajace ladowanie wag ma w co uderzyc.
  longint unsigned c_rd_blob, c_rd_act, c_rd_other, c_replay;
  // DW: ile cykli na kafel-piksel i z czego sie sklada. Dokumentacja mowi
  // 6 taktow liczenia i 8 drenazu, wiec sufitem ma byc drenaz -- ale to
  // twierdzenie sprzed prefetcha i nigdy nie bylo policzone.
  longint unsigned c_dw_tiles, c_dw_drain_only, c_dw_comp_only, c_dw_both;
  always @(posedge clk) if (rst_n) begin
    c_total++;
    if (dut.u_dw.drain_busy) c_dw_drain++;
    // Wykorzystanie tablicy PW: ile taktow, w ktorych PW jest zajety, faktycznie
    // karmi pasy MAC. To jest ta liczba, ktora ma byc 10,7% -- i jesli jest,
    // to tu leza kilkanascie ms, a nie dwa.
    if (dut.u_pw.busy)     c_pw_busy++;
    if (dut.u_pw.s1_valid) c_pw_work++;
    if (dut.u_dw.busy)     c_dw_busy++;
    if (dut.u_dw.pixel_acc_done) c_dw_tiles++;
    if (dut.u_dw.busy) begin
      if (dut.u_dw.drain_busy && dut.u_dw.lane_acc_final[0])      c_dw_both++;
      else if (dut.u_dw.drain_busy)                               c_dw_drain_only++;
      else                                                        c_dw_comp_only++;
    end
    if (!dut.u_pw.busy && !dut.u_dw.busy) begin
      c_idle++;
      c_idle_st[dut.state]++;
    end
    if (dut.state == dut.P_W_REPLAY) c_replay++;
    if (dut.req_valid && dut.req_ready && !dut.req_write) begin
      if (dut.req_addr >= dut.cfg_blob_base &&
          dut.req_addr <  dut.cfg_blob_base + 32'd4194304)      c_rd_blob++;
      else if ((dut.req_addr >= dut.cfg_bufa && dut.req_addr < dut.cfg_bufa + 32'd8388608) ||
               (dut.req_addr >= dut.cfg_bufb && dut.req_addr < dut.cfg_bufb + 32'd8388608))
                                                                c_rd_act++;
      else                                                      c_rd_other++;
    end
    // dokladnie warunek z linii 662 dw_core: potok stoi PRZEZ drenaz
    if (dut.u_dw.drain_busy && (dut.u_dw.acc_rd_buf == dut.u_dw.acc_wr_buf))
      c_dw_block++;
    // ruch na porcie pamieci, rozdzielony wg tego, co go generuje
    if (dut.req_valid && dut.req_ready) begin
      if (dut.req_write) c_wr++;
      else if (dut.str_active) c_rd_burst++;
      else c_rd_single++;
    end
  end
  final begin
    $display("INSTR total=%0d", c_total);
    $display("INSTR dw_drain=%0d (%0.1f%%)", c_dw_drain, 100.0*c_dw_drain/c_total);
    $display("INSTR dw_block=%0d (%0.1f%%)", c_dw_block, 100.0*c_dw_block/c_total);
    $display("INSTR rd_burst=%0d rd_single=%0d wr=%0d", c_rd_burst, c_rd_single, c_wr);
    $display("INSTR pw_busy=%0d (%0.1f%%)  pw_work=%0d (%0.1f%% calosci)",
             c_pw_busy, 100.0*c_pw_busy/c_total, c_pw_work, 100.0*c_pw_work/c_total);
    if (c_pw_busy > 0)
      $display("INSTR WYKORZYSTANIE TABLICY PW: %0.1f%% (work/busy)",
               100.0*c_pw_work/c_pw_busy);
    $display("INSTR dw_busy=%0d (%0.1f%%)  oba bezczynne=%0d (%0.1f%%)",
             c_dw_busy, 100.0*c_dw_busy/c_total, c_idle, 100.0*c_idle/c_total);
    if (c_rd_single + c_rd_burst > 0)
      $display("INSTR odczyty: blob=%0d (%0.1f%%)  aktywacje=%0d (%0.1f%%)  inne=%0d",
             c_rd_blob, 100.0*c_rd_blob/(c_rd_blob+c_rd_act+c_rd_other),
             c_rd_act,  100.0*c_rd_act /(c_rd_blob+c_rd_act+c_rd_other), c_rd_other);
    $display("INSTR P_W_REPLAY (wagi z cache): %0d taktow (%0.1f%%)",
             c_replay, 100.0*c_replay/c_total);
    if (c_dw_tiles > 0) begin
      $display("INSTR DW: kafli=%0d  cykli/kafel=%0.1f", c_dw_tiles,
               1.0*c_dw_busy/c_dw_tiles);
      $display("INSTR DW: sam drenaz=%0d (%0.1f%% DW)  samo liczenie=%0d (%0.1f%%)  oba=%0d (%0.1f%%)",
               c_dw_drain_only, 100.0*c_dw_drain_only/c_dw_busy,
               c_dw_comp_only,  100.0*c_dw_comp_only/c_dw_busy,
               c_dw_both,       100.0*c_dw_both/c_dw_busy);
    end
    $display("INSTR --- rozklad taktow BEZCZYNNYCH po stanie ---");
    for (int st = 0; st < 64; st++)
      if (c_idle_st[st] * 200 > c_idle)   // pokaz stany >0,5% bezczynnosci
        $display("INSTR   stan %0d: %0d (%0.1f%% bezczynnosci, %0.1f%% calosci)",
                 st, c_idle_st[st], 100.0*c_idle_st[st]/c_idle,
                 100.0*c_idle_st[st]/c_total);
    $display("INSTR udzial odczytow pojedynczych: %0.1f%%",
               100.0*c_rd_single/(c_rd_single + c_rd_burst));
  end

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
    // Must equal XP_SRC_OFF in domofon_cnn_engine.sv.
    localparam logic [31:0] XP_SRC_OFF_TB = 32'h0020_0000;

    logic [255:0] mem [0:MEM_WORDS-1];

    assign req_ready = 1'b1;
    assign mem_wr_idle = 1'b1;

    // Read latency, +RDLAT=n (default 2 = the original single-outstanding
    // model, bit-for-bit). Above 2 the model becomes a PIPELINE: a read
    // issued at T answers at T+n, and n reads can be in flight, which is
    // what LPDDR4B behind the AXI port actually looks like. The original
    // model could not see latency being hidden at all -- the maxpool rework
    // measured 2.5% here against 82.7% on the board -- so anything that
    // overlaps requests with work is invisible to it at RDLAT=2.
    // Responses stay strictly in order, which the engine's stream contract
    // (str_issue_cnt/str_resp_cnt) already assumes.
    localparam int MaxLat = 64;
    int          rd_lat;
    initial begin
        rd_lat = 2;
        void'($value$plusargs("RDLAT=%d", rd_lat));
        if (rd_lat < 2 || rd_lat > MaxLat)
            $fatal(1, "RDLAT musi byc w 2..%0d", MaxLat);
    end

    logic         rp_v [MaxLat];
    logic [255:0] rp_d [MaxLat];

    // Exact DDR traffic. The analytic count from the blob has to guess at
    // weight-cache hits and parameter reads; this counts what the port
    // actually sees. Every accepted request moves one 32-byte word.
    int unsigned n_rd, n_wr;
    always @(posedge clk) if (rst_n && req_valid && req_ready) begin
        if (req_write) n_wr++; else n_rd++;
    end

    // Per-layer traffic and structural cycles, attributed by status_layer.
    // The point is a regression the board can actually falsify: 61 layers
    // with different read/write mixes against 61 measured times, instead of
    // one free parameter fitted to one number.
    // Also counts direction TURNAROUNDS -- a read accepted after a write or
    // vice versa -- which is the quantity the DRAM-turnaround hypothesis
    // says should carry the cost.
    int unsigned l_rd [64], l_wr [64], l_cyc [64], l_turn [64];
    logic        last_was_write;
    logic        had_req;
    always @(posedge clk) if (rst_n && busy) begin
        l_cyc[status_layer]++;
        if (req_valid && req_ready) begin
            if (req_write) l_wr[status_layer]++; else l_rd[status_layer]++;
            if (had_req && (req_write != last_was_write))
                l_turn[status_layer]++;
            last_was_write <= req_write;
            had_req        <= 1'b1;
        end
    end

    task automatic dump_layer_traffic();
        // kind dopisany, bo bez niego nie da sie wytlumaczyc, dlaczego warstwy
        // 1 i 2 maja identyczny ruch (61k/61k) i 3840 wobec 382 zwrotow.
        $display("\nna warstwe: nr kind cykle odczyty zapisy zwroty");
        for (int i = 0; i < 64; i++)
            if (l_cyc[i] > 0)
                $display("WARSTWA %0d %0d %0d %0d %0d %0d",
                         i, desc_field(i, 0), l_cyc[i], l_rd[i], l_wr[i], l_turn[i]);
    endtask
    task automatic dump_traffic();
        $display("\nruch DDR: odczyty %0d slow (%0d B), zapisy %0d slow (%0d B), razem %0d B",
                 n_rd, n_rd*32, n_wr, n_wr*32, (n_rd+n_wr)*32);
    endtask

    always @(posedge clk) begin
        if (!rst_n) begin
            resp_valid   <= 1'b0;
            for (int i = 0; i < MaxLat; i++) rp_v[i] <= 1'b0;
        end else begin
            for (int i = MaxLat - 1; i > 0; i--) begin
                rp_v[i] <= rp_v[i-1];
                rp_d[i] <= rp_d[i-1];
            end
            rp_v[0]    <= 1'b0;
            resp_valid <= rp_v[rd_lat-2];
            resp_data  <= rp_d[rd_lat-2];
            if (req_valid && req_ready) begin
                if (req_write) begin
                    for (int b = 0; b < 32; b++)
                        if (req_wstrb[b])
                            mem[req_addr >> 5][b*8 +: 8] <= req_wdata[b*8 +: 8];
                end else begin
                    rp_d[0] <= mem[req_addr >> 5];
                    rp_v[0] <= 1'b1;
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

    // dump_layer writes what the engine actually left in memory for one layer,
    // so the disagreement can be taken apart offline instead of through
    // whatever histogram happened to be compiled in. A $display loop cannot
    // answer "is this shifted, transposed, or arithmetically wrong"; numpy can.
    task automatic dump_layer(input int li, input string outname);
        int fd, addr, len, out_c, out_h, out_w, dst_sel, dst_off, cpad;
        logic [31:0] base;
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
        len  = out_h * out_w * cpad;
        fd = $fopen(outname, "wb");
        if (fd == 0) begin
            $display("UWAGA: nie moge zapisac %s", outname);
            return;
        end
        for (addr = 0; addr < len; addr++)
            $fwrite(fd, "%c", mem[(base + addr) >> 5][((base+addr) % 32)*8 +: 8]);
        $fclose(fd);
        $display("zrzut L%0d -> %s (%0d bajtow, base=%08x)", li, outname, len, base);
    endtask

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
            // Channels out_c..cpad-1 are padding and are NOT compared. This is
            // the contract, not a concession: the compiler zeroes the weights
            // for padding INPUT channels (Wp = np.zeros(...) in emit_blob), so
            // whatever sits there is multiplied by zero downstream, and the
            // host's readHead skips the padding on the head tensors. The
            // engine writes only oc_tiles*16 channels and leaves the rest as
            // the previous tensor left them; the numpy reference happens to
            // fill them with zeros. Requiring the engine to match that costs
            // real work to satisfy a value nothing reads.
            //
            // Verified before relaxing it: with this skip the 12 "failing"
            // head layers (out_c 1, 4, 10) had ZERO errors in channels 0-15
            // and errors only in 16-31.
            if ((addr % cpad) >= out_c) begin
                addr++;
                continue;
            end
            if (got !== gbyte) begin
                if (mismatches < 8)
                    $display("MISMATCH L%02d(kind=%0d) bajt %0d: got=%0d want=%0d (pix=%0d ch=%0d)",
                              li, kind, addr, $signed(got), $signed(gbyte), addr/cpad, addr%cpad);
                mismatches++;
                if ((addr % cpad) < 32) ch_bad[addr % cpad]++;
            end
            addr++;
        end
        // Where the mismatches sit, not just how many. A fault that is
        // arithmetic looks like a scatter; one that is addressing or geometry
        // puts whole rows or a periodic stripe out, and the two want completely
        // different investigations. Layer 0 only -- it is the one whose input
        // is now proven byte-perfect, so it is where the answer is cleanest.
        if (mismatches > 0 && li == 0) begin
            int row_bad [16];
            int rows, per_row;
            rows = out_h; per_row = out_w * cpad;
            for (int r = 0; r < 16; r++) row_bad[r] = 0;
            fd = $fopen(fname, "rb");
            addr = 0;
            while ($fread(gbyte, fd) == 1) begin
                got = mem[(base + addr) >> 5][((base+addr) % 32)*8 +: 8];
                if (got !== gbyte) row_bad[(addr/per_row)*16/rows]++;
                addr++;
            end
            $fclose(fd);
            $write("  L00 zle bajty w 16 pasmach wierszy (gora->dol):");
            for (int r = 0; r < 16; r++) $write(" %0d", row_bad[r]);
            $display("");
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

    // Cycles per FSM state, so "where does the block's time go" is answered by
    // counting rather than by reading the state machine and guessing. The
    // memory model here serves a read in one cycle, so this shows the FSM's
    // STRUCTURAL cost -- compute, drain, handshake -- with memory latency
    // removed. Subtracting it from the hardware total is what isolates the
    // memory share.
    int unsigned st_cyc [64];
    always @(posedge clk) if (rst_n && busy) st_cyc[dut.state]++;

    // The same histogram one level down, for each core's OWN state machine.
    // The engine-level view says only "waiting for the core"; these say what
    // the core was doing while it waited. Counted only while the core is out
    // of S_IDLE, so an idle core does not swamp its own histogram.
    int unsigned pw_cyc [8];
    int unsigned dw_cyc [16];
    always @(posedge clk) if (rst_n && dut.u_pw.state != 0) pw_cyc[dut.u_pw.state]++;
    always @(posedge clk) if (rst_n && dut.u_dw.state != 0) dw_cyc[dut.u_dw.state]++;

    task automatic dump_cores();
        string pn [8];
        string dn [16];
        int unsigned tot;
        pn[1]="S_RUN"; pn[2]="S_FLUSH"; pn[3]="S_DRAIN"; pn[4]="S_WAIT"; pn[5]="S_DONE";
        dn[1]="S_WEIGHTS"; dn[2]="S_PRIME"; dn[3]="S_ROW_LOAD";
        dn[4]="S_ADDR_SETUP"; dn[5]="S_COL_READ"; dn[6]="S_COL_WAIT"; dn[7]="S_DONE";
        tot = 0;
        for (int i = 0; i < 8; i++) tot += pw_cyc[i];
        $display("\nrdzen PW wg stanu (razem %0d):", tot);
        for (int i = 1; i < 8; i++)
            if (pw_cyc[i] > 0)
                $display("  %-14s %9d  %5.1f%%", pn[i], pw_cyc[i], 100.0*pw_cyc[i]/tot);
        tot = 0;
        for (int i = 0; i < 16; i++) tot += dw_cyc[i];
        $display("\nrdzen DW wg stanu (razem %0d):", tot);
        for (int i = 1; i < 16; i++)
            if (dw_cyc[i] > 0)
                $display("  %-14s %9d  %5.1f%%", dn[i], dw_cyc[i], 100.0*dw_cyc[i]/tot);
    endtask

    task automatic dump_states();
        string nm [64];
        int unsigned tot;
        nm[18]="P_BLK"; nm[19]="P_ACT_STR"; nm[20]="P_ACT_FEED"; nm[21]="P_GO";
        nm[22]="P_W_STR"; nm[23]="P_W_FEED"; nm[24]="P_WAIT";
        nm[25]="D_TILE"; nm[26]="D_PAR_RD"; nm[27]="D_PAR_W"; nm[28]="D_GO";
        nm[29]="D_W_STR"; nm[30]="D_W_FEED"; nm[31]="D_FEED_RD";
        nm[32]="D_FEED_PUSH"; nm[33]="D_WAIT"; nm[34]="D_FEED_STR";
        nm[35]="D_FEED_FILL"; nm[36]="D_FEED_DRAIN"; nm[50]="P_W_REPLAY";
        tot = 0;
        for (int i = 0; i < 64; i++) tot += st_cyc[i];
        $display("\ncykle wg stanu (razem %0d):", tot);
        for (int i = 0; i < 64; i++)
            if (st_cyc[i] > tot/200)
                $display("  stan %0d %-14s %9d  %5.1f%%", i,
                         (nm[i] == "") ? "" : nm[i], st_cyc[i],
                         100.0*st_cyc[i]/tot);
    endtask

    // The engine's own xp_done, so the expansion can be judged on its own.
    // +define+NO_XP_DONE for engine revisions predating the parameterised
    // expander -- those have no such signal, and bisecting across that point
    // otherwise fails at elaboration rather than telling you anything.
`ifdef NO_XP_DONE
    wire dut_xp_done = 1'b0;
`else
    wire dut_xp_done = dut.xp_done;
`endif
    bit  use_compact;

    // check_expansion compares what the fabric expander wrote at BUF_IN against
    // input_im2col.bin, which scripts/yunet_compile.py produced from the same
    // image. Verified separately in Python: compact_yunet.bin expands to that
    // file byte for byte, so the two input forms are provably equivalent and a
    // disagreement here is the expander, not the data.
    task automatic check_expansion();
        int fd, addr, bad;
        logic [7:0] gbyte, got;
        fd = $fopen("input_im2col.bin", "rb");
        if (fd == 0) begin
            $display("UWAGA: brak input_im2col.bin, pomijam kontrole ekspansji");
            return;
        end
        addr = 0; bad = 0;
        while ($fread(gbyte, fd) == 1) begin
            got = mem[(BUF_IN + addr) >> 5][((BUF_IN+addr) % 32)*8 +: 8];
            if (got !== gbyte) begin
                if (bad < 6)
                    $display("EKSPANSJA bajt %0d: got=%0d want=%0d",
                             addr, $signed(got), $signed(gbyte));
                bad++;
            end
            addr++;
        end
        $fclose(fd);
        if (bad == 0) $display("EKSPANSJA OK: %0d bajtow zgodnych", addr);
        else          $display("EKSPANSJA ZLE: %0d z %0d bajtow", bad, addr);
    endtask

    // How many layers the blob declares; published by the loader below so the
    // monitor does not check descriptors that were never read.
    int n_layers_seen = 0;

    // Check each layer AS IT IS PRODUCED, not after the run.
    //
    // The header used to claim the allocator gives every tensor its own offset
    // so nothing is overwritten. That is false: decoding the blob's own
    // descriptors, 57 of the 60 later layers overlap layer 0's region, and L2
    // writes the same offset with the same size, obliterating it. Checking
    // after the run therefore compared one layer's golden against a patchwork
    // of everyone else's output, and reported 43 of 61 "failing" on an engine
    // that was not implicated at all. Three engine revisions produced
    // byte-identical error counts because the corruption is deterministic.
    //
    // status_layer advances only once the engine has drained the previous
    // layer's writes (of_empty && mem_wr_idle gate the sequencer), so the
    // moment it changes is exactly when the finished layer is readable.
    initial begin
        logic [5:0] prev_layer;
        @(posedge rst_n);
        prev_layer = status_layer;
        forever begin
            @(posedge clk);
            if (status_layer !== prev_layer) begin
                if (32'(prev_layer) < 32'(n_layers_seen) && n_layers_seen != 0)
                    check_layer(32'(prev_layer));
                prev_layer = status_layer;
            end
        end
    end

    initial begin
        int fd, addr, n_layers;
        logic [7:0] byte_v;

        start = 1'b0;
        cfg_blob_base = BLOB_BASE;
        cfg_bufa = BUF_A; cfg_bufb = BUF_B;
        // +IM2COL feeds the pre-expanded tensor with the expander off, which is
        // how this bench ran before the expander was parameterised. Kept as a
        // switch rather than an edit so one compiled binary can bisect both
        // ways -- the two inputs are provably equivalent (compact_yunet.bin
        // expands to input_im2col.bin byte for byte, checked in Python), so any
        // difference between the modes is the expander and nothing else.
        use_compact = !$test$plusargs("IM2COL");
        // bit 0: expand from the compact image at XP_SRC_OFF, as production does
        cfg_bufin = use_compact ? (BUF_IN | 32'd1) : BUF_IN;
        cfg_bufout = BUF_OUT;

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

        // XP_SRC_OFF in domofon_cnn_engine.sv, and CNNCompactOff on the host
        // side. The expander writes its output at BUF_IN and reads its source
        // from BUF_IN+2MB, so the two do not overlap -- 1.97MB expanded against
        // a source that starts at 2MB.
        if (use_compact) begin
            fd = $fopen("compact_yunet.bin", "rb");
            if (fd == 0) begin $display("ERROR: brak compact_yunet.bin"); $finish; end
            addr = 0;
            while ($fread(byte_v, fd) == 1) begin
                mem[(BUF_IN + XP_SRC_OFF_TB + addr) >> 5]
                   [((BUF_IN + XP_SRC_OFF_TB + addr) % 32)*8 +: 8] = byte_v;
                addr++;
            end
            $fclose(fd);
            $display("wejscie compact: %0d bajtow (ekspansja w silniku)", addr);
        end else begin
            fd = $fopen("input_im2col.bin", "rb");
            if (fd == 0) begin $display("ERROR: brak input_im2col.bin"); $finish; end
            addr = 0;
            while ($fread(byte_v, fd) == 1) begin
                mem[(BUF_IN + addr) >> 5][((BUF_IN+addr) % 32)*8 +: 8] = byte_v;
                addr++;
            end
            $fclose(fd);
            $display("wejscie im2col: %0d bajtow (ekspansja wylaczona)", addr);
        end

        n_layers = mem[(BLOB_BASE+8)>>5][((BLOB_BASE+8)%32)*8 +: 32];
        n_layers_seen = n_layers;
        $display("n_layers = %0d, wersja = %0d", n_layers,
                 mem[(BLOB_BASE+4)>>5][((BLOB_BASE+4)%32)*8 +: 32]);

        // Check the EXPANSION before the first layer consumes it. Without this
        // split, a wrong layer 0 says only "something upstream is wrong" and
        // the input, the expander and the conv are all still suspects.
        if (use_compact) begin
            fork
                begin
                    wait (dut_xp_done === 1'b1);
                    @(posedge clk);
                    check_expansion();
                end
            join_none
        end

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

        // The last layer, which no one overwrote. Everything before it was
        // already checked as it was produced -- see the monitor above.
        check_layer(n_layers - 1);
        // +DUMPL=<n> writes what the engine actually left in memory for one
        // layer, so a disagreement can be taken apart in numpy instead of
        // through whatever histogram happened to be compiled in.
        begin
            int dl_i;
            if ($value$plusargs("DUMPL=%d", dl_i))
                dump_layer(dl_i, $sformatf("dump_L%0d.bin", dl_i));
        end
        dump_states();
        dump_cores();
        dump_traffic();
        dump_layer_traffic();

        $display("sprawdzono %0d z %0d warstw, bledow: %0d",
                  layers_checked, n_layers, errors);
        if (errors == 0) $display("YUNET TEST PASS");
        else             $display("YUNET TEST FAIL");
        $finish;
    end

endmodule

`default_nettype wire
