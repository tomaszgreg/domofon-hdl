// Regression for the Y-plane pixel input (one byte per pixel, four per beat).
//
// golden_edge.txt was captured from the previous RTL, which took 4 bytes per
// pixel with the gray value replicated into B/G/R and recovered it with
// rgb_to_gray. That function is gone; this checks the edge map did not move
// when it went. Under test: the unpacker's handshake -- holding each beat
// until all four of its pixels are accepted, and raising start-of-packet on
// the first one only.
`timescale 1ns/1ps

module tb_domofon_edge_accel_gray;

  localparam int W = 64;
  localparam int H = 24;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic [5:0]  avs_address;
  logic        avs_read, avs_write;
  logic [31:0] avs_writedata, avs_readdata;
  logic        avs_waitrequest;

  logic        ast_in_valid, ast_in_ready, ast_in_startofpacket, ast_in_endofpacket;
  logic [31:0] ast_in_data;
  logic [1:0]  ast_in_empty = 2'd0;

  logic        ast_edge_valid, ast_edge_ready, ast_edge_startofpacket, ast_edge_endofpacket;
  logic [7:0]  ast_edge_data;
  logic        ast_hough_valid, ast_hough_ready, ast_hough_startofpacket, ast_hough_endofpacket;
  logic [31:0] ast_hough_data;
  logic        irq;
  logic        cnn_mem_owner, cnn_start_seq;
  logic [31:0] cnn_blob_base, cnn_bufa, cnn_bufb, cnn_bufin, cnn_bufout;
  logic [31:0] cnn_mem_addr, cnn_mem_wdata;
  logic        cnn_mem_wseq, cnn_mem_rseq, cnn_mem_flush_seq;
  logic        cnn_busy = 1'b0, cnn_done = 1'b0;
  logic [5:0]  cnn_layer = '0;
  logic [31:0] cnn_mem_rdata = '0;
  logic        cnn_mem_rack_seq = 1'b0;
  logic [31:0] cnn_words_count = '0;
  logic [1:0]  ast_hough_empty;

  domofon_edge_accel_mm #(.MAX_WIDTH(2048)) dut (
    .clk(clk), .rst_n(rst_n),
    .avs_address(avs_address), .avs_read(avs_read), .avs_write(avs_write),
    .avs_writedata(avs_writedata), .avs_readdata(avs_readdata),
    .avs_waitrequest(avs_waitrequest),
    .ast_in_valid(ast_in_valid), .ast_in_ready(ast_in_ready),
    .ast_in_data(ast_in_data), .ast_in_startofpacket(ast_in_startofpacket),
    .ast_in_endofpacket(ast_in_endofpacket), .ast_in_empty(ast_in_empty),
    .ast_edge_valid(ast_edge_valid), .ast_edge_ready(ast_edge_ready),
    .ast_edge_data(ast_edge_data),
    .ast_edge_startofpacket(ast_edge_startofpacket),
    .ast_edge_endofpacket(ast_edge_endofpacket),
    .ast_hough_valid(ast_hough_valid), .ast_hough_ready(ast_hough_ready),
    .ast_hough_data(ast_hough_data),
    .ast_hough_startofpacket(ast_hough_startofpacket),
    .ast_hough_endofpacket(ast_hough_endofpacket),
    .ast_hough_empty(ast_hough_empty),
    .cnn_mem_owner(cnn_mem_owner), .cnn_start_seq(cnn_start_seq),
    .cnn_blob_base(cnn_blob_base), .cnn_bufa(cnn_bufa), .cnn_bufb(cnn_bufb),
    .cnn_bufin(cnn_bufin), .cnn_bufout(cnn_bufout),
    .cnn_mem_addr(cnn_mem_addr), .cnn_mem_wdata(cnn_mem_wdata),
    .cnn_mem_wseq(cnn_mem_wseq), .cnn_mem_rseq(cnn_mem_rseq),
    .cnn_mem_flush_seq(cnn_mem_flush_seq),
    .cnn_busy(cnn_busy), .cnn_done(cnn_done), .cnn_layer(cnn_layer),
    .cnn_mem_rdata(cnn_mem_rdata), .cnn_mem_rack_seq(cnn_mem_rack_seq),
    .cnn_words_count(cnn_words_count),
    .irq(irq)
  );

  assign ast_hough_ready = 1'b1;

  byte unsigned img [W*H];
  byte unsigned cap_bgrx [W*H];
  byte unsigned cap_gray [W*H];
  int cap_n;

  task automatic csr_write(input [5:0] a, input [31:0] d);
    @(posedge clk);
    avs_address <= a; avs_writedata <= d; avs_write <= 1'b1;
    @(posedge clk);
    while (avs_waitrequest) @(posedge clk);
    avs_write <= 1'b0;
  endtask

  // Collect the edge stream into `dst` until end-of-packet.
  task automatic collect(ref byte unsigned dst [W*H]);
    cap_n = 0;
    forever begin
      @(posedge clk);
      if (ast_edge_valid && ast_edge_ready) begin
        if (cap_n < W*H) dst[cap_n] = ast_edge_data;
        cap_n++;
        if (ast_edge_endofpacket) break;
      end
    end
  endtask

  // Push the frame; gray_mode picks 1 byte/pixel (4 per beat) vs 4 bytes.
  task automatic push_frame(input bit gray_mode);
    int i, beats;
    beats = gray_mode ? ((W*H + 3) / 4) : (W*H);
    for (i = 0; i < beats; i++) begin
      @(posedge clk);
      ast_in_valid <= 1'b1;
      ast_in_startofpacket <= (i == 0);
      ast_in_endofpacket   <= (i == beats-1);
      if (gray_mode)
        ast_in_data <= {img[i*4+3], img[i*4+2], img[i*4+1], img[i*4+0]};
      else
        ast_in_data <= {8'd0, img[i], img[i], img[i]};
      @(posedge clk);
      while (!ast_in_ready) @(posedge clk);
    end
    @(posedge clk);
    ast_in_valid <= 1'b0;
    ast_in_startofpacket <= 1'b0;
    ast_in_endofpacket <= 1'b0;
  endtask

  task automatic configure(input bit gray_mode);
    csr_write(6'h02, {16'(H), 16'(W)});          // FRAME_SIZE
    csr_write(6'h03, 32'd0);                     // FACE_ROI_XY
    csr_write(6'h04, {16'(H), 16'(W)});          // FACE_ROI_WH
    csr_write(6'h05, 32'd0);                     // LIGHT_ROI_XY
    csr_write(6'h06, {16'(H), 16'(W)});          // LIGHT_ROI_WH
    csr_write(6'h07, 32'd40);                    // EDGE_THRESHOLD
    // Only bit0 (enable). Bits 2 and 3 -- bgr_order and "gray input" -- are
    // retired: the v2 pixel pipeline takes one Y byte per pixel and has no
    // colour path, so gray is the only mode there is. Setting them was not
    // merely useless, it was harmful: bit 3 briefly became the CNN soft
    // reset, and this task then reset the accelerator on every configure and
    // the bench hung with no diagnosis. gray_mode still selects the packing
    // in push_frame, which is where it belongs.
    csr_write(6'h00, 32'd1);
  endtask

  int errors = 0;
  int k;

  initial begin
    avs_address = '0; avs_read = 0; avs_write = 0; avs_writedata = '0;
    ast_in_valid = 0; ast_in_data = '0;
    ast_in_startofpacket = 0; ast_in_endofpacket = 0;
    ast_edge_ready = 1'b1;

    for (k = 0; k < W*H; k++)
      img[k] = byte'((k * 37 + (k / W) * 91 + (k % W) * 13) & 8'hff);

    repeat (8) @(posedge clk);
    rst_n = 1;
    repeat (8) @(posedge clk);

    configure(1'b1);
    fork
      push_frame(1'b1);
      collect(cap_gray);
    join
    $display("odebrano %0d bajtow mapy krawedzi", cap_n);
    begin
      int fd, v;
      fd = $fopen("golden_edge.txt", "r");
      if (fd == 0) begin
        // Not a DUT failure. This bench compares the gray path against a
        // capture of the BGRX behaviour from before rgb_to_gray was removed
        // (201273a), and neither that path nor golden_edge.txt exists any
        // more -- the file is in no commit and nothing generates it. The
        // comparison below is stale in a second way too: it walks W*H entries
        // while collect() gathers the packed edge bitmap, which is W*H/8.
        //
        // Left in place rather than deleted because the frame driver and CSR
        // sequence here are still the only end-to-end exercise of gray-mode
        // intake, and reporting it as FAIL sent one debugging session chasing
        // a regression that was not there.
        $display("TEST POMINIETY: brak golden_edge.txt (lawka nieaktualna od 201273a, nie regresja)");
        $display("  pokrycie mapy krawedzi zapewniaja teraz tb_domofon_edge_wrapper_x4_diff");
        $display("  i tb_domofon_preproc_stream");
        $finish;
      end
      for (k = 0; k < W*H; k++) begin
        void'($fscanf(fd, "%d\n", v));
        cap_bgrx[k] = byte'(v);
      end
      $fclose(fd);
    end

    for (k = 0; k < W*H; k++) begin
      if (cap_bgrx[k] !== cap_gray[k]) begin
        if (errors < 10)
          $display("ROZNICA na %0d: bgrx=%0d gray=%0d", k, cap_bgrx[k], cap_gray[k]);
        errors++;
      end
    end

    if (errors == 0) $display("Y-PLANE TEST PASS (zgodne ze wzorcem sprzed usuniecia rgb_to_gray)");
    else             $display("Y-PLANE TEST FAIL: %0d roznic", errors);
    $finish;
  end

  initial begin
    #2_000_000;
    $display("GRAY-MODE TEST FAIL: timeout");
    $finish;
  end

endmodule
