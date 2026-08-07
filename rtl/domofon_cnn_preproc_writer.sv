// Output path for domofon_cnn_preproc: gathers its 32-bit pixels into the
// 256-bit lines the memory port takes, and hands them across to clk_axi.
//
// The crossing is domofon_cnn_mem_cdc, which already exists and is verified
// -- it is the same shape this needs, a memory-port client on one clock
// presented on another. Its write path pays a toggle handshake per beat,
// which its own comment calls low volume; here it is 28800 beats a frame,
// so the arithmetic is worth writing down. The pre-processor emits one pixel
// every three clocks and eight pixels make a line, so a line arrives every 24
// clk_pix cycles against roughly ten the handshake needs. It fits, and it
// fits by more than a factor of two rather than by a hair.
//
// Only the 360 real rows are written. The 24 rows of letterbox padding below
// them are zero and stay zero: the host writes them once when it sets the
// buffer up, and nothing here ever addresses them.
module domofon_cnn_preproc_writer #(
    parameter int OutW = 640,
    parameter int OutH = 360
) (
    input  logic         clk_pix,
    input  logic         rst_pix_n,

    input  logic [31:0]  s_data,
    input  logic         s_valid,
    output logic         s_ready,
    input  logic         s_sop,

    input  logic         clk_axi,
    input  logic         rst_axi_n,

    // Where the engine expects the compact input: YunetBufIn + CNNCompactOff.
    input  logic [31:0]  cfg_base,

    output logic         req_valid,
    input  logic         req_ready,
    output logic         req_write,
    output logic [31:0]  req_addr,
    output logic [255:0] req_wdata,
    output logic [31:0]  req_wstrb,
    output logic         req_seq_hint,
    input  logic         resp_valid,
    input  logic [255:0] resp_data,
    input  logic         wr_idle,

    output logic         busy,
    // "Everything this block produced is in memory", on clk_pix. busy alone
    // is not that claim: it drops as soon as the last line handshakes into
    // the crossing, with the AXI write still in flight. wr_idle is the
    // adapter's, arriving here 2FF-synchronized by the same CDC that carries
    // the data.
    output logic         drained
);

  localparam int Lines = (OutW * OutH) / 8;   // 8 pixels of 4 bytes per line

  // ---- clk_pix: gather eight pixels into a line -------------------------
  logic [255:0] line;
  logic [2:0]   fill;
  logic [$clog2(Lines)-1:0] line_idx;

  logic         c_req_valid;
  wire          c_req_ready;
  logic [31:0]  c_req_addr;
  logic [255:0] c_req_wdata;
  wire          cdc_wr_idle;   // u_cdc below; declared here for `drained`

  // Backpressure is per line, not per pixel: the gather accepts seven pixels
  // freely and only stalls on the eighth, which is the one that would
  // overwrite a line still waiting to cross.
  assign s_ready = !(c_req_valid && !c_req_ready) || (fill != 3'd7);

  always_ff @(posedge clk_pix or negedge rst_pix_n) begin
    if (!rst_pix_n) begin
      fill <= '0; line <= '0; line_idx <= '0;
      c_req_valid <= 1'b0; c_req_addr <= '0; c_req_wdata <= '0;
    end else begin
      if (c_req_valid && c_req_ready) c_req_valid <= 1'b0;

      if (s_valid && s_ready) begin
        if (s_sop) begin
          // A new frame restarts the address; nothing carries over, so a
          // dropped or short frame cannot walk the write pointer forward.
          line_idx <= '0;
          fill     <= 3'd1;
          line     <= {224'h0, s_data};
        end else begin
          line[32*fill +: 32] <= s_data;
          fill <= fill + 3'd1;
          if (fill == 3'd7) begin
            c_req_wdata <= {s_data, line[223:0]};
            c_req_addr  <= cfg_base + 32'(line_idx) * 32'd32;
            c_req_valid <= 1'b1;
            line_idx    <= (line_idx == Lines[$clog2(Lines)-1:0] - 1) ? '0 : line_idx + 1'b1;
          end
        end
      end
    end
  end

  assign busy    = c_req_valid || (fill != 3'd0);
  assign drained = !busy && cdc_wr_idle;

  // ---- crossing ---------------------------------------------------------
  // Write-only client: resp_valid and resp_data are unused, and seq_hint is
  // low because the bulk-prefetch path in the bridge is a read optimisation.
  domofon_cnn_mem_cdc u_cdc (
      .clk_cnn(clk_pix), .rst_cnn_n(rst_pix_n),
      .eng_req_valid(c_req_valid), .eng_req_ready(c_req_ready),
      .eng_req_write(1'b1), .eng_req_addr(c_req_addr),
      .eng_req_wdata(c_req_wdata), .eng_req_wstrb(32'hffff_ffff),
      .eng_req_seq_hint(1'b0),
      .eng_resp_valid(), .eng_resp_data(), .eng_mem_wr_idle(cdc_wr_idle),

      .clk_axi(clk_axi), .rst_axi_n(rst_axi_n),
      .axi_req_valid(req_valid), .axi_req_ready(req_ready),
      .axi_req_write(req_write), .axi_req_addr(req_addr),
      .axi_req_wdata(req_wdata), .axi_req_wstrb(req_wstrb),
      .axi_req_seq_hint(req_seq_hint),
      .axi_resp_valid(resp_valid), .axi_resp_data(resp_data),
      .axi_wr_idle(wr_idle)
  );

endmodule
