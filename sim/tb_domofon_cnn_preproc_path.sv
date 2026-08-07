// End-to-end check of the fabric side: I420 stream in, memory writes out.
//
// tb_domofon_cnn_preproc proves the datapath; this proves what actually
// reaches LPDDR4B. It reconstructs the buffer from the write requests --
// address and data, not just data -- because a correct pixel written to the
// wrong line is exactly the failure a data-only check cannot see.
`timescale 1ns/1ps

module tb_domofon_cnn_preproc_path;

  localparam int InW  = 192;
  localparam int InH  = 108;
  localparam int OutW = InW / 3;
  localparam int OutH = InH / 3;
  localparam int InBytes  = InW*InH + 2*(InW/2)*(InH/2);
  localparam int OutBytes = OutW * OutH * 4;
  localparam int Lines    = (OutW * OutH) / 8;
  localparam logic [31:0] BASE = 32'h0300_0100;

  logic clk_pix = 0, clk_axi = 0, rst_n = 0;
  always #5    clk_pix = ~clk_pix;   // 100 MHz
  always #1.61 clk_axi = ~clk_axi;   // ~310 MHz, deliberately unrelated

  logic frame_start = 0, cfg_enable = 1;
  logic lut_we = 0; logic [11:0] lut_addr = 0; logic signed [7:0] lut_data = 0;
  logic [31:0] s_data = 0; logic s_valid = 0; wire s_ready;

  wire [31:0] p_data; wire p_valid, p_sop, p_eop, p_busy; wire p_ready;

  domofon_cnn_preproc #(.InW(InW), .InH(InH), .OutW(OutW), .OutH(OutH)) u_pp (
    .clk(clk_pix), .rst_n(rst_n), .frame_start(frame_start), .cfg_enable(cfg_enable),
    .lut_we(lut_we), .lut_addr(lut_addr), .lut_data(lut_data),
    .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
    .m_data(p_data), .m_valid(p_valid), .m_ready(p_ready),
    .m_sop(p_sop), .m_eop(p_eop), .busy(p_busy)
  );

  wire req_valid, req_write, req_seq; wire [31:0] req_addr, req_wstrb;
  wire [255:0] req_wdata; logic req_ready = 1;

  domofon_cnn_preproc_writer #(.OutW(OutW), .OutH(OutH)) u_wr (
    .clk_pix(clk_pix), .rst_pix_n(rst_n),
    .s_data(p_data), .s_valid(p_valid), .s_ready(p_ready), .s_sop(p_sop),
    .clk_axi(clk_axi), .rst_axi_n(rst_n), .cfg_base(BASE),
    .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write),
    .req_addr(req_addr), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
    .req_seq_hint(req_seq), .resp_valid(1'b0), .resp_data(256'h0), .wr_idle(1'b1),
    .busy()
  );

  logic [7:0] mem     [0:OutBytes-1];
  logic       written [0:Lines-1];
  logic [7:0] lut_mem [0:2295];
  logic [7:0] in_mem  [0:InBytes-1];
  logic [7:0] exp_mem [0:OutBytes-1];
  int lines_seen;
  string vecdir;

  // Reconstruct the buffer from the requests, by address.
  always_ff @(posedge clk_axi) begin
    if (rst_n && req_valid && req_ready && req_write) begin
      automatic int idx = int'((req_addr - BASE) / 32);
      if (idx < 0 || idx >= Lines) begin
        $display("  ADRES POZA ZAKRESEM: %08x -> linia %0d", req_addr, idx);
      end else begin
        for (int b = 0; b < 32; b++) mem[idx*32 + b] = req_wdata[8*b +: 8];
        if (written[idx]) $display("  LINIA %0d ZAPISANA DWUKROTNIE", idx);
        written[idx] = 1'b1;
        lines_seen++;
      end
    end
  end

  task automatic load_lut();
    $readmemh({vecdir, "/quant_lut.hex"}, lut_mem);
    @(posedge clk_pix);
    for (int i = 0; i <= 2295; i++) begin
      lut_we <= 1'b1; lut_addr <= 12'(i); lut_data <= lut_mem[i];
      @(posedge clk_pix);
    end
    lut_we <= 1'b0; @(posedge clk_pix);
  endtask

  task automatic run(input string tag);
    int idx, errors;
    $readmemh({vecdir, "/", tag, "_in.hex"},  in_mem);
    $readmemh({vecdir, "/", tag, "_out.hex"}, exp_mem);
    for (int i = 0; i < Lines; i++) written[i] = 1'b0;
    lines_seen = 0;
    idx = 0;
    @(posedge clk_pix); frame_start <= 1'b1; @(posedge clk_pix); frame_start <= 1'b0;
    while (idx < InBytes) begin
      // First byte of the stream into the MOST significant lane, which is what
      // dma_read presents: Avalon-ST puts its first symbol in the high bits.
      s_data  <= {in_mem[idx], in_mem[idx+1], in_mem[idx+2], in_mem[idx+3]};
      s_valid <= 1'b1;
      @(posedge clk_pix);
      if (s_ready) idx += 4;
    end
    s_valid <= 1'b0;
    // Let the tail drain through the gather and the crossing.
    repeat (400) @(posedge clk_pix);

    errors = 0;
    for (int i = 0; i < Lines; i++) if (!written[i]) errors++;
    if (errors != 0) begin
      $display("FAIL[%s]: %0d linii nigdy nie zapisanych (widziano %0d z %0d)",
               tag, errors, lines_seen, Lines);
      return;
    end
    for (int i = 0; i < OutBytes; i++)
      if (mem[i] !== exp_mem[i]) begin
        if (errors < 8) $display("  ROZNICA bajt %0d: pamiec=%02x model=%02x", i, mem[i], exp_mem[i]);
        errors++;
      end
    if (errors != 0) $display("FAIL[%s]: %0d bajtow w pamieci rozni sie od modelu", tag, errors);
    else $display("PASS[%s]: %0d linii, pamiec == model co do bajtu", tag, Lines);
  endtask

  initial begin
    if (!$value$plusargs("vecdir=%s", vecdir)) begin $display("FAIL: brak +vecdir="); $finish; end
    repeat (10) @(posedge clk_pix);
    rst_n = 1;
    load_lut();
    run("realne"); run("szum"); run("skrajne");
    $display("KONIEC");
    $finish;
  end

  initial begin #80_000_000; $display("FAIL: timeout"); $finish; end

endmodule
