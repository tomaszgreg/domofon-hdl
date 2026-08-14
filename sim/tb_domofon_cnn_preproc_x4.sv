// Self-checking testbench for domofon_cnn_preproc_x4.
//
// Byte-for-byte the 1-pixel module's bench with the DUT swapped: the ports
// are identical by design, and the feed task already holds each beat until
// s_ready, so it simply advances four times as fast. Same
// scripts/preproc_model.py vectors, same three frames -- which is the point.
// The claim being checked is that taking four pixels a clock changed the
// rate and nothing else.
//
// Checked against scripts/preproc_model.py rather than against a
// transcription of it: the model generates both the interleaved input and the
// expected int8 output, and is itself pinned to OpenCV bit for bit. So a pass
// here means the fabric produces exactly the detector input the host produces
// today -- which is the only claim worth making about this module.
//
// Three frames: a plausible one, uniform noise, and saturated data. The last
// two matter because the quantiser clamps and the colour conversion
// saturates, and those paths are not exercised by a normal picture.
`timescale 1ns/1ps

module tb_domofon_cnn_preproc_x4;

  localparam int InW    = 192;
  localparam int InH    = 108;
  localparam int OutW   = InW / 3;   // 64
  localparam int OutH   = InH / 3;   // 36
  localparam int InBytes  = InW*InH + 2*(InW/2)*(InH/2);
  localparam int OutWords = OutW * OutH;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic        frame_start = 0, cfg_enable = 1;
  logic        lut_we = 0;
  logic [11:0] lut_addr = 0;
  logic signed [7:0] lut_data = 0;
  logic [31:0] s_data = 0;
  logic        s_valid = 0;
  wire         s_ready;
  wire [31:0]  m_data;
  wire         m_valid, m_sop, m_eop, busy;
  logic        m_ready = 1;

  domofon_cnn_preproc_x4 #(.InW(InW), .InH(InH), .OutW(OutW), .OutH(OutH)) dut (
    .clk(clk), .rst_n(rst_n),
    .frame_start(frame_start), .cfg_enable(cfg_enable),
    .lut_we(lut_we), .lut_addr(lut_addr), .lut_data(lut_data),
    .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
    .m_data(m_data), .m_valid(m_valid), .m_ready(m_ready),
    .m_sop(m_sop), .m_eop(m_eop), .busy(busy)
  );

  logic [7:0] lut_mem [0:2295];
  logic [7:0] in_mem  [0:InBytes-1];
  logic [7:0] exp_mem [0:OutWords*4-1];

  int got_words, errors;
  string vecdir;

  task automatic load_lut();
    $readmemh({vecdir, "/quant_lut.hex"}, lut_mem);
    @(posedge clk);
    for (int i = 0; i <= 2295; i++) begin
      lut_we   <= 1'b1;
      lut_addr <= 12'(i);
      lut_data <= lut_mem[i];
      @(posedge clk);
    end
    lut_we <= 1'b0;
    @(posedge clk);
  endtask

  // Feeds the interleaved byte stream as 32-bit beats, holding each until the
  // DUT takes it. Luma beats are held four clocks by construction -- the DUT
  // consumes one pixel per clock because the pixel core beside it does.
  task automatic feed(input string tag);
    int idx;
    $readmemh({vecdir, "/", tag, "_in.hex"}, in_mem);
    idx = 0;
    @(posedge clk);
    frame_start <= 1'b1;
    @(posedge clk);
    frame_start <= 1'b0;
    while (idx < InBytes) begin
      // First byte of the stream into the MOST significant lane, which is what
      // dma_read presents: Avalon-ST puts its first symbol in the high bits.
      // Unlike the 1-pixel bench a luma beat is taken in one clock, not four.
      s_data  <= {in_mem[idx], in_mem[idx+1], in_mem[idx+2], in_mem[idx+3]};
      s_valid <= 1'b1;
      @(posedge clk);
      if (s_ready) idx += 4;
    end
    s_valid <= 1'b0;
  endtask

  // Collector: every accepted word is four output bytes, in order.
  always_ff @(posedge clk) begin
    if (rst_n && m_valid && m_ready) begin
      for (int b = 0; b < 4; b++) begin
        if (m_data[8*b +: 8] !== exp_mem[got_words*4 + b]) begin
          if (errors < 10)
            $display("  ROZNICA slowo %0d bajt %0d: dut=%02x model=%02x",
                     got_words, b, m_data[8*b +: 8], exp_mem[got_words*4 + b]);
          errors++;
        end
      end
      got_words++;
    end
  end

  task automatic run_frame(input string tag);
    $readmemh({vecdir, "/", tag, "_out.hex"}, exp_mem);
    got_words = 0;
    errors    = 0;
    fork
      feed(tag);
      begin
        wait (got_words == OutWords);
      end
    join
    repeat (20) @(posedge clk);
    if (got_words != OutWords)
      $display("FAIL[%s]: %0d slow, oczekiwano %0d", tag, got_words, OutWords);
    else if (errors != 0)
      $display("FAIL[%s]: %0d bajtow rozni sie od modelu", tag, errors);
    else
      $display("PASS[%s]: %0d slow, wyjscie == model co do bajtu", tag, got_words);
  endtask

  initial begin
    if (!$value$plusargs("vecdir=%s", vecdir)) begin
      $display("FAIL: brak +vecdir=");
      $finish;
    end
    repeat (5) @(posedge clk);
    rst_n = 1;
    load_lut();
    run_frame("realne");
    run_frame("szum");
    run_frame("skrajne");
    $display("KONIEC");
    $finish;
  end

  initial begin
    #50_000_000;
    $display("FAIL: timeout testbencha");
    $finish;
  end

endmodule
