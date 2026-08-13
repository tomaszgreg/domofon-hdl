`timescale 1ns/1ps

import preproc_pkg::*;

// domofon_pixel_core_x2 -- domofon_pixel_core taking TWO pixels per clock.
//
// The 1-pixel core has a hard floor: 1920x1080 at one pixel per clock is
// 20.7ms at 100MHz, and the phone check waits 21.7ms of its 28.4ms for
// exactly that. Only 3.6% of pixels are edges (74,664 of 2,073,600), so the
// other 96.4% of cycles are spent scanning past pixels that will be
// discarded. The input stream is already 32 bits wide -- four pixels per
// Avalon-ST beat, unpacked one per cycle -- so the width was never in the
// data path, only in this core.
//
// Two rather than four: at 100MHz four pixels per clock needs 400MB/s from
// the read DMA, which measures ~380MB/s, so the fourth would be wasted. Two
// needs 200MB/s with room to spare, and costs half the duplicated
// arithmetic against an ALM budget already at 91%.
//
// SHAPE OF THE CHANGE
//
// Per cycle the core takes pixels x and x+1 (x always even) and emits the
// filter results centred on x-1 and x. Centre x-1 needs source columns
// x-2..x, centre x needs x-1..x+1, so four consecutive columns per row:
//
//   row y   (current)  the incoming pair, plus the pair from last cycle
//   row y-1, y-2       from the line buffers
//
// The line buffers therefore hold PAIRS: 16 bits wide, half as deep, indexed
// by x>>1. One read gives columns x and x+1; keeping the previous read gives
// x-2 and x-1. Same total bits as the 1-pixel core's two 8-bit buffers.
//
// The centre sequence is identical to the 1-pixel core's. That one emits
// centre x-1 as x runs 2..width-1, i.e. centres 1..width-2. This one at
// x=2 emits centres 1 and 2, at x=4 emits 3 and 4, and at x=width-2 emits
// width-3 and width-2. Same set, same order -- which is what the
// differential testbench checks rather than assumes.
//
// Requires an even cfg_width. Every geometry this design runs (1920, 640)
// is even; an odd width would drop its last column.

module domofon_pixel_core_x2 #(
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
  // two luma bytes: [7:0] is pixel x, [15:8] is pixel x+1
  input  logic [15:0] pixel_gray2,
  output logic        pixel_ready,

  output logic        gray_valid,
  output logic [15:0] gray_value2,

  // lane 0 carries centre x-1, lane 1 carries centre x. Both are asserted
  // together; the consumer takes lane 0 first to keep the raster order the
  // 1-pixel core produced.
  output logic [1:0]  filter_valid,
  output logic [15:0] filter_x   [2],
  output logic [15:0] filter_y   [2],
  output logic [15:0] sobel_magnitude [2],
  output logic [1:0]  edge_flag,
  output logic signed [15:0] laplacian_value [2],

  output logic        frame_done,
  output logic [31:0] lap_count,
  output logic signed [63:0] lap_sum,
  output logic [63:0] lap_sumsq,
  output logic [31:0] light_count,
  output logic [63:0] light_sum
);

  localparam int HALF_WIDTH = MAX_WIDTH / 2;

  logic [15:0] x;   // column of the FIRST pixel of the pair, always even
  logic [15:0] y;

  // pairs, indexed by x>>1
  logic [15:0] line_even [0:HALF_WIDTH-1];
  logic [15:0] line_odd  [0:HALF_WIDTH-1];

  // the pair read this cycle, and the one read last cycle, per source row
  logic [15:0] prev_row_pair,  prev_row_pair_d;
  logic [15:0] prev2_row_pair, prev2_row_pair_d;
  // the current row's previous pair, the equivalent of row2_s1/s2
  logic [15:0] cur_row_pair_d;

  logic [15:0] gray_next2;

  assign pixel_ready = 1'b1;

  // ------------------------------------------------------------------
  // window formation: four columns per row, two 3x3 windows out of them
  // ------------------------------------------------------------------
  // column naming, per row: c0 = x-2, c1 = x-1, c2 = x, c3 = x+1
  logic [7:0] r0c0, r0c1, r0c2, r0c3;   // row y-2
  logic [7:0] r1c0, r1c1, r1c2, r1c3;   // row y-1
  logic [7:0] r2c0, r2c1, r2c2, r2c3;   // row y

  logic [15:0] center_x0, center_x1, center_y;
  logic face_hit0, face_hit1, light_hit0, light_hit1;

  always_comb begin
    gray_next2 = pixel_gray2;

    // the pair the buffers hold for this x, and the pair from x-2
    r0c0 = prev2_row_pair_d[7:0];
    r0c1 = prev2_row_pair_d[15:8];
    r0c2 = prev2_row_pair[7:0];
    r0c3 = prev2_row_pair[15:8];

    r1c0 = prev_row_pair_d[7:0];
    r1c1 = prev_row_pair_d[15:8];
    r1c2 = prev_row_pair[7:0];
    r1c3 = prev_row_pair[15:8];

    r2c0 = cur_row_pair_d[7:0];
    r2c1 = cur_row_pair_d[15:8];
    r2c2 = gray_next2[7:0];
    r2c3 = gray_next2[15:8];

    center_x0 = x - 16'd1;
    center_x1 = x;
    center_y  = y - 16'd1;

    face_hit0 = in_rect(center_x0, center_y, cfg_face_x, cfg_face_y, cfg_face_w, cfg_face_h);
    face_hit1 = in_rect(center_x1, center_y, cfg_face_x, cfg_face_y, cfg_face_w, cfg_face_h);
    light_hit0 = in_rect(x,            y, cfg_light_x, cfg_light_y, cfg_light_w, cfg_light_h);
    light_hit1 = in_rect(x + 16'd1,    y, cfg_light_x, cfg_light_y, cfg_light_w, cfg_light_h);
  end

  // lane 0: centre x-1, columns x-2..x
  // lane 1: centre x,   columns x-1..x+1
  logic [13:0] f_sobel [2];
  logic [1:0]  f_edge;
  logic signed [13:0] f_lap [2];
  logic [27:0] f_lapsq [2];

  domofon_pixel_filter u_f0 (
    .w00(r0c0), .w01(r0c1), .w02(r0c2),
    .w10(r1c0), .w11(r1c1), .w12(r1c2),
    .w20(r2c0), .w21(r2c1), .w22(r2c2),
    .cfg_edge_threshold(cfg_edge_threshold),
    .sobel_sum(f_sobel[0]), .edge_flag(f_edge[0]),
    .lap(f_lap[0]), .lap_square(f_lapsq[0])
  );

  domofon_pixel_filter u_f1 (
    .w00(r0c1), .w01(r0c2), .w02(r0c3),
    .w10(r1c1), .w11(r1c2), .w12(r1c3),
    .w20(r2c1), .w21(r2c2), .w22(r2c3),
    .cfg_edge_threshold(cfg_edge_threshold),
    .sobel_sum(f_sobel[1]), .edge_flag(f_edge[1]),
    .lap(f_lap[1]), .lap_square(f_lapsq[1])
  );

  // ------------------------------------------------------------------
  // accumulator contributions: 0, 1 or 2 pixels per cycle
  // ------------------------------------------------------------------
  logic [1:0]  light_n;
  logic [8:0]  light_add;
  logic [1:0]  lap_n;
  logic signed [14:0] lap_add;
  logic [28:0] lapsq_add;
  logic        win_ok;

  always_comb begin
    win_ok = (x >= 16'd2) && (y >= 16'd2);

    light_n   = {1'b0, light_hit0} + {1'b0, light_hit1};
    light_add = (light_hit0 ? {1'b0, gray_next2[7:0]}  : 9'd0)
              + (light_hit1 ? {1'b0, gray_next2[15:8]} : 9'd0);

    lap_n = win_ok ? ({1'b0, face_hit0} + {1'b0, face_hit1}) : 2'd0;
    lap_add = (win_ok && face_hit0 ? 15'($signed(f_lap[0])) : 15'sd0)
            + (win_ok && face_hit1 ? 15'($signed(f_lap[1])) : 15'sd0);
    lapsq_add = (win_ok && face_hit0 ? {1'b0, f_lapsq[0]} : 29'd0)
              + (win_ok && face_hit1 ? {1'b0, f_lapsq[1]} : 29'd0);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      x <= '0;
      y <= '0;
      gray_valid <= 1'b0;
      gray_value2 <= '0;
      filter_valid <= 2'b00;
      edge_flag <= 2'b00;
      frame_done <= 1'b0;
      lap_count <= '0;
      lap_sum <= '0;
      lap_sumsq <= '0;
      light_count <= '0;
      light_sum <= '0;
      prev_row_pair_d <= '0;
      prev2_row_pair_d <= '0;
      cur_row_pair_d <= '0;
      for (int i = 0; i < 2; i++) begin
        filter_x[i] <= '0;
        filter_y[i] <= '0;
        sobel_magnitude[i] <= '0;
        laplacian_value[i] <= '0;
      end
    end else begin
      frame_done <= 1'b0;
      gray_valid <= 1'b0;
      filter_valid <= 2'b00;

      if (frame_start) begin
        x <= '0;
        y <= '0;
        lap_count <= '0;
        lap_sum <= '0;
        lap_sumsq <= '0;
        light_count <= '0;
        light_sum <= '0;
        prev_row_pair_d <= '0;
        prev2_row_pair_d <= '0;
        cur_row_pair_d <= '0;
      end

      if (pixel_valid && pixel_ready) begin
        gray_valid  <= 1'b1;
        gray_value2 <= gray_next2;

        if (y[0]) line_odd [x[15:1]] <= gray_next2;
        else      line_even[x[15:1]] <= gray_next2;

        // carry this cycle's pairs into the "x-2" slots for the next one
        prev_row_pair_d  <= prev_row_pair;
        prev2_row_pair_d <= prev2_row_pair;
        cur_row_pair_d   <= gray_next2;

        if (light_n != 2'd0) begin
          // Load-first on SOP for the same reason the 1-pixel core does it:
          // frame_start arrives on the cycle the first pixels are accepted,
          // in this same always_ff, so a plain increment would override the
          // clear above and carry the ROI sums across frames.
          if (frame_start) begin
            light_count <= {30'd0, light_n};
            light_sum   <= {55'd0, light_add};
          end else begin
            light_count <= light_count + {30'd0, light_n};
            light_sum   <= light_sum + {55'd0, light_add};
          end
        end

        if (win_ok) begin
          filter_valid <= 2'b11;
          filter_x[0] <= center_x0;
          filter_x[1] <= center_x1;
          filter_y[0] <= center_y;
          filter_y[1] <= center_y;
          sobel_magnitude[0] <= {2'b00, f_sobel[0]};
          sobel_magnitude[1] <= {2'b00, f_sobel[1]};
          edge_flag <= f_edge;
          laplacian_value[0] <= {{2{f_lap[0][13]}}, f_lap[0]};
          laplacian_value[1] <= {{2{f_lap[1][13]}}, f_lap[1]};

          if (lap_n != 2'd0) begin
            lap_count  <= lap_count + {30'd0, lap_n};
            lap_sum    <= lap_sum + {{49{lap_add[14]}}, lap_add};
            lap_sumsq  <= lap_sumsq + {35'd0, lapsq_add};
          end
        end

        if (x + 16'd2 >= cfg_width) begin
          x <= '0;
          // a new row starts with no left neighbours, exactly as the
          // 1-pixel core's shift registers hold stale data it never uses
          // (win_ok gates on x >= 2)
          cur_row_pair_d <= '0;
          if (y + 16'd1 >= cfg_height) begin
            y <= '0;
            frame_done <= 1'b1;
          end else begin
            y <= y + 16'd1;
          end
        end else begin
          x <= x + 16'd2;
        end
      end
    end
  end

  // Buffer reads are combinational on the CURRENT x, matching the 1-pixel
  // core where prev_row_gray/prev2_row_gray are read in the same always_comb
  // that forms the window.
  always_comb begin
    if (y[0]) begin
      prev_row_pair  = line_even[x[15:1]];
      prev2_row_pair = line_odd [x[15:1]];
    end else begin
      prev_row_pair  = line_odd [x[15:1]];
      prev2_row_pair = line_even[x[15:1]];
    end
  end

endmodule
