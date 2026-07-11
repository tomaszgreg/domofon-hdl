`timescale 1ns/1ps

module tb_domofon_pixel_core;
  logic clk = 1'b0;
  logic rst_n = 1'b0;

  logic frame_start;
  logic pixel_valid;
  logic [7:0] pixel_c0;
  logic [7:0] pixel_c1;
  logic [7:0] pixel_c2;
  logic pixel_ready;
  logic gray_valid;
  logic [7:0] gray_value;
  logic filter_valid;
  logic [15:0] filter_x;
  logic [15:0] filter_y;
  logic [15:0] sobel_magnitude;
  logic edge_flag;
  logic signed [15:0] laplacian_value;
  logic frame_done;
  logic [31:0] lap_count;
  logic signed [63:0] lap_sum;
  logic [63:0] lap_sumsq;
  logic [31:0] light_count;
  logic [63:0] light_sum;

  always #5 clk = ~clk;

  domofon_pixel_core #(
    .MAX_WIDTH(16)
  ) dut (
    .clk(clk),
    .rst_n(rst_n),
    .cfg_width(16'd5),
    .cfg_height(16'd5),
    .cfg_face_x(16'd1),
    .cfg_face_y(16'd1),
    .cfg_face_w(16'd3),
    .cfg_face_h(16'd3),
    .cfg_light_x(16'd0),
    .cfg_light_y(16'd0),
    .cfg_light_w(16'd5),
    .cfg_light_h(16'd5),
    .cfg_edge_threshold(16'd40),
    .cfg_bgr_order(1'b0),
    .frame_start(frame_start),
    .pixel_valid(pixel_valid),
    .pixel_c0(pixel_c0),
    .pixel_c1(pixel_c1),
    .pixel_c2(pixel_c2),
    .pixel_ready(pixel_ready),
    .gray_valid(gray_valid),
    .gray_value(gray_value),
    .filter_valid(filter_valid),
    .filter_x(filter_x),
    .filter_y(filter_y),
    .sobel_magnitude(sobel_magnitude),
    .edge_flag(edge_flag),
    .laplacian_value(laplacian_value),
    .frame_done(frame_done),
    .lap_count(lap_count),
    .lap_sum(lap_sum),
    .lap_sumsq(lap_sumsq),
    .light_count(light_count),
    .light_sum(light_sum)
  );

  task automatic send_pixel(input logic [7:0] value);
    begin
      pixel_c0 = value;
      pixel_c1 = value;
      pixel_c2 = value;
      pixel_valid = 1'b1;
      @(posedge clk);
      pixel_valid = 1'b0;
    end
  endtask

  initial begin
    frame_start = 1'b0;
    pixel_valid = 1'b0;
    pixel_c0 = '0;
    pixel_c1 = '0;
    pixel_c2 = '0;

    repeat (4) @(posedge clk);
    rst_n = 1'b1;
    @(posedge clk);

    frame_start = 1'b1;
    @(posedge clk);
    frame_start = 1'b0;

    for (int yy = 0; yy < 5; yy++) begin
      for (int xx = 0; xx < 5; xx++) begin
        send_pixel((xx == 2 || yy == 2) ? 8'd220 : 8'd20);
      end
    end

    repeat (4) @(posedge clk);
    $display("lap_count=%0d lap_sum=%0d lap_sumsq=%0d light_count=%0d light_sum=%0d",
             lap_count, lap_sum, lap_sumsq, light_count, light_sum);
    if (lap_count == 0) begin
      $fatal(1, "expected non-zero lap_count");
    end
    if (light_count != 25) begin
      $fatal(1, "expected all pixels in light ROI");
    end
    $finish;
  end

  always_ff @(posedge clk) begin
    if (filter_valid) begin
      $display("filter x=%0d y=%0d sobel=%0d edge=%0b lap=%0d",
               filter_x, filter_y, sobel_magnitude, edge_flag, laplacian_value);
    end
    if (frame_done) begin
      $display("frame_done");
    end
  end
endmodule
