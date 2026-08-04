`timescale 1ns/1ps

module domofon_edge_stream_wrapper #(
  parameter int MAX_WIDTH = 2048
) (
  input  logic        clk,
  input  logic        rst_n,

  input  logic [15:0] cfg_width,
  input  logic [15:0] cfg_height,
  input  logic [15:0] cfg_face_x,
  input  logic [15:0] cfg_face_y,
  input  logic [15:0] cfg_face_w,
  input  logic [15:0] cfg_face_h,
  input  logic [15:0] cfg_light_x,
  input  logic [15:0] cfg_light_y,
  input  logic [15:0] cfg_light_w,
  input  logic [15:0] cfg_light_h,
  input  logic [15:0] cfg_edge_threshold,
  input  logic        cfg_bgr_order,

  input  logic        in_valid,
  output logic        in_ready,
  input  logic [23:0] in_data,
  input  logic        in_startofpacket,

  output logic        edge_valid,
  input  logic        edge_ready,
  output logic [7:0]  edge_data,
  output logic        edge_startofpacket,
  output logic        edge_endofpacket,

  output logic        frame_done,
  output logic [31:0] lap_count,
  output logic signed [63:0] lap_sum,
  output logic [63:0] lap_sumsq,
  output logic [31:0] light_count,
  output logic [63:0] light_sum,

  input  logic         cfg_hough_enable,
  input  logic         cfg_hough_mode_dump,
  input  logic [31:0]  cfg_hough_max_votes,
  output logic         ast_hough_valid,
  input  logic         ast_hough_ready,
  output logic [31:0]  ast_hough_data,
  output logic         ast_hough_startofpacket,
  output logic         ast_hough_endofpacket,
  output logic [31:0]  hough_hit_count,
  output logic [31:0]  hough_dropped_count
);
  logic accept_pixel;
  logic core_ready;
  logic core_gray_valid;
  logic [7:0] core_gray_value;
  logic core_filter_valid;
  logic [15:0] core_filter_x;
  logic [15:0] core_filter_y;
  logic [15:0] core_sobel_magnitude;
  logic core_edge_flag;
  logic signed [15:0] core_laplacian_value;
  logic core_frame_done;

  logic [7:0] pack_data;
  logic [2:0] pack_count;
  logic       pack_sop_pending;

  // edge_out is a 1-bit-per-pixel bitmap (8x smaller than the input stream)
  // that used to gate pixel intake directly through edge_ready: in_ready
  // depended on the downstream (dma_write, through two width adapters and
  // the F2SDRAM bridge) accepting *this* packed byte before the next batch
  // of 8 pixels could even be accepted. core_ready is hardwired below (see
  // domofon_pixel_core) -- the core has no need to stall -- so that
  // coupling only existed to avoid overrunning the AST output register.
  // Replaced with a BRAM FIFO: pixel intake now runs unthrottled
  // (in_ready = core_ready, i.e. always 1) and the tiny edge stream drains
  // from the FIFO independently, at whatever pace the write side manages,
  // without stalling the 32x-larger read/compute pipeline.
  //
  // Originally sized for one full 1920x1080 bitmap (262144 entries = 128
  // M20K); halved 2026-07-15 to make room for the Hough gen-2 accumulator
  // banks (fitter demanded 379/358 M20K device-wide). Half a frame of
  // slack is still ~30x more than needed: the producer emits at most 1
  // byte per 8 pixel-cycles (~12MB/s) while dma_write drains at a
  // measured ~380MB/s -- the FIFO only ever holds a burst backlog, the
  // full-frame sizing was belt-and-braces from the F2SDRAM-stall era
  // (since fixed, see dma-bottleneck-span-extender).
  // Halved twice now. Drain is 380MB/s against 12.5MB/s produced, so steady
  // -state occupancy is ~0 and the depth only has to cover the gap between
  // DMA descriptors; 32k entries is still ~32x the worst burst measured.
  // The second halving paid for YuNet's row buffers: the fitter needed 360
  // M20K against the device's 358, and this frees ~14 physical blocks.
  localparam int EDGE_FIFO_DEPTH = 32768;
  localparam int EDGE_FIFO_AW    = $clog2(EDGE_FIFO_DEPTH);

  logic [9:0] efifo_mem [0:EDGE_FIFO_DEPTH-1];
  logic [EDGE_FIFO_AW-1:0] efifo_wr_ptr, efifo_rd_ptr;
  logic [EDGE_FIFO_AW:0]   efifo_count;
  logic efifo_full, efifo_empty;
  logic efifo_push, efifo_rd_en;
  logic [9:0] efifo_din;

  logic byte_complete;
  logic [7:0] byte_data;
  logic byte_eop;

  assign efifo_full  = (efifo_count >= EDGE_FIFO_DEPTH);
  assign efifo_empty = (efifo_count == 0);

  assign in_ready = core_ready;
  assign accept_pixel = in_valid && in_ready;

  domofon_pixel_core #(
    .MAX_WIDTH(MAX_WIDTH)
  ) core (
    .clk(clk),
    .rst_n(rst_n),
    .cfg_width(cfg_width),
    .cfg_height(cfg_height),
    .cfg_face_x(cfg_face_x),
    .cfg_face_y(cfg_face_y),
    .cfg_face_w(cfg_face_w),
    .cfg_face_h(cfg_face_h),
    .cfg_light_x(cfg_light_x),
    .cfg_light_y(cfg_light_y),
    .cfg_light_w(cfg_light_w),
    .cfg_light_h(cfg_light_h),
    .cfg_edge_threshold(cfg_edge_threshold),
    .cfg_bgr_order(cfg_bgr_order),
    .frame_start(accept_pixel && in_startofpacket),
    .pixel_valid(accept_pixel),
    .pixel_c0(in_data[7:0]),
    .pixel_c1(in_data[15:8]),
    .pixel_c2(in_data[23:16]),
    .pixel_ready(core_ready),
    .gray_valid(core_gray_valid),
    .gray_value(core_gray_value),
    .filter_valid(core_filter_valid),
    .filter_x(core_filter_x),
    .filter_y(core_filter_y),
    .sobel_magnitude(core_sobel_magnitude),
    .edge_flag(core_edge_flag),
    .laplacian_value(core_laplacian_value),
    .frame_done(core_frame_done),
    .lap_count(lap_count),
    .lap_sum(lap_sum),
    .lap_sumsq(lap_sumsq),
    .light_count(light_count),
    .light_sum(light_sum)
  );

  domofon_hough_voter hough_voter (
    .clk(clk),
    .rst_n(rst_n),
    .frame_start(accept_pixel && in_startofpacket),
    .frame_done(core_frame_done),
    .cfg_enable(cfg_hough_enable),
    .cfg_mode_dump(cfg_hough_mode_dump),
    .cfg_max_votes(cfg_hough_max_votes),
    .filter_x(core_filter_x),
    .filter_y(core_filter_y),
    .edge_flag(core_edge_flag),
    .filter_valid(core_filter_valid),
    .ast_hough_valid(ast_hough_valid),
    .ast_hough_ready(ast_hough_ready),
    .ast_hough_data(ast_hough_data),
    .ast_hough_startofpacket(ast_hough_startofpacket),
    .ast_hough_endofpacket(ast_hough_endofpacket),
    .hit_count(hough_hit_count),
    .dropped_count(hough_dropped_count)
  );

  // Producer: pack 8 edge flags into a byte, push completed bytes (or a
  // final partial byte at frame_done) into the FIFO instead of driving the
  // AST output registers directly. Pixel intake (in_ready, above) no
  // longer depends on this in any way.
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      frame_done <= 1'b0;
      pack_data <= '0;
      pack_count <= '0;
      pack_sop_pending <= 1'b1;
      byte_complete <= 1'b0;
      byte_data <= '0;
      byte_eop <= 1'b0;
    end else begin
      frame_done <= 1'b0;
      byte_complete <= 1'b0;

      if (accept_pixel && in_startofpacket) begin
        pack_data <= '0;
        pack_count <= '0;
        pack_sop_pending <= 1'b1;
      end

      if (core_filter_valid) begin
        pack_data[pack_count] <= core_edge_flag;

        if (pack_count == 3'd7) begin
          byte_complete <= 1'b1;
          byte_data <= {core_edge_flag, pack_data[6:0]};
          byte_eop <= core_frame_done;
          pack_sop_pending <= 1'b0;
          pack_data <= '0;
          pack_count <= '0;
        end else if (core_frame_done) begin
          byte_complete <= 1'b1;
          byte_data <= pack_data | ((core_edge_flag ? 8'h01 : 8'h00) << pack_count);
          byte_eop <= 1'b1;
          pack_sop_pending <= 1'b0;
          pack_data <= '0;
          pack_count <= '0;
        end else begin
          pack_count <= pack_count + 3'd1;
        end
      end else if (core_frame_done && pack_count != 3'd0) begin
        byte_complete <= 1'b1;
        byte_data <= pack_data;
        byte_eop <= 1'b1;
        pack_sop_pending <= 1'b0;
        pack_data <= '0;
        pack_count <= '0;
      end

      if (core_frame_done) begin
        frame_done <= 1'b1;
      end
    end
  end

  // byte_complete/byte_data/byte_eop are registered one cycle behind the
  // pack_sop_pending update above, so latch the sop flag that was pending
  // *when this byte was formed*, not the (already-cleared) current value.
  logic byte_sop;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      byte_sop <= 1'b0;
    end else begin
      byte_sop <= pack_sop_pending;
    end
  end

  assign efifo_push = byte_complete && !efifo_full;
  assign efifo_din  = {byte_eop, byte_sop, byte_data};

  // Consumer: standard Avalon-ST FIFO read side, fully independent of the
  // producer/pixel-intake timing. The memory read is captured directly
  // into the edge_* output registers within a single always_ff (address
  // valid this cycle, data lands in the register next cycle) -- the
  // canonical synchronous-read-port pattern Quartus infers as M20K BRAM.
  // (An earlier version used a combinational `assign dout = mem[rd_ptr]`,
  // which for a 262144-deep array would not infer BRAM and would instead
  // try to build ~2.5Mbit of LUTRAM/registers -- fixed before synthesis.)
  assign efifo_rd_en = !efifo_empty && (!edge_valid || edge_ready);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      efifo_wr_ptr <= '0;
      efifo_rd_ptr <= '0;
      efifo_count  <= '0;
      edge_valid <= 1'b0;
      edge_data <= '0;
      edge_startofpacket <= 1'b0;
      edge_endofpacket <= 1'b0;
    end else begin
      if (efifo_push) begin
        efifo_mem[efifo_wr_ptr] <= efifo_din;
        efifo_wr_ptr <= efifo_wr_ptr + 1'b1;
      end

      if (efifo_rd_en) begin
        edge_valid <= 1'b1;
        {edge_endofpacket, edge_startofpacket, edge_data} <= efifo_mem[efifo_rd_ptr];
        efifo_rd_ptr <= efifo_rd_ptr + 1'b1;
      end else if (edge_valid && edge_ready) begin
        edge_valid <= 1'b0;
        edge_startofpacket <= 1'b0;
        edge_endofpacket <= 1'b0;
      end

      case ({efifo_push, efifo_rd_en})
        2'b10:   efifo_count <= efifo_count + 1'b1;
        2'b01:   efifo_count <= efifo_count - 1'b1;
        default: efifo_count <= efifo_count;
      endcase
    end
  end
endmodule
