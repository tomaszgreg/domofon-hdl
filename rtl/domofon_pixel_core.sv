`timescale 1ns/1ps

import preproc_pkg::*;

module domofon_pixel_core #(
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
  // [15:0] fixed Sobel threshold, [31:16] extra threshold per unit of luma
  // in 1/256ths. Sobel measures an ABSOLUTE brightness difference while human
  // vision judges a relative one, so a single fixed threshold cannot serve
  // both a dark object against a bright wall and the same object against dark
  // clothing: measured on this camera, the bright-side edge of a phone gives
  // a gradient near 160 while the dark-side edge of the SAME phone gives
  // about 25. Both are obvious to the eye; only one clears a fixed
  // threshold, so the phone-detection gate only ever found one edge of the
  // pair and reported "clean".
  //
  // Scaling the threshold with local luma asks for less contrast where the
  // scene is dark, which is what the eye does. A zero coefficient reproduces
  // the old behaviour exactly.
  input  logic [31:0] cfg_edge_threshold,

  input  logic        frame_start,
  input  logic        pixel_valid,
  // One luma byte per pixel: the source is the decoder's Y plane, which is
  // already exactly what every consumer here wants (Sobel, the laplacian
  // sharpness sum, and the light-ROI mean are all gray-domain).
  input  logic [7:0]  pixel_gray,
  output logic        pixel_ready,

  output logic        gray_valid,
  output logic [7:0]  gray_value,

  output logic        filter_valid,
  output logic [15:0] filter_x,
  output logic [15:0] filter_y,
  output logic [15:0] sobel_magnitude,
  output logic        edge_flag,
  output logic signed [15:0] laplacian_value,

  output logic        frame_done,
  output logic [31:0] lap_count,
  output logic signed [63:0] lap_sum,
  output logic [63:0] lap_sumsq,
  output logic [31:0] light_count,
  output logic [63:0] light_sum
);
  logic [15:0] x;
  logic [15:0] y;

  logic [7:0] line_even [0:MAX_WIDTH-1];
  logic [7:0] line_odd  [0:MAX_WIDTH-1];

  logic [7:0] row0_s0;
  logic [7:0] row0_s1;
  logic [7:0] row0_s2;
  logic [7:0] row1_s0;
  logic [7:0] row1_s1;
  logic [7:0] row1_s2;
  logic [7:0] row2_s0;
  logic [7:0] row2_s1;
  logic [7:0] row2_s2;

  logic [7:0] gray_next;
  logic [7:0] prev_row_gray;
  logic [7:0] prev2_row_gray;
  logic [7:0] w00;
  logic [7:0] w01;
  logic [7:0] w02;
  logic [7:0] w10;
  logic [7:0] w11;
  logic [7:0] w12;
  logic [7:0] w20;
  logic [7:0] w21;
  logic [7:0] w22;

  // Luma-scaled edge threshold for the pixel currently leaving the 3x3
  // window. w11 is that window's centre, i.e. the sample the Sobel result
  // belongs to, so the threshold tracks the brightness of the very pixel
  // being classified rather than the one arriving at the input.
  logic [15:0] edge_threshold_now;
  logic [23:0] edge_thr_scaled;
  always_comb begin
    edge_thr_scaled = {8'd0, cfg_edge_threshold[31:16]} * {16'd0, w11};
    edge_threshold_now = 16'(cfg_edge_threshold[15:0]) + 16'(edge_thr_scaled[23:8]);
  end

  logic signed [12:0] gx;
  logic signed [12:0] gy;
  logic signed [13:0] lap;
  logic signed [12:0] sx00;
  logic signed [12:0] sx01;
  logic signed [12:0] sx02;
  logic signed [12:0] sx10;
  logic signed [12:0] sx11;
  logic signed [12:0] sx12;
  logic signed [12:0] sx20;
  logic signed [12:0] sx21;
  logic signed [12:0] sx22;
  logic signed [13:0] lx01;
  logic signed [13:0] lx10;
  logic signed [13:0] lx11;
  logic signed [13:0] lx12;
  logic signed [13:0] lx21;
  logic [12:0] abs_gx;
  logic [12:0] abs_gy;
  logic [13:0] abs_lap;
  logic [27:0] lap_square;
  logic [13:0] sobel_sum;
  logic [15:0] center_x;
  logic [15:0] center_y;
  logic face_hit;
  logic light_hit;

  assign pixel_ready = 1'b1;

  always_comb begin
    gray_next = pixel_gray;

    if (y[0]) begin
      prev_row_gray = line_even[x];
      prev2_row_gray = line_odd[x];
    end else begin
      prev_row_gray = line_odd[x];
      prev2_row_gray = line_even[x];
    end

    w00 = row0_s1;
    w01 = row0_s2;
    w02 = prev2_row_gray;
    w10 = row1_s1;
    w11 = row1_s2;
    w12 = prev_row_gray;
    w20 = row2_s1;
    w21 = row2_s2;
    w22 = gray_next;

    sx00 = $signed({5'd0, w00});
    sx01 = $signed({5'd0, w01});
    sx02 = $signed({5'd0, w02});
    sx10 = $signed({5'd0, w10});
    sx11 = $signed({5'd0, w11});
    sx12 = $signed({5'd0, w12});
    sx20 = $signed({5'd0, w20});
    sx21 = $signed({5'd0, w21});
    sx22 = $signed({5'd0, w22});
    lx01 = $signed({6'd0, w01});
    lx10 = $signed({6'd0, w10});
    lx11 = $signed({6'd0, w11});
    lx12 = $signed({6'd0, w12});
    lx21 = $signed({6'd0, w21});

    gx = -sx00 + sx02 - (sx10 <<< 1) + (sx12 <<< 1) - sx20 + sx22;
    gy = -sx00 - (sx01 <<< 1) - sx02 + sx20 + (sx21 <<< 1) + sx22;
    lap = lx01 + lx10 - (lx11 <<< 2) + lx12 + lx21;

    if (gx[12]) begin
      abs_gx = -gx;
    end else begin
      abs_gx = gx;
    end
    if (gy[12]) begin
      abs_gy = -gy;
    end else begin
      abs_gy = gy;
    end
    if (lap[13]) begin
      abs_lap = -lap;
    end else begin
      abs_lap = lap;
    end
    lap_square = abs_lap * abs_lap;
    sobel_sum = {1'b0, abs_gx} + {1'b0, abs_gy};

    center_x = x - 16'd1;
    center_y = y - 16'd1;
    face_hit = in_rect(center_x, center_y, cfg_face_x, cfg_face_y, cfg_face_w, cfg_face_h);
    light_hit = in_rect(x, y, cfg_light_x, cfg_light_y, cfg_light_w, cfg_light_h);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      x <= '0;
      y <= '0;
      gray_valid <= 1'b0;
      gray_value <= '0;
      filter_valid <= 1'b0;
      filter_x <= '0;
      filter_y <= '0;
      sobel_magnitude <= '0;
      edge_flag <= 1'b0;
      laplacian_value <= '0;
      frame_done <= 1'b0;
      lap_count <= '0;
      lap_sum <= '0;
      lap_sumsq <= '0;
      light_count <= '0;
      light_sum <= '0;
      row0_s0 <= '0;
      row0_s1 <= '0;
      row0_s2 <= '0;
      row1_s0 <= '0;
      row1_s1 <= '0;
      row1_s2 <= '0;
      row2_s0 <= '0;
      row2_s1 <= '0;
      row2_s2 <= '0;
    end else begin
      frame_done <= 1'b0;
      gray_valid <= 1'b0;
      filter_valid <= 1'b0;

      if (frame_start) begin
        x <= '0;
        y <= '0;
        lap_count <= '0;
        lap_sum <= '0;
        lap_sumsq <= '0;
        light_count <= '0;
        light_sum <= '0;
        row0_s0 <= '0;
        row0_s1 <= '0;
        row0_s2 <= '0;
        row1_s0 <= '0;
        row1_s1 <= '0;
        row1_s2 <= '0;
        row2_s0 <= '0;
        row2_s1 <= '0;
        row2_s2 <= '0;
      end

      if (pixel_valid && pixel_ready) begin
        gray_valid <= 1'b1;
        gray_value <= gray_next;

        if (y[0]) begin
          line_odd[x] <= gray_next;
        end else begin
          line_even[x] <= gray_next;
        end

        row0_s0 <= row0_s1;
        row0_s1 <= row0_s2;
        row0_s2 <= prev2_row_gray;
        row1_s0 <= row1_s1;
        row1_s1 <= row1_s2;
        row1_s2 <= prev_row_gray;
        row2_s0 <= row2_s1;
        row2_s1 <= row2_s2;
        row2_s2 <= gray_next;

        if (light_hit) begin
          // frame_start (SOP) arrives on the same cycle the first pixel is
          // accepted, in the same always_ff: the plain increment here used
          // to override the frame_start clear above (last assignment wins),
          // so light_count/light_sum silently accumulated across frames
          // whenever the light ROI contained pixel (0,0). Verified on
          // hardware: light_count grew by exactly width*height per frame
          // while lap_count (guarded by x>=2&&y>=2, so never conflicting)
          // reset correctly. Load-first instead of accumulate on SOP.
          if (frame_start) begin
            light_count <= 32'd1;
            light_sum <= {56'd0, gray_next};
          end else begin
            light_count <= light_count + 32'd1;
            light_sum <= light_sum + {56'd0, gray_next};
          end
        end

        if (x >= 16'd2 && y >= 16'd2) begin
          filter_valid <= 1'b1;
          filter_x <= center_x;
          filter_y <= center_y;
          sobel_magnitude <= {2'b00, sobel_sum};
          // threshold = base + (k * luma) >> 8, saturated into 14 bits
          edge_flag <= {2'b00, sobel_sum} >= edge_threshold_now;
          laplacian_value <= {{2{lap[13]}}, lap};

          if (face_hit) begin
            lap_count <= lap_count + 32'd1;
            lap_sum <= lap_sum + {{50{lap[13]}}, lap};
            lap_sumsq <= lap_sumsq + {36'd0, lap_square};
          end
        end

        if (x + 16'd1 >= cfg_width) begin
          x <= '0;
          if (y + 16'd1 >= cfg_height) begin
            y <= '0;
            frame_done <= 1'b1;
          end else begin
            y <= y + 16'd1;
          end
        end else begin
          x <= x + 16'd1;
        end
      end
    end
  end
endmodule
