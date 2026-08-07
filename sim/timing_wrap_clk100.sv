// Timing scaffold, not production RTL. Nothing instantiates this.
//
// It exists to answer one question cheaply: what does clk_100 look like with
// the pre-processor added, before paying for a Qsys regeneration to find out.
// The two blocks that will share that clock -- domofon_pixel_core and
// domofon_cnn_preproc plus its writer -- are placed together and constrained
// at 10ns.
//
// It is an estimate and not the answer. golden_top closes clk_100 at only
// 106.47 MHz today, and this has neither the surrounding logic nor the
// congestion of an 82%-full device. What it can do is rule the approach out
// early: if these two cannot share 10ns in isolation, integration will not
// rescue them.
`timescale 1ns/1ps

module timing_wrap_clk100 #(
    parameter int InW  = 1920,
    parameter int InH  = 1080
) (
    input  logic        clk,
    input  logic        clk_axi,
    input  logic        rst_n,

    input  logic [15:0] cfg_width,
    input  logic [15:0] cfg_height,
    input  logic [15:0] cfg_face_x, cfg_face_y, cfg_face_w, cfg_face_h,
    input  logic [15:0] cfg_light_x, cfg_light_y, cfg_light_w, cfg_light_h,
    input  logic [31:0] cfg_edge_threshold,
    input  logic        frame_start,
    input  logic        pixel_valid,
    input  logic [7:0]  pixel_gray,
    output logic        pixel_ready,

    output logic        gray_valid,
    output logic [7:0]  gray_value,
    output logic        filter_valid,
    output logic [15:0] filter_x, filter_y, sobel_magnitude,
    output logic        edge_flag,
    output logic signed [15:0] laplacian_value,
    output logic        frame_done,
    output logic [31:0] lap_count,
    output logic signed [63:0] lap_sum,
    output logic [63:0] lap_sumsq,
    output logic [31:0] light_count,
    output logic [63:0] light_sum,

    input  logic        pp_enable,
    input  logic [31:0] pp_data,
    input  logic        pp_valid,
    output logic        pp_ready,
    input  logic        lut_we,
    input  logic [11:0] lut_addr,
    input  logic signed [7:0] lut_data,
    input  logic [31:0] cfg_base,

    output logic         req_valid,
    input  logic         req_ready,
    output logic         req_write,
    output logic [31:0]  req_addr,
    output logic [255:0] req_wdata,
    output logic [31:0]  req_wstrb,
    output logic         req_seq_hint,
    output logic         pp_busy
);

  domofon_pixel_core u_core (
      .clk(clk), .rst_n(rst_n),
      .cfg_width(cfg_width), .cfg_height(cfg_height),
      .cfg_face_x(cfg_face_x), .cfg_face_y(cfg_face_y),
      .cfg_face_w(cfg_face_w), .cfg_face_h(cfg_face_h),
      .cfg_light_x(cfg_light_x), .cfg_light_y(cfg_light_y),
      .cfg_light_w(cfg_light_w), .cfg_light_h(cfg_light_h),
      .cfg_edge_threshold(cfg_edge_threshold),
      .frame_start(frame_start),
      .pixel_valid(pixel_valid), .pixel_gray(pixel_gray), .pixel_ready(pixel_ready),
      .gray_valid(gray_valid), .gray_value(gray_value),
      .filter_valid(filter_valid), .filter_x(filter_x), .filter_y(filter_y),
      .sobel_magnitude(sobel_magnitude), .edge_flag(edge_flag),
      .laplacian_value(laplacian_value), .frame_done(frame_done),
      .lap_count(lap_count), .lap_sum(lap_sum), .lap_sumsq(lap_sumsq),
      .light_count(light_count), .light_sum(light_sum)
  );

  wire [31:0] pp_out; wire pp_out_valid, pp_out_sop, pp_out_eop, pp_out_ready;

  domofon_cnn_preproc #(.InW(InW), .InH(InH)) u_pp (
      .clk(clk), .rst_n(rst_n),
      .frame_start(frame_start), .cfg_enable(pp_enable),
      .lut_we(lut_we), .lut_addr(lut_addr), .lut_data(lut_data),
      .s_data(pp_data), .s_valid(pp_valid), .s_ready(pp_ready),
      .m_data(pp_out), .m_valid(pp_out_valid), .m_ready(pp_out_ready),
      .m_sop(pp_out_sop), .m_eop(pp_out_eop), .busy(pp_busy)
  );

  domofon_cnn_preproc_writer u_wr (
      .clk_pix(clk), .rst_pix_n(rst_n),
      .s_data(pp_out), .s_valid(pp_out_valid), .s_ready(pp_out_ready), .s_sop(pp_out_sop),
      .clk_axi(clk_axi), .rst_axi_n(rst_n), .cfg_base(cfg_base),
      .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write),
      .req_addr(req_addr), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
      .req_seq_hint(req_seq_hint), .resp_valid(1'b0), .resp_data(256'h0), .wr_idle(1'b1),
      .busy()
  );

endmodule
