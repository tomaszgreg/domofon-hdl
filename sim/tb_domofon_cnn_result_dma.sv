`timescale 1ns/1ps

// Result-burst readback: does hough_out carry exactly the CNN words the host
// asked for, in order, once each?
//
// The failure this guards against is not "no output" -- that is obvious on
// the first run. It is a burst that looks right and quietly drops or repeats
// a word under backpressure, which downstream would read as a plausible but
// wrong detection head. So the checks are per-word against an address-derived
// pattern, and the second pass runs with the sink stalling most cycles.
module tb_domofon_cnn_result_dma;

  logic clk = 0;
  logic rst_n = 0;
  always #5 clk = ~clk;   // 100MHz, the accel domain

  logic [5:0]  avs_address;
  logic        avs_read, avs_write;
  logic [31:0] avs_writedata, avs_readdata;
  logic        avs_waitrequest;

  logic        ast_hough_valid, ast_hough_ready;
  logic [31:0] ast_hough_data;
  logic        ast_hough_sop, ast_hough_eop;
  logic [1:0]  ast_hough_empty;

  logic [31:0] cnn_mem_addr, cnn_mem_rdata;
  logic        cnn_mem_rseq, cnn_mem_rack_seq;

  localparam logic [5:0] ADDR_CNN_MEM_ADDR  = 6'h28;
  localparam logic [5:0] ADDR_CNN_DMA_COUNT = 6'h2f;
  localparam logic [5:0] ADDR_CNN_DMA_CTRL  = 6'h30;
  localparam logic [5:0] ADDR_FPGA_CAPS     = 6'h2e;
  localparam logic [5:0] ADDR_CNN_DMA_GROUP  = 6'h33;
  localparam logic [5:0] ADDR_CNN_DMA_STRIDE = 6'h34;

  localparam logic [31:0] BASE = 32'h0100_0000;

  // Word at address A is A ^ 32'hA5A5_0000 -- address-derived, so an
  // off-by-one in the pointer shows up as a wrong value, not just a wrong
  // count.
  function automatic logic [31:0] expected(input logic [31:0] addr);
    return addr ^ 32'hA5A5_0000;
  endfunction

  domofon_edge_accel_mm #(.MAX_WIDTH(2048)) dut (
    .clk(clk), .rst_n(rst_n),
    .avs_address(avs_address), .avs_read(avs_read), .avs_write(avs_write),
    .avs_writedata(avs_writedata), .avs_readdata(avs_readdata),
    .avs_waitrequest(avs_waitrequest),
    .ast_in_valid(1'b0), .ast_in_ready(), .ast_in_data(32'd0),
    .ast_in_startofpacket(1'b0), .ast_in_endofpacket(1'b0), .ast_in_empty(2'd0),
    .ast_edge_valid(), .ast_edge_ready(1'b1), .ast_edge_data(),
    .ast_edge_startofpacket(), .ast_edge_endofpacket(),
    .ast_hough_valid(ast_hough_valid), .ast_hough_ready(ast_hough_ready),
    .ast_hough_data(ast_hough_data),
    .ast_hough_startofpacket(ast_hough_sop), .ast_hough_endofpacket(ast_hough_eop),
    .ast_hough_empty(ast_hough_empty),
    .cnn_mem_owner(), .cnn_start_seq(), .cnn_blob_base(), .cnn_bufa(),
    .cnn_bufb(), .cnn_bufin(), .cnn_bufout(),
    .cnn_mem_addr(cnn_mem_addr), .cnn_mem_wdata(), .cnn_mem_wseq(),
    .cnn_mem_rseq(cnn_mem_rseq), .cnn_mem_flush_seq(),
    .cnn_busy(1'b0), .cnn_done(1'b1), .cnn_layer(6'd0),
    .cnn_mem_rdata(cnn_mem_rdata), .cnn_mem_rack_seq(cnn_mem_rack_seq),
    .cnn_words_count(32'd0), .irq()
  );

  // CNN memory model. Deliberately slow and variable: the real read crosses
  // into the 310MHz AXI domain and back, so a fixed one-cycle model would
  // hide exactly the handshake bugs this is here to catch.
  logic rseq_d;
  int   read_latency;
  int   reads_served;
  initial begin
    rseq_d = 1'b0;
    cnn_mem_rack_seq = 1'b0;
    cnn_mem_rdata = 32'd0;
    reads_served = 0;
    forever begin
      @(posedge clk);
      if (cnn_mem_rseq !== rseq_d) begin
        rseq_d = cnn_mem_rseq;
        read_latency = 3 + ($urandom % 6);
        repeat (read_latency) @(posedge clk);
        cnn_mem_rdata = expected(cnn_mem_addr);
        cnn_mem_rack_seq = ~cnn_mem_rack_seq;
        reads_served++;
      end
    end
  end

  task automatic csr_write(input logic [5:0] a, input logic [31:0] d);
    @(posedge clk);
    avs_address <= a; avs_writedata <= d; avs_write <= 1'b1;
    @(posedge clk);
    avs_write <= 1'b0;
  endtask

  task automatic csr_read(input logic [5:0] a, output logic [31:0] d);
    @(posedge clk);
    avs_address <= a; avs_read <= 1'b1;
    @(posedge clk);
    avs_read <= 1'b0;
    d = avs_readdata;
  endtask

  int          got;
  logic [31:0] seen [$];
  logic        saw_sop, saw_eop;
  int          sop_count, eop_count;

  always @(posedge clk) begin
    if (rst_n && ast_hough_valid && ast_hough_ready) begin
      seen.push_back(ast_hough_data);
      if (ast_hough_sop) sop_count++;
      if (ast_hough_eop) eop_count++;
    end
  end

  int errors = 0;

  // Strided variant: GROUP words, then skip to the next STRIDE boundary.
  // Checks the addresses the FSM actually walked, because a stride that is
  // off by one group returns a full, plausible, wrong tensor.
  task automatic run_strided(input int n, input int group, input int stride,
                             input string label);
    logic [31:0] want;
    int guard, idx;
    seen.delete();
    sop_count = 0;
    eop_count = 0;
    csr_write(ADDR_CNN_MEM_ADDR, BASE);
    csr_write(ADDR_CNN_DMA_GROUP, group);
    csr_write(ADDR_CNN_DMA_STRIDE, stride);
    csr_write(ADDR_CNN_DMA_COUNT, n);
    csr_write(ADDR_CNN_DMA_CTRL, 32'd1);
    guard = 0;
    while (seen.size() < n && guard < 200000) begin
      @(posedge clk);
      guard++;
    end
    csr_write(ADDR_CNN_DMA_GROUP, 32'd0);
    csr_write(ADDR_CNN_DMA_STRIDE, 32'd0);
    if (seen.size() != n) begin
      $display("BLAD [%s]: dostano %0d slow z %0d", label, seen.size(), n);
      errors++;
      return;
    end
    for (int i = 0; i < n; i++) begin
      want = expected(BASE + 32'((i / group) * stride + (i % group) * 4));
      if (seen[i] !== want) begin
        $display("BLAD [%s]: slowo %0d = %08x, oczekiwano %08x", label, i, seen[i], want);
        errors++;
        return;
      end
    end
    $display("OK [%s]: %0d slow, grupa %0d, krok %0d B", label, n, group, stride);
  endtask

  task automatic run_burst(input int n, input bit stall, input string label);
    logic [31:0] rd;
    int guard;
    seen.delete();
    sop_count = 0;
    eop_count = 0;
    csr_write(ADDR_CNN_MEM_ADDR, BASE);
    csr_write(ADDR_CNN_DMA_COUNT, n);
    csr_write(ADDR_CNN_DMA_CTRL, 32'd1);

    guard = 0;
    while (seen.size() < n && guard < 200000) begin
      @(posedge clk);
      guard++;
    end
    if (seen.size() != n) begin
      $display("BLAD [%s]: dostano %0d slow, oczekiwano %0d", label, seen.size(), n);
      errors++;
      return;
    end
    // Nothing may follow the last word: a burst that keeps streaming would
    // corrupt whatever descriptor the host arms next.
    repeat (200) @(posedge clk);
    if (seen.size() != n) begin
      $display("BLAD [%s]: strumien nie ustal, %0d slow", label, seen.size());
      errors++;
    end
    for (int i = 0; i < n; i++) begin
      if (seen[i] !== expected(BASE + 32'(4*i))) begin
        $display("BLAD [%s]: slowo %0d = %08x, oczekiwano %08x",
                 label, i, seen[i], expected(BASE + 32'(4*i)));
        errors++;
      end
    end
    if (sop_count != 1) begin
      $display("BLAD [%s]: startofpacket %0d razy, oczekiwano 1", label, sop_count);
      errors++;
    end
    if (eop_count != 1) begin
      $display("BLAD [%s]: endofpacket %0d razy, oczekiwano 1", label, eop_count);
      errors++;
    end
    csr_read(ADDR_CNN_DMA_CTRL, rd);
    if (rd[1] !== 1'b0) begin
      $display("BLAD [%s]: busy nadal ustawione po zakonczeniu", label);
      errors++;
    end
    if (errors == 0)
      $display("OK [%s]: %0d slow, sop=1 eop=1, wartosci zgodne", label, n);
  endtask

  initial begin
    avs_address = 6'd0; avs_read = 0; avs_write = 0; avs_writedata = 32'd0;
    ast_hough_ready = 1'b0;
    repeat (10) @(posedge clk);
    rst_n = 1'b1;
    repeat (5) @(posedge clk);

    begin
      logic [31:0] caps;
      csr_read(ADDR_FPGA_CAPS, caps);
      if (!caps[4]) begin
        $display("BLAD: CAP_BIT_CNN_RESULT_DMA nie jest ustawiony w FPGA_CAPS");
        errors++;
      end else begin
        $display("OK: FPGA_CAPS oglasza result-DMA (bit 4)");
      end
    end

    ast_hough_ready = 1'b1;
    run_burst(64, 0, "bez zatrzymywania");

    // Same burst with the sink accepting roughly one cycle in four.
    fork
      begin
        forever begin
          @(posedge clk);
          ast_hough_ready <= (($urandom % 4) == 0);
        end
      end
      run_burst(64, 1, "z zatorem na wyjsciu");
    join_any
    disable fork;

    ast_hough_ready = 1'b1;
    run_burst(1, 0, "pojedyncze slowo");

    // Exactly the detector's two access shapes: one word per 32B tile (a
    // classification head) and three (a keypoint head).
    run_strided(64, 1, 32, "krok 32B, grupa 1");
    run_strided(48, 3, 32, "krok 32B, grupa 3");
    // And a stride equal to the group must behave like a contiguous burst.
    run_strided(32, 8, 32, "krok rowny grupie");

    if (errors == 0) $display("\nWSZYSTKIE TESTY PRZESZLY");
    else             $display("\nBLEDOW: %0d", errors);
    $finish;
  end

  initial begin
    #5ms;
    $display("BLAD: timeout testbencha");
    $finish;
  end

endmodule
