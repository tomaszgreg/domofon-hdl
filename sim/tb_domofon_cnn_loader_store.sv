`timescale 1ns/1ps

// domofon_cnn_top's store path, against the real module rather than a model.
//
// This path had no testbench at all, which is uncomfortable given what runs
// through it: every byte of the 9.8MB weight blob. A store that is dropped
// or applied twice does not fail loudly -- the blob loads, the engine runs,
// and the network returns numbers that are merely wrong.
//
// The specific thing under test is that a store offered while the loader is
// mid-AXI-write survives. Until the burst writer existed, nothing could
// offer one that fast: the host CSR trickle is ~40x slower than the loader's
// worst case and could never catch it busy. So the driver here deliberately
// paces the way the burst FSM does -- one word in flight, released the
// moment cnn_words_count advances, which is exactly when the loader is
// leaving L_IDLE for L_WRITE on every 8th word.
module tb_domofon_cnn_loader_store;

  logic clk_axi = 0;
  logic clk_cnn = 0;
  logic rst_n = 0;
  always #1.61 clk_axi = ~clk_axi;  // ~310MHz
  always #2.63 clk_cnn = ~clk_cnn;  // ~190MHz

  logic [31:0] cnn_mem_addr, cnn_mem_wdata;
  logic        cnn_mem_wseq, cnn_mem_flush_seq;
  logic [31:0] cnn_words_count;

  // AXI write channel
  logic [29:0]  awaddr;
  logic         awvalid, awready;
  logic [255:0] wdata;
  logic [31:0]  wstrb;
  logic         wvalid, wready, wlast;
  logic         bvalid, bready;

  domofon_cnn_top dut (
        // Pre-processor client tied off: with pre_req_valid low every mux in
        // the three-way arbiter reduces to what it was, which is what these
        // benches are checking.
        .pre_req_valid(1'b0), .pre_req_ready(), .pre_req_addr(32'h0),
        .pre_req_wdata(256'h0), .pre_req_wstrb(32'h0),
    .clk_axi(clk_axi), .rst_n(rst_n), .clk_cnn(clk_cnn), .rst_cnn_n(rst_n),
    .cnn_start_seq(1'b0),
    .cnn_blob_base(32'd0), .cnn_bufa(32'd0), .cnn_bufb(32'd0),
    .cnn_bufin(32'd0), .cnn_bufout(32'd0),
    .cnn_mem_addr(cnn_mem_addr), .cnn_mem_wdata(cnn_mem_wdata),
    .cnn_mem_wseq(cnn_mem_wseq), .cnn_mem_rseq(1'b0),
    .cnn_mem_flush_seq(cnn_mem_flush_seq),
    .cnn_soft_rst(1'b0),
    .cnn_busy(), .cnn_done(), .cnn_layer(),
    .cnn_mem_rdata(), .cnn_mem_rack_seq(), .cnn_words_count(cnn_words_count),

    .m_axi_awaddr(awaddr), .m_axi_awburst(), .m_axi_awid(), .m_axi_awlen(),
    .m_axi_awlock(), .m_axi_awqos(), .m_axi_awsize(), .m_axi_awvalid(awvalid),
    .m_axi_awuser(), .m_axi_awprot(), .m_axi_awready(awready),
    .m_axi_araddr(), .m_axi_arburst(), .m_axi_arid(), .m_axi_arlen(),
    .m_axi_arlock(), .m_axi_arqos(), .m_axi_arsize(), .m_axi_arvalid(),
    .m_axi_aruser(), .m_axi_arprot(), .m_axi_arready(1'b1),
    .m_axi_wdata(wdata), .m_axi_wstrb(wstrb), .m_axi_wlast(wlast),
    .m_axi_wvalid(wvalid), .m_axi_wready(wready),
    .m_axi_bready(bready), .m_axi_bid(7'd0), .m_axi_bresp(2'd0), .m_axi_bvalid(bvalid),
    .m_axi_rready(), .m_axi_rdata(256'd0), .m_axi_rid(7'd0), .m_axi_rresp(2'd0),
    .m_axi_rlast(1'b1), .m_axi_rvalid(1'b0)
  );

  // ---- AXI write slave: variable latency, and a sparse memory ----
  logic [31:0] mem [logic [31:0]];
  logic [29:0] pend_awaddr;
  logic        have_aw;

  // Randomised ready on both channels, driven a cycle ahead so the
  // handshake is the standard (valid && ready) at the clock edge. The
  // stalls are the point: they keep the loader in L_WRITE long enough for
  // the next store to land on top of it.
  always @(posedge clk_axi) begin
    if (!rst_n) begin
      awready <= 1'b0;
      wready  <= 1'b0;
      bvalid  <= 1'b0;
      have_aw <= 1'b0;
    end else begin
      // Ready rarely, so L_WRITE lasts long enough to be hit.
      awready <= !have_aw && (($urandom % 12) == 0);
      wready  <= have_aw && !bvalid && (($urandom % 12) == 0);

      if (awvalid && awready) begin
        pend_awaddr <= awaddr;
        have_aw     <= 1'b1;
        awready     <= 1'b0;
      end
      if (wvalid && wready) begin
        for (int lane = 0; lane < 8; lane++) begin
          if (wstrb[lane*4 +: 4] == 4'hF)
            mem[32'(pend_awaddr) + 32'(lane*4)] = wdata[lane*32 +: 32];
        end
        have_aw <= 1'b0;
        wready  <= 1'b0;
        bvalid  <= 1'b1;
      end
      if (bvalid && bready) bvalid <= 1'b0;
    end
  end

  // ---- store driver, pacing exactly like the burst FSM ----
  int errors = 0;

  function automatic logic [31:0] pattern(input int i);
    return 32'hFEED_0000 + i;
  endfunction

  task automatic store_word(input logic [31:0] addr, input logic [31:0] data);
    logic [31:0] cnt_before;
    int guard;
    // Offer the store in the very cycle the previous one was acknowledged.
    // That is the whole point: the acknowledgement is issued as the loader
    // leaves L_IDLE for L_WRITE on every 8th word, so this is precisely the
    // moment a store can be swallowed. Leaving even two idle cycles here
    // let the AXI write finish first and the test passed against a loader
    // that did drop stores.
    cnt_before = cnn_words_count;
    cnn_mem_addr  <= addr + 32'd4;   // loader stores at (addr - 4)
    cnn_mem_wdata <= data;
    cnn_mem_wseq  <= ~cnn_mem_wseq;
    guard = 0;
    while (cnn_words_count == cnt_before && guard < 20000) begin
      @(posedge clk_axi);
      guard++;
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

  task automatic run_store(input int n, input logic [31:0] base, input string label);
    int bad;
    for (int i = 0; i < n; i++) store_word(base + 32'(4*i), pattern(i));
    flush();
    bad = 0;
    for (int i = 0; i < n; i++) begin
      if (!mem.exists(base + 32'(4*i))) begin
        if (bad < 4) $display("BLAD [%s]: slowo %0d (adres %08x) nie dotarlo",
                              label, i, base + 32'(4*i));
        bad++;
      end else if (mem[base + 32'(4*i)] !== pattern(i)) begin
        if (bad < 4) $display("BLAD [%s]: slowo %0d = %08x, oczekiwano %08x",
                              label, i, mem[base + 32'(4*i)], pattern(i));
        bad++;
      end
    end
    if (bad != 0) begin
      $display("BLAD [%s]: %0d z %0d slow zle", label, bad, n);
      errors++;
    end else begin
      $display("OK [%s]: %0d slow, wszystkie dotarly poprawnie", label, n);
    end
  endtask

  initial begin
    cnn_mem_addr = 32'd0; cnn_mem_wdata = 32'd0;
    cnn_mem_wseq = 1'b0; cnn_mem_flush_seq = 1'b0;
    repeat (30) @(posedge clk_axi);
    rst_n = 1'b1;
    repeat (30) @(posedge clk_axi);

    // 64 words = 8 full 32B blocks, so 8 AXI writes are provoked and each
    // one is a chance to swallow the store that follows it.
    run_store(64, 32'h0010_0000, "64 slowa, ciagle");
    run_store(24, 32'h0020_0004, "start niewyrownany");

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
