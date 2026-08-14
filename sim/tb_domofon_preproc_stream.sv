`timescale 1ns/1ps

// The seam neither block's own bench can see: what happens between the
// pre-processor and the pixel core when both read the same Avalon-ST stream.
//
// tb_domofon_cnn_preproc drives frame_start itself and tb_domofon_edge_accel
// never turns the pre-processor on, so each proves its own block against its
// own idea of the interface. Everything that actually broke lives in between:
//
//   - frame_start was taken from an expression gated by luma_beat, and
//     luma_beat is low until the block has started. It could never start.
//   - the pixel core's start of frame arrives on the packet's first beat,
//     which is chroma when the pre-processor is on, so the core would never
//     see one either.
//
// Both are structural, both are invisible with the block disabled, and
// neither shows up as an error -- the first is a hang, the second is a frame
// the core silently never begins. So this drives a WHOLE frame through the
// real module, from the CSR writes that turn the block on to the last beat,
// and checks the two things that would be wrong: that the core takes exactly
// the frame's pixels, and that the pre-processor emits exactly its output.
//
// 48x12 rather than 1920x1080: the module is parameterised for it, and three
// million beats is not a test anyone runs.
module tb_domofon_preproc_stream;

  localparam int W      = 48;
  localparam int H      = 12;
  localparam int OutW   = W / 3;   // 16
  localparam int OutH   = H / 3;   // 4
  localparam int CW     = W / 2;   // 24 chroma samples per row
  localparam int CWords = CW / 4;  // 6 beats per chroma row
  localparam int YWords = W / 4;   // 12 beats per luma row
  localparam int Groups = H / 6;   // 2
  localparam int Beats  = Groups * (6 * CWords + 6 * YWords);

  localparam logic [5:0] ADDR_CONTROL       = 6'h00;
  localparam logic [5:0] ADDR_FRAME_SIZE    = 6'h02;
  localparam logic [5:0] ADDR_EDGE_THRESH   = 6'h07;
  localparam logic [5:0] ADDR_PREPROC_CTRL  = 6'h35;
  localparam logic [5:0] ADDR_PREPROC_BASE  = 6'h36;
  localparam logic [5:0] ADDR_PREPROC_LUT   = 6'h37;
  localparam logic [5:0] ADDR_PREPROC_STAT  = 6'h38;
  localparam logic [5:0] ADDR_FPGA_CAPS     = 6'h2e;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic [5:0]  avs_address = 6'd0;
  logic        avs_read = 0, avs_write = 0;
  logic [31:0] avs_writedata = 32'd0, avs_readdata;

  logic        ast_in_valid = 0, ast_in_ready;
  logic [31:0] ast_in_data = 32'd0;
  logic        ast_in_sop = 0, ast_in_eop = 0;

  logic [31:0] pre_m_data;
  logic        pre_m_valid, pre_m_sop;
  logic        pre_m_ready = 1'b1;

  domofon_edge_accel_mm #(
    .MAX_WIDTH(2048), .PREPROC_W(W), .PREPROC_H(H)
  ) dut (
    .clk(clk), .rst_n(rst_n),
    .avs_address(avs_address), .avs_read(avs_read), .avs_write(avs_write),
    .avs_writedata(avs_writedata), .avs_readdata(avs_readdata), .avs_waitrequest(),
    .ast_in_valid(ast_in_valid), .ast_in_ready(ast_in_ready), .ast_in_data(ast_in_data),
    .ast_in_startofpacket(ast_in_sop), .ast_in_endofpacket(ast_in_eop), .ast_in_empty(2'd0),
    .ast_edge_valid(), .ast_edge_ready(1'b1), .ast_edge_data(),
    .ast_edge_startofpacket(), .ast_edge_endofpacket(),
    .ast_hough_valid(), .ast_hough_ready(1'b1), .ast_hough_data(),
    .ast_hough_startofpacket(), .ast_hough_endofpacket(), .ast_hough_empty(),
    .cnn_mem_owner(), .cnn_start_seq(), .cnn_blob_base(), .cnn_bufa(),
    .cnn_bufb(), .cnn_bufin(), .cnn_bufout(),
    .cnn_mem_addr(), .cnn_mem_wdata(), .cnn_mem_wseq(), .cnn_mem_rseq(),
    .cnn_mem_flush_seq(),
    .cnn_busy(1'b0), .cnn_done(1'b1), .cnn_layer(6'd0),
    .cnn_mem_rdata(32'd0), .cnn_mem_rack_seq(1'b0), .cnn_words_count(32'd0),
    .preproc_base(), .preproc_m_data(pre_m_data), .preproc_m_valid(pre_m_valid),
    .preproc_m_ready(pre_m_ready), .preproc_m_sop(pre_m_sop),
    .preproc_wr_drained(1'b1),
    .irq()
  );

  // What the pixel core consumed. stream_in_valid && stream_in_ready is one
  // PIXEL, not one beat: gray_sel walks the beat's four bytes and the beat
  // only leaves on the fourth.
  int pixels_taken = 0;
  int out_words    = 0;
  int out_sops     = 0;
  always_ff @(posedge clk) begin
    if (rst_n) begin
      // A beat is four pixels since domofon_pixel_core_x4 went in; this
      // handshake counts BEATS. It read as a pixel count for as long as the
      // core walked one pixel per clock, and then reported 144 of an expected
      // 576 -- which is the whole frame, counted in the wrong unit.
      if (dut.stream_in_valid && dut.stream_in_ready) pixels_taken += 4;
      if (pre_m_valid && pre_m_ready) begin
        out_words++;
        if (pre_m_sop) out_sops++;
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

  // The frame, in the order the host sends it: three U rows, three V rows,
  // then the six Y rows they belong to.
  byte unsigned yp [0:H-1][0:W-1];
  byte unsigned up [0:(H/2)-1][0:CW-1];
  byte unsigned vp [0:(H/2)-1][0:CW-1];
  logic [31:0] stream [0:Beats-1];

  function automatic void build_frame();
    int idx, g, r, c, k;
    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x++) yp[y][x] = 8'((y * 37 + x * 11) & 8'hff);
    for (int y = 0; y < H/2; y++)
      for (int x = 0; x < CW; x++) begin
        up[y][x] = 8'((y * 5 + x * 3 + 64) & 8'hff);
        vp[y][x] = 8'((y * 7 + x * 2 + 160) & 8'hff);
      end

    idx = 0;
    for (g = 0; g < Groups; g++) begin
      for (r = 0; r < 3; r++)
        for (c = 0; c < CWords; c++) begin
          // Avalon-ST puts the first symbol in the HIGH bits.
          stream[idx] = '0;
          for (k = 0; k < 4; k++)
            stream[idx][8*(3-k) +: 8] = up[g*3 + r][c*4 + k];
          idx++;
        end
      for (r = 0; r < 3; r++)
        for (c = 0; c < CWords; c++) begin
          stream[idx] = '0;
          for (k = 0; k < 4; k++)
            stream[idx][8*(3-k) +: 8] = vp[g*3 + r][c*4 + k];
          idx++;
        end
      for (r = 0; r < 6; r++)
        for (c = 0; c < YWords; c++) begin
          stream[idx] = '0;
          for (k = 0; k < 4; k++)
            stream[idx][8*(3-k) +: 8] = yp[g*6 + r][c*4 + k];
          idx++;
        end
    end
    if (idx != Beats) begin
      $display("TEST FAIL: zbudowano %0d beatow, oczekiwano %0d", idx, Beats);
      $finish;
    end
  endfunction

  logic [31:0] status;
  int guard;

  initial begin
    build_frame();
    repeat (4) @(posedge clk);
    rst_n = 1;
    repeat (2) @(posedge clk);

    csr_read(ADDR_FPGA_CAPS, status);
    if (!status[8]) begin
      $display("TEST FAIL: FPGA_CAPS nie oglasza preprocesora (bit 8), caps=%08h", status);
      $finish;
    end
    $display("OK: FPGA_CAPS oglasza preprocesor wejscia (bit 8)");

    csr_write(ADDR_FRAME_SIZE, {16'(H), 16'(W)});
    csr_write(ADDR_EDGE_THRESH, 32'd64);

    // Table first, with the block still off, then base, then enable -- the
    // order the driver uses.
    csr_write(ADDR_PREPROC_CTRL, 32'd2);            // rewind pointer
    for (int i = 0; i < 9*255 + 1; i++)
      csr_write(ADDR_PREPROC_LUT, 32'(i / 9));      // identity-ish, value unchecked here
    csr_write(ADDR_PREPROC_BASE, 32'h0300_0000);
    csr_write(ADDR_PREPROC_CTRL, 32'd1);

    csr_read(ADDR_PREPROC_STAT, status);
    if (status[2]) begin
      $display("TEST FAIL: geom_mismatch przy zgodnym FRAME_SIZE (status=%08h)", status);
      $finish;
    end
    $display("OK: geometria zaakceptowana (%0dx%0d)", W, H);

    csr_write(ADDR_CONTROL, 32'd1);                  // enable
    repeat (2) @(posedge clk);

    // The frame. sop on the first beat, which is chroma -- that is the whole
    // point of the test.
    for (int i = 0; i < Beats; i++) begin
      ast_in_data  <= stream[i];
      ast_in_sop   <= (i == 0);
      ast_in_eop   <= (i == Beats-1);
      ast_in_valid <= 1'b1;
      @(posedge clk);
      guard = 0;
      while (!ast_in_ready) begin
        @(posedge clk);
        guard++;
        if (guard > 10000) begin
          $display("TEST FAIL: zator na beacie %0d (ast_in_ready nie wraca) -- to jest zakleszczenie frame_start", i);
          $finish;
        end
      end
    end
    ast_in_valid <= 1'b0;
    ast_in_sop   <= 1'b0;
    ast_in_eop   <= 1'b0;

    // Drain.
    repeat (200) @(posedge clk);

    if (pixels_taken != W*H) begin
      $display("TEST FAIL: rdzen pikselowy wzial %0d pikseli, oczekiwano %0d",
               pixels_taken, W*H);
      $finish;
    end
    $display("OK: rdzen pikselowy dostal caly kadr (%0d pikseli)", pixels_taken);

    if (out_words != OutW*OutH) begin
      $display("TEST FAIL: preprocesor wypuscil %0d slow, oczekiwano %0d",
               out_words, OutW*OutH);
      $finish;
    end
    if (out_sops != 1) begin
      $display("TEST FAIL: %0d znacznikow poczatku ramki, oczekiwano 1", out_sops);
      $finish;
    end
    $display("OK: preprocesor wypuscil %0dx%0d slow, jeden znacznik ramki", OutW, OutH);

    csr_read(ADDR_PREPROC_STAT, status);
    if (!status[1]) begin
      $display("TEST FAIL: wr_drained nie ustawione po ramce (status=%08h)", status);
      $finish;
    end
    $display("OK: wr_drained ustawione po ramce");

    $display("TEST PASS: preprocesor i rdzen pikselowy dziela strumien I420");
    $finish;
  end

  initial begin
    #20_000_000;
    $display("TEST FAIL: timeout");
    $finish;
  end

endmodule
