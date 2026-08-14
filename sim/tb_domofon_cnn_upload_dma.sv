`timescale 1ns/1ps

// Upload burst: does every word offered on the pixel stream reach the CNN
// memory port exactly once, at the right address, in order?
//
// The failure mode worth designing this test around is not silence. The
// loader in domofon_cnn_top only samples wseq in L_IDLE and stalls on an AXI
// write every 8th word, so a burst writer that does not pace itself loses
// roughly one word in eight -- and a weight blob missing one word in eight
// still loads, still infers, and still returns numbers. So the model below
// reproduces the loader's acceptance rule and its stall faithfully, with
// randomized stall lengths, and the checks are per-word on both address and
// data rather than on a count.
module tb_domofon_cnn_upload_dma;

  logic clk = 0;
  logic rst_n = 0;
  always #5 clk = ~clk;          // 100MHz accel domain

  logic clk_axi = 0;
  always #1.6 clk_axi = ~clk_axi; // ~310MHz loader domain

  logic [5:0]  avs_address;
  logic        avs_read, avs_write;
  logic [31:0] avs_writedata, avs_readdata;

  logic        ast_in_valid, ast_in_ready;
  logic [31:0] ast_in_data;

  logic [31:0] cnn_mem_addr, cnn_mem_wdata;
  logic        cnn_mem_wseq;
  logic [31:0] cnn_words_count;

  localparam logic [5:0] ADDR_CNN_MEM_ADDR = 6'h28;
  localparam logic [5:0] ADDR_CNN_UP_COUNT = 6'h31;
  localparam logic [5:0] ADDR_CNN_UP_CTRL  = 6'h32;
  localparam logic [5:0] ADDR_FPGA_CAPS    = 6'h2e;

  domofon_edge_accel_mm #(.MAX_WIDTH(2048)) dut (
    .clk(clk), .rst_n(rst_n),
    .avs_address(avs_address), .avs_read(avs_read), .avs_write(avs_write),
    .avs_writedata(avs_writedata), .avs_readdata(avs_readdata), .avs_waitrequest(),
    .ast_in_valid(ast_in_valid), .ast_in_ready(ast_in_ready), .ast_in_data(ast_in_data),
    .ast_in_startofpacket(1'b0), .ast_in_endofpacket(1'b0), .ast_in_empty(2'd0),
    .ast_edge_valid(), .ast_edge_ready(1'b1), .ast_edge_data(),
    .ast_edge_startofpacket(), .ast_edge_endofpacket(),
    .ast_hough_valid(), .ast_hough_ready(1'b1), .ast_hough_data(),
    .ast_hough_startofpacket(), .ast_hough_endofpacket(), .ast_hough_empty(),
    .cnn_mem_owner(), .cnn_start_seq(), .cnn_blob_base(), .cnn_bufa(),
    .cnn_bufb(), .cnn_bufin(), .cnn_bufout(),
    .cnn_mem_addr(cnn_mem_addr), .cnn_mem_wdata(cnn_mem_wdata),
    .cnn_mem_wseq(cnn_mem_wseq), .cnn_mem_rseq(), .cnn_mem_flush_seq(),
    .cnn_soft_rst(1'b0),
    .cnn_busy(1'b0), .cnn_done(1'b1), .cnn_layer(6'd0),
    .cnn_mem_rdata(32'd0), .cnn_mem_rack_seq(1'b0),
    .cnn_words_count(cnn_words_count), .irq()
  );

  // ---- loader model, mirroring domofon_cnn_top's store path ----
  logic [2:0]  wseq_sync;
  logic        wseq_pending;
  logic        busy_write;
  int          stall_left;
  logic [31:0] stage_base;
  logic        stage_dirty;

  logic [31:0] seen_addr [$];
  logic [31:0] seen_data [$];

  wire wseq_edge = wseq_sync[2] ^ wseq_sync[1];

  always @(posedge clk_axi or negedge rst_n) begin
    if (!rst_n) begin
      wseq_sync <= 3'd0;
      wseq_pending <= 1'b0;
      busy_write <= 1'b0;
      stall_left <= 0;
      stage_dirty <= 1'b0;
      stage_base <= 32'd0;
      cnn_words_count <= 32'd0;
    end else begin
      wseq_sync <= {wseq_sync[1:0], cnn_mem_wseq};
      if (wseq_edge) wseq_pending <= 1'b1;

      if (busy_write) begin
        if (stall_left > 0) stall_left <= stall_left - 1;
        else                busy_write <= 1'b0;
      end else if (wseq_pending) begin
        // Same arithmetic the real loader uses: the stored address is
        // cnn_mem_addr - 4, and a 32B block boundary forces a flush.
        automatic logic [31:0] a    = cnn_mem_addr - 32'd4;
        automatic logic [31:0] base = {a[31:5], 5'b0};
        wseq_pending <= 1'b0;
        seen_addr.push_back(a);
        seen_data.push_back(cnn_mem_wdata);
        cnn_words_count <= cnn_words_count + 32'd1;
        if (stage_dirty && base != stage_base) begin
          busy_write <= 1'b1;
          stall_left <= 8 + ($urandom % 40);
        end else if (a[4:2] == 3'd7) begin
          busy_write <= 1'b1;
          stall_left <= 8 + ($urandom % 40);
          stage_dirty <= 1'b0;
        end else begin
          stage_dirty <= 1'b1;
        end
        stage_base <= base;
      end
    end
  end

  task automatic csr_write(input logic [5:0] a, input logic [31:0] d);
    @(posedge clk);
    avs_address <= a; avs_writedata <= d; avs_write <= 1'b1;
    @(posedge clk);
    avs_write <= 1'b0;
  endtask

  int errors = 0;

  // Stream driver: offers word i as pattern(i), optionally with gaps so the
  // FSM is seen waiting for data as well as for the loader.
  logic        drive_run;
  int          drive_n;
  int          drive_i;
  bit          drive_gaps;

  function automatic logic [31:0] pattern(input int i);
    return 32'hC0DE_0000 + i;
  endfunction

  always @(posedge clk) begin
    if (!rst_n || !drive_run) begin
      ast_in_valid <= 1'b0;
      ast_in_data  <= 32'd0;
    end else begin
      if (ast_in_valid && ast_in_ready) begin
        drive_i <= drive_i + 1;
        ast_in_valid <= 1'b0;
      end
      if (!ast_in_valid && drive_i < drive_n) begin
        if (!drive_gaps || ($urandom % 3) != 0) begin
          ast_in_data  <= pattern(drive_i);
          ast_in_valid <= 1'b1;
        end
      end
    end
  end

  task automatic run_upload(input int n, input logic [31:0] base,
                            input bit gaps, input string label);
    int guard;
    seen_addr.delete();
    seen_data.delete();
    drive_i = 0;
    drive_n = n;
    drive_gaps = gaps;
    drive_run = 1'b1;
    csr_write(ADDR_CNN_MEM_ADDR, base);
    csr_write(ADDR_CNN_UP_COUNT, n);
    csr_write(ADDR_CNN_UP_CTRL, 32'd1);

    guard = 0;
    while (seen_addr.size() < n && guard < 2000000) begin
      @(posedge clk);
      guard++;
    end
    drive_run = 1'b0;
    if (seen_addr.size() != n) begin
      $display("BLAD [%s]: loader przyjal %0d slow z %0d", label, seen_addr.size(), n);
      errors++;
      return;
    end
    repeat (300) @(posedge clk);
    if (seen_addr.size() != n) begin
      $display("BLAD [%s]: po zakonczeniu doszlo %0d slow nadmiarowych",
               label, seen_addr.size() - n);
      errors++;
    end
    for (int i = 0; i < n; i++) begin
      if (seen_addr[i] !== base + 32'(4*i)) begin
        $display("BLAD [%s]: slowo %0d pod adresem %08x, oczekiwano %08x",
                 label, i, seen_addr[i], base + 32'(4*i));
        errors++;
      end
      if (seen_data[i] !== pattern(i)) begin
        $display("BLAD [%s]: slowo %0d = %08x, oczekiwano %08x",
                 label, i, seen_data[i], pattern(i));
        errors++;
      end
    end
    if (errors == 0)
      $display("OK [%s]: %0d slow, adresy i dane zgodne", label, n);
  endtask

  initial begin
    avs_address = 6'd0; avs_read = 0; avs_write = 0; avs_writedata = 32'd0;
    drive_run = 0; drive_n = 0; drive_i = 0; drive_gaps = 0;
    repeat (20) @(posedge clk);
    rst_n = 1'b1;
    repeat (10) @(posedge clk);

    begin
      logic [31:0] caps;
      @(posedge clk);
      avs_address <= ADDR_FPGA_CAPS; avs_read <= 1'b1;
      @(posedge clk);
      avs_read <= 1'b0;
      caps = avs_readdata;
      if (!caps[5]) begin
        $display("BLAD: CAP_BIT_CNN_UPLOAD_DMA nie jest ustawiony");
        errors++;
      end else $display("OK: FPGA_CAPS oglasza upload-DMA (bit 5)");
    end

    // 64 words spans 8 full 32B blocks, so the loader stalls 8 times.
    run_upload(64, 32'h0020_0000, 0, "ciagly strumien");
    run_upload(64, 32'h0020_0000, 1, "strumien z przerwami");
    // Unaligned start exercises the loader's flush-first branch, where the
    // word count advances only after the AXI write rather than immediately.
    run_upload(40, 32'h0020_0004, 0, "start niewyrownany");
    run_upload(1,  32'h0020_0000, 0, "pojedyncze slowo");

    if (errors == 0) $display("\nWSZYSTKIE TESTY PRZESZLY");
    else             $display("\nBLEDOW: %0d", errors);
    $finish;
  end

  initial begin
    #20ms;
    $display("BLAD: timeout testbencha");
    $finish;
  end

endmodule
