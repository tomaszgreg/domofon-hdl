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
  output logic [63:0] light_sum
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

  assign in_ready = ((!edge_valid) || edge_ready) && core_ready;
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      edge_valid <= 1'b0;
      edge_data <= '0;
      edge_startofpacket <= 1'b0;
      edge_endofpacket <= 1'b0;
      frame_done <= 1'b0;
      pack_data <= '0;
      pack_count <= '0;
      pack_sop_pending <= 1'b1;
    end else begin
      frame_done <= 1'b0;

      if (edge_valid && edge_ready) begin
        edge_valid <= 1'b0;
        edge_startofpacket <= 1'b0;
        edge_endofpacket <= 1'b0;
      end

      if (accept_pixel && in_startofpacket) begin
        pack_data <= '0;
        pack_count <= '0;
        pack_sop_pending <= 1'b1;
      end

      if (core_filter_valid) begin
        pack_data[pack_count] <= core_edge_flag;

        if (pack_count == 3'd7) begin
          edge_valid <= 1'b1;
          edge_data <= {core_edge_flag, pack_data[6:0]};
          edge_startofpacket <= pack_sop_pending;
          edge_endofpacket <= core_frame_done;
          pack_sop_pending <= 1'b0;
          pack_data <= '0;
          pack_count <= '0;
        end else if (core_frame_done) begin
          edge_valid <= 1'b1;
          edge_data <= pack_data | ((core_edge_flag ? 8'h01 : 8'h00) << pack_count);
          edge_startofpacket <= pack_sop_pending;
          edge_endofpacket <= 1'b1;
          pack_sop_pending <= 1'b0;
          pack_data <= '0;
          pack_count <= '0;
        end else begin
          pack_count <= pack_count + 3'd1;
        end
      end else if (core_frame_done && pack_count != 3'd0) begin
        edge_valid <= 1'b1;
        edge_data <= pack_data;
        edge_startofpacket <= pack_sop_pending;
        edge_endofpacket <= 1'b1;
        pack_sop_pending <= 1'b0;
        pack_data <= '0;
        pack_count <= '0;
      end

      if (core_frame_done) begin
        frame_done <= 1'b1;
      end
    end
  end
endmodule
