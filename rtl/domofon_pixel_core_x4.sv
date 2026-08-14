`timescale 1ns/1ps

import preproc_pkg::*;

// domofon_pixel_core_x4 -- domofon_pixel_core taking FOUR pixels per clock.
//
// The 1-pixel core is the other half of the stream's rate limit. The
// pre-processor beside it now takes a whole 32-bit beat per clock
// (domofon_cnn_preproc_x4), but the beat is only released when both blocks
// are done with it -- domofon_edge_accel_mm holds it the four clocks this
// core needs to walk four pixels -- so widening one without the other changes
// nothing at all. Four is the beat width: the stream was always 32 bits and
// the narrowness was only ever in here.
//
// Four rather than two: at 100MHz four pixels per clock asks 400MB/s of the
// read DMA against ~380MB/s measured, so the core stops being the limit and
// the DMA becomes it -- which is the right place for the limit to sit. Two
// would leave the core the binding constraint at 200MB/s.
//
// SHAPE OF THE CHANGE
//
// Per clock the core takes pixels x..x+3 (x a multiple of 4) and emits the
// four filter results centred on x-1, x, x+1 and x+2. Those centres need
// source columns x-2..x+3, six per row:
//
//   from the previous quad   x-2, x-1        (its two high bytes)
//   from the incoming quad   x, x+1, x+2, x+3
//
// so the line buffers hold QUADS: 32 bits wide, a quarter as deep, indexed by
// x>>2. Same total bits as the 1-pixel core's two 8-bit buffers.
//
// The centre sequence is the 1-pixel core's. That one emits centres
// 1..width-2. This one at x=0 can only emit centres 1 and 2 -- centres -1 and
// 0 do not exist -- so lanes 0 and 1 are gated off on the first quad of each
// row and every quad after that emits all four. The count comes out exact:
// 2 + 4*(width/4 - 1) = width - 2. That is checked by the differential
// testbench rather than asserted here.
//
// Requires cfg_width divisible by 4. 1920 and 640 both are; the 1-pixel core
// has no such constraint and the x2 version needed only evenness, so this is
// the one place where widening costs generality.

module domofon_pixel_core_x4 #(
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
  input  logic [31:0] cfg_edge_threshold,

  input  logic        frame_start,
  input  logic        pixel_valid,
  // four luma bytes: [8*i +: 8] is pixel x+i
  input  logic [31:0] pixel_gray4,
  output logic        pixel_ready,

  output logic        gray_valid,
  output logic [31:0] gray_value4,

  // lane j carries centre x-1+j. Lanes are asserted independently -- only
  // the first quad of a row ever has some low -- and the consumer takes them
  // in index order to keep the raster order the 1-pixel core produced.
  output logic [3:0]  filter_valid,
  output logic [15:0] filter_x   [4],
  output logic [15:0] filter_y   [4],
  output logic [15:0] sobel_magnitude [4],
  output logic [3:0]  edge_flag,
  output logic signed [15:0] laplacian_value [4],

  output logic        frame_done,
  output logic [31:0] lap_count,
  output logic signed [63:0] lap_sum,
  output logic [63:0] lap_sumsq,
  output logic [31:0] light_count,
  output logic [63:0] light_sum
);

  localparam int QUARTER_WIDTH = MAX_WIDTH / 4;

  logic [15:0] x;   // column of the FIRST pixel of the quad, multiple of 4
  logic [15:0] y;

  // quads, indexed by x>>2
  logic [31:0] line_even [0:QUARTER_WIDTH-1];
  logic [31:0] line_odd  [0:QUARTER_WIDTH-1];

  // the quad read this cycle and the one read last cycle, per source row
  logic [31:0] prev_row_quad,  prev_row_quad_d;
  logic [31:0] prev2_row_quad, prev2_row_quad_d;
  logic [31:0] cur_row_quad_d;

  logic [31:0] gray_next4;

  assign pixel_ready = 1'b1;

  // ------------------------------------------------------------------
  // window formation: six columns per row, four 3x3 windows out of them
  // ------------------------------------------------------------------
  // per row: c0 = x-2, c1 = x-1 (previous quad), c2..c5 = x..x+3 (this one)
  logic [7:0] r0c0, r0c1, r0c2, r0c3, r0c4, r0c5;   // row y-2
  logic [7:0] r1c0, r1c1, r1c2, r1c3, r1c4, r1c5;   // row y-1
  logic [7:0] r2c0, r2c1, r2c2, r2c3, r2c4, r2c5;   // row y

  logic [15:0] center_x [4];
  logic [15:0] center_y;
  logic        face_hit  [4];
  logic        light_hit [4];

  always_comb begin
    gray_next4 = pixel_gray4;

    r0c0 = prev2_row_quad_d[23:16];
    r0c1 = prev2_row_quad_d[31:24];
    r0c2 = prev2_row_quad[7:0];
    r0c3 = prev2_row_quad[15:8];
    r0c4 = prev2_row_quad[23:16];
    r0c5 = prev2_row_quad[31:24];

    r1c0 = prev_row_quad_d[23:16];
    r1c1 = prev_row_quad_d[31:24];
    r1c2 = prev_row_quad[7:0];
    r1c3 = prev_row_quad[15:8];
    r1c4 = prev_row_quad[23:16];
    r1c5 = prev_row_quad[31:24];

    r2c0 = cur_row_quad_d[23:16];
    r2c1 = cur_row_quad_d[31:24];
    r2c2 = gray_next4[7:0];
    r2c3 = gray_next4[15:8];
    r2c4 = gray_next4[23:16];
    r2c5 = gray_next4[31:24];

    center_y = y - 16'd1;
    for (int j = 0; j < 4; j++) begin
      center_x[j] = x + 16'(j) - 16'd1;
      face_hit[j]  = in_rect(center_x[j], center_y,
                             cfg_face_x, cfg_face_y, cfg_face_w, cfg_face_h);
      light_hit[j] = in_rect(x + 16'(j), y,
                             cfg_light_x, cfg_light_y, cfg_light_w, cfg_light_h);
    end
  end

  logic [13:0] f_sobel [4];
  logic [3:0]  f_edge;
  logic signed [13:0] f_lap [4];
  logic [27:0] f_lapsq [4];

  // lane 0: centre x-1, columns x-2..x
  domofon_pixel_filter u_f0 (
    .w00(r0c0), .w01(r0c1), .w02(r0c2),
    .w10(r1c0), .w11(r1c1), .w12(r1c2),
    .w20(r2c0), .w21(r2c1), .w22(r2c2),
    .cfg_edge_threshold(cfg_edge_threshold),
    .sobel_sum(f_sobel[0]), .edge_flag(f_edge[0]),
    .lap(f_lap[0]), .lap_square(f_lapsq[0])
  );

  // lane 1: centre x, columns x-1..x+1
  domofon_pixel_filter u_f1 (
    .w00(r0c1), .w01(r0c2), .w02(r0c3),
    .w10(r1c1), .w11(r1c2), .w12(r1c3),
    .w20(r2c1), .w21(r2c2), .w22(r2c3),
    .cfg_edge_threshold(cfg_edge_threshold),
    .sobel_sum(f_sobel[1]), .edge_flag(f_edge[1]),
    .lap(f_lap[1]), .lap_square(f_lapsq[1])
  );

  // lane 2: centre x+1, columns x..x+2
  domofon_pixel_filter u_f2 (
    .w00(r0c2), .w01(r0c3), .w02(r0c4),
    .w10(r1c2), .w11(r1c3), .w12(r1c4),
    .w20(r2c2), .w21(r2c3), .w22(r2c4),
    .cfg_edge_threshold(cfg_edge_threshold),
    .sobel_sum(f_sobel[2]), .edge_flag(f_edge[2]),
    .lap(f_lap[2]), .lap_square(f_lapsq[2])
  );

  // lane 3: centre x+2, columns x+1..x+3
  domofon_pixel_filter u_f3 (
    .w00(r0c3), .w01(r0c4), .w02(r0c5),
    .w10(r1c3), .w11(r1c4), .w12(r1c5),
    .w20(r2c3), .w21(r2c4), .w22(r2c5),
    .cfg_edge_threshold(cfg_edge_threshold),
    .sobel_sum(f_sobel[3]), .edge_flag(f_edge[3]),
    .lap(f_lap[3]), .lap_square(f_lapsq[3])
  );

  // ------------------------------------------------------------------
  // accumulator contributions: 0..4 pixels per cycle, one stage LATER
  // ------------------------------------------------------------------
  // Four lanes made this the critical path and by a long way. Measured on the
  // standalone project: the 1-pixel core reaches 111.02 MHz, this one first
  // came out at 58.17, with the worst path running from a line-buffer output
  // register through the window, the whole filter including the laplacian
  // SQUARE, a four-way sum of those squares and finally a 64-bit accumulate
  // -- 14 levels of logic and 17.2ns of data delay in one cycle. The 1-pixel
  // core walks the same chain with one square and one add and clears 100MHz;
  // four of them do not.
  //
  // So the accumulate moves behind the register that already exists for the
  // filter outputs: stage 1 is the filter, stage 2 sums and accumulates.
  // The lane's own results are registered anyway (they are outputs), so this
  // costs only the hit flags and the squares in flip-flops.
  //
  // frame_done moves with it, one cycle later than the last filter result,
  // so that "frame_done" keeps meaning "the statistics are final". In the
  // 1-pixel core it coincides with the last filter_valid; here it lands in
  // the cycle after, which is the case the wrapper's byte packer already
  // handles (its `else if (core_frame_done && pack_count != 0)` branch).
  logic        row_ok;
  logic [3:0]  lane_ok;

  always_comb begin
    row_ok = (y >= 16'd2);
    // Centres -1 and 0 do not exist, so the first quad of a row carries only
    // lanes 2 and 3. Every later quad carries all four; with a width that is
    // a multiple of four the last centre is exactly width-2, so there is no
    // gating at the right-hand edge.
    for (int j = 0; j < 4; j++)
      lane_ok[j] = row_ok && ((x != 16'd0) || (j >= 2));
  end

  // ---- stage 1 registers, beside the filter outputs --------------------
  logic [3:0]  s1_face, s1_light, s1_valid;
  logic [27:0] s1_lapsq [4];
  logic [7:0]  s1_gray  [4];
  logic        s1_take, s1_sop, s1_last;

  // ---- stage 2: the sums, now on registered inputs ---------------------
  logic [2:0]  light_n;
  logic [9:0]  light_add;
  logic [2:0]  lap_n;
  logic signed [15:0] lap_add;
  logic [29:0] lapsq_add;

  always_comb begin
    light_n = 3'd0;
    light_add = 10'd0;
    for (int j = 0; j < 4; j++) begin
      if (s1_light[j]) begin
        light_n   = light_n + 3'd1;
        light_add = light_add + {2'b0, s1_gray[j]};
      end
    end

    lap_n = 3'd0;
    lap_add = 16'sd0;
    lapsq_add = 30'd0;
    for (int j = 0; j < 4; j++) begin
      if (s1_valid[j] && s1_face[j]) begin
        lap_n     = lap_n + 3'd1;
        lap_add   = lap_add + 16'($signed(laplacian_value[j]));
        lapsq_add = lapsq_add + {2'b0, s1_lapsq[j]};
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      x <= '0;
      y <= '0;
      gray_valid <= 1'b0;
      gray_value4 <= '0;
      filter_valid <= 4'b0000;
      edge_flag <= 4'b0000;
      frame_done <= 1'b0;
      lap_count <= '0;
      lap_sum <= '0;
      lap_sumsq <= '0;
      light_count <= '0;
      light_sum <= '0;
      prev_row_quad_d <= '0;
      prev2_row_quad_d <= '0;
      cur_row_quad_d <= '0;
      for (int i = 0; i < 4; i++) begin
        filter_x[i] <= '0;
        filter_y[i] <= '0;
        sobel_magnitude[i] <= '0;
        laplacian_value[i] <= '0;
      end
    end else begin
      frame_done <= 1'b0;
      gray_valid <= 1'b0;
      filter_valid <= 4'b0000;
      s1_valid <= 4'b0000;
      s1_take  <= 1'b0;
      s1_sop   <= 1'b0;
      s1_last  <= 1'b0;

      if (frame_start) begin
        x <= '0;
        y <= '0;
        prev_row_quad_d <= '0;
        prev2_row_quad_d <= '0;
        cur_row_quad_d <= '0;
      end

      // ---- stage 1: window, filters, and everything stage 2 will need ----
      if (pixel_valid && pixel_ready) begin
        gray_valid  <= 1'b1;
        gray_value4 <= gray_next4;

        if (y[0]) line_odd [x[15:2]] <= gray_next4;
        else      line_even[x[15:2]] <= gray_next4;

        // carry this cycle's quads into the "x-4" slots for the next one
        prev_row_quad_d  <= prev_row_quad;
        prev2_row_quad_d <= prev2_row_quad;
        cur_row_quad_d   <= gray_next4;

        s1_take <= 1'b1;
        s1_sop  <= frame_start;
        for (int j = 0; j < 4; j++) begin
          s1_light[j] <= light_hit[j];
          s1_gray[j]  <= gray_next4[8*j +: 8];
        end

        if (row_ok) begin
          filter_valid <= lane_ok;
          s1_valid     <= lane_ok;
          for (int j = 0; j < 4; j++) begin
            filter_x[j] <= center_x[j];
            filter_y[j] <= center_y;
            sobel_magnitude[j] <= {2'b00, f_sobel[j]};
            laplacian_value[j] <= {{2{f_lap[j][13]}}, f_lap[j]};
            s1_face[j]  <= face_hit[j];
            s1_lapsq[j] <= f_lapsq[j];
          end
          edge_flag <= f_edge & lane_ok;
        end

        if (x + 16'd4 >= cfg_width) begin
          x <= '0;
          // a new row starts with no left neighbours, exactly as the
          // 1-pixel core's shift registers hold stale data it never uses
          // (lane_ok gates the first quad's low lanes)
          cur_row_quad_d <= '0;
          if (y + 16'd1 >= cfg_height) begin
            y <= '0;
            s1_last <= 1'b1;
          end else begin
            y <= y + 16'd1;
          end
        end else begin
          x <= x + 16'd4;
        end
      end

      // ---- stage 2: the sums and the 64-bit accumulates ------------------
      if (s1_take) begin
        if (light_n != 3'd0) begin
          light_count <= light_count + {29'd0, light_n};
          light_sum   <= light_sum + {54'd0, light_add};
        end
        if (lap_n != 3'd0) begin
          lap_count  <= lap_count + {29'd0, lap_n};
          lap_sum    <= lap_sum + {{48{lap_add[15]}}, lap_add};
          lap_sumsq  <= lap_sumsq + {34'd0, lapsq_add};
        end
      end

      // The accumulator clear sits AFTER the accumulate on purpose. The
      // 1-pixel core clears and accumulates on the same edge and needs a
      // load-first special case to stop the clear being overridden; here the
      // two are a cycle apart in the normal case, and back to back frames are
      // the only way they can collide. Giving the clear the last word means a
      // new frame can never inherit the previous one's sums -- the safe side
      // of that collision.
      if (frame_start) begin
        lap_count <= '0;
        lap_sum <= '0;
        lap_sumsq <= '0;
        light_count <= '0;
        light_sum <= '0;
      end

      // One cycle behind the last filter result, so it still means "the
      // statistics are final".
      if (s1_last) frame_done <= 1'b1;
    end
  end

  // Buffer reads are combinational on the CURRENT x, matching the 1-pixel
  // core where prev_row_gray/prev2_row_gray are read in the same always_comb
  // that forms the window.
  always_comb begin
    if (y[0]) begin
      prev_row_quad  = line_even[x[15:2]];
      prev2_row_quad = line_odd [x[15:2]];
    end else begin
      prev_row_quad  = line_odd [x[15:2]];
      prev2_row_quad = line_even[x[15:2]];
    end
  end

endmodule
