`timescale 1ns/1ps

// domofon_cnn_top's soft reset (CONTROL bit 3 -> cnn_soft_rst).
//
// Why this exists: a server process that dies mid-inference leaves the engine
// busy with nobody left to finish it, and until now nothing short of a JTAG
// reprogram brought the board back. The reset is the recovery path, so it is
// called from Open() on every start -- which means it runs against a machine
// in an ARBITRARY state, and a reset that is itself unsafe turns a recoverable
// hang into a permanent one.
//
// Three things are checked, and the third is the one that matters most.
//
//   1. busy actually clears. The point of the feature.
//   2. the module still works afterwards -- stores land, and a fresh start
//      raises busy again. A reset that bricks the engine is worse than none.
//   3. NO PHANTOM START. This is the regression test for the failure mode the
//      design is built around: cnn_start_seq is a toggle-sequence bit, and its
//      clk_100 -> clk_axi synchroniser is deliberately NOT soft-reset. Clear
//      that shift register while the host holds the bit high and it reloads on
//      release, manufacturing an edge -- an inference nobody asked for, on
//      whatever config happens to be in the registers. Here the sequence bit
//      is held HIGH across the whole reset, which is exactly the state that
//      provokes it.
module tb_domofon_cnn_soft_reset;

  logic clk_axi = 0;
  logic clk_cnn = 0;
  logic rst_n = 0;
  always #1.61 clk_axi = ~clk_axi;  // ~310MHz
  always #2.63 clk_cnn = ~clk_cnn;  // ~190MHz

  logic [31:0] cnn_mem_addr, cnn_mem_wdata;
  logic        cnn_mem_wseq, cnn_mem_flush_seq;
  logic        cnn_start_seq, cnn_soft_rst;
  logic [31:0] cnn_words_count;
  logic        cnn_busy, cnn_done;

  // AXI
  logic [29:0]  awaddr, araddr;
  logic         awvalid, awready, arvalid, arready;
  logic [7:0]   arlen;
  logic [255:0] wdata, rdata;
  logic [31:0]  wstrb;
  logic         wvalid, wready, wlast;
  logic         bvalid, bready, rvalid, rready, rlast;

  domofon_cnn_top dut (
    .pre_req_valid(1'b0), .pre_req_ready(), .pre_req_addr(32'h0),
    .pre_req_wdata(256'h0), .pre_req_wstrb(32'h0), .pre_wr_idle(),
    .clk_axi(clk_axi), .rst_n(rst_n), .clk_cnn(clk_cnn), .rst_cnn_n(rst_n),
    .cnn_start_seq(cnn_start_seq),
    .cnn_blob_base(32'd0), .cnn_bufa(32'h0004_0000), .cnn_bufb(32'h0008_0000),
    .cnn_bufin(32'h000C_0000), .cnn_bufout(32'h0010_0000),
    .cnn_mem_addr(cnn_mem_addr), .cnn_mem_wdata(cnn_mem_wdata),
    .cnn_mem_wseq(cnn_mem_wseq), .cnn_mem_rseq(1'b0),
    .cnn_mem_flush_seq(cnn_mem_flush_seq),
    .cnn_soft_rst(cnn_soft_rst),
    .cnn_busy(cnn_busy), .cnn_done(cnn_done), .cnn_layer(),
    .cnn_mem_rdata(), .cnn_mem_rack_seq(), .cnn_words_count(cnn_words_count),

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

  // ---- AXI slave: writes into a sparse memory, reads served with latency ----
  logic [31:0] mem [logic [31:0]];
  logic [29:0] pend_awaddr;
  logic        have_aw;
  int          rd_beats;
  logic [29:0] rd_addr;

  always @(posedge clk_axi) begin
    if (!rst_n) begin
      awready <= 1'b0; wready <= 1'b0; bvalid <= 1'b0; have_aw <= 1'b0;
      arready <= 1'b0; rvalid <= 1'b0; rlast <= 1'b0; rd_beats <= 0;
    end else begin
      awready <= !have_aw && (($urandom % 4) == 0);
      wready  <= have_aw && !bvalid && (($urandom % 4) == 0);

      if (awvalid && awready) begin
        pend_awaddr <= awaddr; have_aw <= 1'b1; awready <= 1'b0;
      end
      if (wvalid && wready) begin
        for (int lane = 0; lane < 8; lane++)
          if (wstrb[lane*4 +: 4] == 4'hF)
            mem[32'(pend_awaddr) + 32'(lane*4)] = wdata[lane*32 +: 32];
        have_aw <= 1'b0; wready <= 1'b0; bvalid <= 1'b1;
      end
      if (bvalid && bready) bvalid <= 1'b0;

      // read channel: accept one burst at a time, serve it beat by beat
      arready <= (rd_beats == 0) && !rvalid && (($urandom % 4) == 0);
      if (arvalid && arready) begin
        rd_addr  <= araddr;
        rd_beats <= int'(arlen) + 1;
        arready  <= 1'b0;
      end
      if (rvalid && rready) begin
        rvalid <= 1'b0; rlast <= 1'b0;
      end
      if (rd_beats > 0 && !rvalid) begin
        for (int lane = 0; lane < 8; lane++)
          rdata[lane*32 +: 32] <= mem.exists(32'(rd_addr) + 32'(lane*4))
                                ? mem[32'(rd_addr) + 32'(lane*4)] : 32'd0;
        rvalid   <= 1'b1;
        rlast    <= (rd_beats == 1);
        rd_addr  <= rd_addr + 30'd32;
        rd_beats <= rd_beats - 1;
      end
    end
  end

  int errors = 0;
  int natural_cycles;

  task automatic store_word(input logic [31:0] addr, input logic [31:0] data);
    logic [31:0] cnt_before;
    int guard;
    cnt_before = cnn_words_count;
    cnn_mem_addr  <= addr + 32'd4;   // loader stores at (addr - 4)
    cnn_mem_wdata <= data;
    cnn_mem_wseq  <= ~cnn_mem_wseq;
    guard = 0;
    while (cnn_words_count == cnt_before && guard < 20000) begin
      @(posedge clk_axi); guard++;
    end
    if (cnn_words_count == cnt_before) begin
      $display("BLAD: brak potwierdzenia dla adresu %08x", addr);
      errors++;
    end
  endtask

  task automatic flush();
    @(posedge clk_axi);
    cnn_mem_flush_seq <= ~cnn_mem_flush_seq;
    repeat (400) @(posedge clk_axi);
  endtask

  // The pulse accel_mm actually produces: 16 clk_100 cycles = 160ns. Driven
  // as a raw level here because that is what crosses into this module.
  logic busy_at_reset;
  task automatic soft_reset();
    busy_at_reset = cnn_busy;
    cnn_soft_rst = 1'b1;
    #160ns;
    cnn_soft_rst = 1'b0;
  endtask

  // Control measurement. Without it the headline result is unreadable: if the
  // engine finishes on its own in less time than the reset takes to act,
  // "busy went low after the reset" is true of doing nothing at all.
  task automatic measure_natural_busy(output int cycles);
    int guard = 0;
    while (cnn_busy && guard < 200000) begin
      @(posedge clk_axi); guard++;
    end
    cycles = guard;
  endtask

  task automatic wait_busy_low(input int max_cycles, input string label);
    int guard = 0;
    while (cnn_busy && guard < max_cycles) begin
      @(posedge clk_axi); guard++;
    end
    if (cnn_busy) begin
      $display("BLAD [%s]: busy nadal wysokie po %0d cyklach", label, max_cycles);
      errors++;
    end else begin
      $display("OK [%s]: busy opadlo po %0d cyklach", label, guard);
    end
  endtask

  initial begin
    cnn_mem_addr = 32'd0; cnn_mem_wdata = 32'd0;
    cnn_mem_wseq = 1'b0; cnn_mem_flush_seq = 1'b0;
    cnn_start_seq = 1'b0; cnn_soft_rst = 1'b0;
    repeat (30) @(posedge clk_axi);
    rst_n = 1'b1;
    repeat (30) @(posedge clk_axi);

    // ---- 0. control: how long does the engine stay busy by itself? --------
    cnn_start_seq = 1'b1;            // toggle: 0 -> 1 is the start edge
    repeat (200) @(posedge clk_axi);
    if (!cnn_busy) begin
      $display("BLAD: silnik nie ruszyl -- reszta testu nic nie sprawdza");
      errors++;
    end
    measure_natural_busy(natural_cycles);
    $display("KONTROLA: bez resetu busy trwalo %0d cykli po starcie",
             natural_cycles + 200);

    // ---- 1. engine busy, then reset it away -------------------------------
    cnn_start_seq = 1'b0;            // fresh edge, engine busy again
    repeat (200) @(posedge clk_axi);
    if (!cnn_busy) begin
      $display("BLAD: silnik nie ruszyl za drugim razem");
      errors++;
    end

    soft_reset();
    if (!busy_at_reset) begin
      $display("BLAD: silnik nie byl zajety w chwili resetu -- test pusty");
      errors++;
    end else begin
      $display("OK: silnik zajety w chwili resetu");
    end
    // Drain plus hold plus the clk_cnn synchronisers; 4096+64 clk_axi is the
    // FSM's own worst case, so 8000 is a bound with room, not a guess.
    wait_busy_low(8000, "reset kasuje busy");

    // ---- 2. no phantom start ---------------------------------------------
    // cnn_start_seq is STILL HIGH and has not moved. Nothing may restart.
    repeat (5000) @(posedge clk_axi);
    if (cnn_busy) begin
      $display("BLAD: silnik wystartowal sam po resecie (fantomowe zbocze)");
      errors++;
    end else begin
      $display("OK: brak fantomowego startu przez 5000 cykli");
    end

    // ---- 3. the module still works ---------------------------------------
    begin
      automatic int bad = 0;
      for (int i = 0; i < 32; i++)
        store_word(32'h0020_0000 + 32'(4*i), 32'hBEEF_0000 + i);
      flush();
      for (int i = 0; i < 32; i++) begin
        if (!mem.exists(32'h0020_0000 + 32'(4*i)) ||
            mem[32'h0020_0000 + 32'(4*i)] !== (32'hBEEF_0000 + i)) bad++;
      end
      if (bad != 0) begin
        $display("BLAD: sciezka zapisu po resecie -- %0d z 32 slow zle", bad);
        errors++;
      end else begin
        $display("OK: sciezka zapisu dziala po resecie (32 slowa)");
      end
    end

    // A fresh start edge must still be obeyed.
    cnn_start_seq = 1'b1;            // 0 -> 1 is equally a toggle edge
    repeat (400) @(posedge clk_axi);
    if (!cnn_busy) begin
      $display("BLAD: silnik nie startuje po resecie -- zablokowany");
      errors++;
    end else begin
      $display("OK: silnik startuje ponownie po resecie");
    end

    if (errors == 0) $display("\nWSZYSTKIE TESTY PRZESZLY");
    else             $display("\nBLEDOW: %0d", errors);
    $finish;
  end

  initial begin
    #50ms;
    $display("BLAD: timeout testbencha");
    $finish;
  end

endmodule
