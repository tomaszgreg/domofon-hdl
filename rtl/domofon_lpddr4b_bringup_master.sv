// Minimal AXI4 master for LPDDR4B EMIF bring-up verification.
//
// Scope is deliberately narrow: this exists only to prove the EMIF
// calibrates and that single-beat read/write transactions land correctly
// -- NOT a template for the pipelined, many-outstanding-transaction master
// the future Hough hit-stream writer will need. One transaction in flight
// at a time, sequential write-then-read-back over a small fixed address
// range, modeled after Terasic's own RTL_LPDDR4_AXI4_Test axi4_master.v
// bring-up tester (256-bit beats, awsize=3'b101, INCR bursts) but
// CSR-triggered instead of free-running.
//
// Entirely single-clock-domain (clk = the LPDDR4B subsystem's axi4_clock,
// ~310MHz -- see hdl/scripts/create_lpddr4b_subsys.tcl). Any
// clock-domain-crossing to/from the 100MHz HPS-facing PIO control/status
// registers happens in golden_top.v, not in here.
module domofon_lpddr4b_bringup_master #(
    parameter int NUM_TEST_WORDS = 64,
    parameter logic [29:0] TEST_BASE_ADDR = 30'h0
) (
    input  logic         clk,
    input  logic         rst_n,          // emif_lpddr4b_s0_axi4_ctrl_ready_reset_n

    input  logic         trigger,        // synchronized rising edge starts a new test run

    output logic         test_done,
    output logic         test_pass,
    output logic [31:0]  mismatch_count,

    // AXI4 master, mirrors domofon_lpddr4b_subsys's emif_lpddr4b_s0_axi4 slave port
    output logic [29:0]  m_axi_awaddr,
    output logic [1:0]   m_axi_awburst,
    output logic [6:0]   m_axi_awid,
    output logic [7:0]   m_axi_awlen,
    output logic         m_axi_awlock,
    output logic [3:0]   m_axi_awqos,
    output logic [2:0]   m_axi_awsize,
    output logic         m_axi_awvalid,
    output logic [13:0]  m_axi_awuser,
    output logic [2:0]   m_axi_awprot,
    input  logic         m_axi_awready,

    output logic [29:0]  m_axi_araddr,
    output logic [1:0]   m_axi_arburst,
    output logic [6:0]   m_axi_arid,
    output logic [7:0]   m_axi_arlen,
    output logic         m_axi_arlock,
    output logic [3:0]   m_axi_arqos,
    output logic [2:0]   m_axi_arsize,
    output logic         m_axi_arvalid,
    output logic [13:0]  m_axi_aruser,
    output logic [2:0]   m_axi_arprot,
    input  logic         m_axi_arready,

    output logic [255:0] m_axi_wdata,
    output logic [31:0]  m_axi_wstrb,
    output logic         m_axi_wlast,
    output logic         m_axi_wvalid,
    input  logic         m_axi_wready,

    output logic         m_axi_bready,
    input  logic [6:0]   m_axi_bid,
    input  logic [1:0]   m_axi_bresp,
    input  logic         m_axi_bvalid,

    output logic         m_axi_rready,
    input  logic [255:0] m_axi_rdata,
    input  logic [6:0]   m_axi_rid,
    input  logic         m_axi_rlast,
    input  logic [1:0]   m_axi_rresp,
    input  logic         m_axi_rvalid
);

  localparam int WordIndexWidth = $clog2(NUM_TEST_WORDS);

  function automatic logic [255:0] test_pattern(input logic [WordIndexWidth-1:0] idx);
    logic [31:0] word;
    word = 32'hDEADBEEF ^ {24'h0, 8'(idx)};
    return {8{word}};
  endfunction

  typedef enum logic [2:0] {
    S_IDLE,
    S_WR_ISSUE,
    S_WR_RESP,
    S_RD_ISSUE,
    S_RD_DATA,
    S_DONE
  } state_t;

  state_t state;
  logic [WordIndexWidth-1:0] word_idx;
  logic aw_accepted, w_accepted;
  logic trigger_prev;

  wire [29:0] current_addr = TEST_BASE_ADDR + ({22'h0, word_idx} << 5);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state          <= S_IDLE;
      word_idx       <= '0;
      aw_accepted    <= 1'b0;
      w_accepted     <= 1'b0;
      mismatch_count <= 32'h0;
      test_done      <= 1'b0;
      test_pass      <= 1'b0;
      trigger_prev   <= 1'b0;
    end else begin
      trigger_prev <= trigger;

      unique case (state)
        S_IDLE: begin
          if (trigger && !trigger_prev) begin
            state          <= S_WR_ISSUE;
            word_idx       <= '0;
            aw_accepted    <= 1'b0;
            w_accepted     <= 1'b0;
            mismatch_count <= 32'h0;
            test_done      <= 1'b0;
            test_pass      <= 1'b0;
          end
        end

        S_WR_ISSUE: begin
          if (m_axi_awvalid && m_axi_awready) aw_accepted <= 1'b1;
          if (m_axi_wvalid && m_axi_wready) w_accepted <= 1'b1;
          if ((aw_accepted || (m_axi_awvalid && m_axi_awready)) &&
              (w_accepted || (m_axi_wvalid && m_axi_wready))) begin
            state       <= S_WR_RESP;
            aw_accepted <= 1'b0;
            w_accepted  <= 1'b0;
          end
        end

        S_WR_RESP: begin
          if (m_axi_bvalid) begin
            if (word_idx == WordIndexWidth'(NUM_TEST_WORDS - 1)) begin
              word_idx <= '0;
              state    <= S_RD_ISSUE;
            end else begin
              word_idx <= word_idx + 1'b1;
              state    <= S_WR_ISSUE;
            end
          end
        end

        S_RD_ISSUE: begin
          if (m_axi_arvalid && m_axi_arready) state <= S_RD_DATA;
        end

        S_RD_DATA: begin
          if (m_axi_rvalid) begin
            if (m_axi_rdata !== test_pattern(word_idx)) begin
              mismatch_count <= mismatch_count + 1'b1;
            end
            if (word_idx == WordIndexWidth'(NUM_TEST_WORDS - 1)) begin
              state     <= S_DONE;
              test_done <= 1'b1;
            end else begin
              word_idx <= word_idx + 1'b1;
              state    <= S_RD_ISSUE;
            end
          end
        end

        S_DONE: begin
          test_pass <= (mismatch_count == 32'h0);
          if (trigger && !trigger_prev) begin
            state          <= S_WR_ISSUE;
            word_idx       <= '0;
            aw_accepted    <= 1'b0;
            w_accepted     <= 1'b0;
            mismatch_count <= 32'h0;
            test_done      <= 1'b0;
            test_pass      <= 1'b0;
          end
        end

        default: state <= S_IDLE;
      endcase
    end
  end

  assign m_axi_awaddr  = current_addr;
  assign m_axi_awburst = 2'b01;
  assign m_axi_awid    = 7'h0;
  assign m_axi_awlen   = 8'h00;
  assign m_axi_awlock  = 1'b0;
  assign m_axi_awqos   = 4'h0;
  assign m_axi_awsize  = 3'b101;
  assign m_axi_awvalid = (state == S_WR_ISSUE) && !aw_accepted;
  assign m_axi_awuser  = 14'h0;
  assign m_axi_awprot  = 3'h0;

  assign m_axi_araddr  = current_addr;
  assign m_axi_arburst = 2'b01;
  assign m_axi_arid    = 7'h0;
  assign m_axi_arlen   = 8'h00;
  assign m_axi_arlock  = 1'b0;
  assign m_axi_arqos   = 4'h0;
  assign m_axi_arsize  = 3'b101;
  assign m_axi_arvalid = (state == S_RD_ISSUE);
  assign m_axi_aruser  = 14'h0;
  assign m_axi_arprot  = 3'h0;

  assign m_axi_wdata  = test_pattern(word_idx);
  assign m_axi_wstrb  = 32'hFFFF_FFFF;
  assign m_axi_wlast  = 1'b1;
  assign m_axi_wvalid = (state == S_WR_ISSUE) && !w_accepted;

  assign m_axi_bready = (state == S_WR_RESP);
  assign m_axi_rready = (state == S_RD_DATA);

endmodule
