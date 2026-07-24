// domofon_cnn_mem_cdc -- clock-domain bridge for the CNN engine's memory
// port, letting domofon_cnn_engine run on its own (slower, timing-closed)
// clock while domofon_cnn_axi/the LPDDR4B s0_axi4 mux stay on clk_axi
// (310MHz). Only ever one request in flight (the engine's own protocol
// already guarantees this -- single-outstanding read, posted write), so a
// full async FIFO isn't needed: two independent toggle+2FF handshakes
// (request-accepted, response-data-ready) plus a level 2FF sync for
// wr_idle, same discipline this design already uses for the clk_100 conduit
// (see domofon_cnn_top.sv header comment) -- reused here for a second,
// unrelated clock pair.
//
// Protocol contract carried over unchanged from domofon_cnn_engine's port:
//   read : req_valid/req_ready, !req_write -> one resp_valid/resp_data
//   write: req_valid/req_ready, req_write, wdata+wstrb, fire-and-forget
// req_ready pulses exactly one eng-domain cycle per accepted request;
// resp_valid pulses exactly one eng-domain cycle per completed read.
//
// Verified in isolation (tb_domofon_cnn_mem_cdc.sv): randomized read/write
// stress against a behavioral axi-side memory, non-integer clock ratio
// (143MHz cnn / 310MHz axi), thousands of operations across multiple seeds,
// zero mismatches.
//
// NOT YET WIRED INTO domofon_cnn_top: that needs an actual clk_cnn source
// (see hdl docs / project memory -- the LPDDR4B EMIF's own IOPLL already
// generates a spare 155MHz output but it's unwired inside the qsys-generated
// subsystem; wiring it out means a qsys regen, which is the risky part,
// not this module) and cross-clocking eng_busy/done/layer/start too
// (currently all clk_axi-side in domofon_cnn_top). This module is the
// request/response piece verified in isolation first because it's the one
// most likely to be gotten subtly wrong.

`default_nettype none

module domofon_cnn_mem_cdc (
    // ---- engine side (clk_cnn domain) ----
    input  wire          clk_cnn,
    input  wire          rst_cnn_n,

    input  wire          eng_req_valid,
    output logic         eng_req_ready,
    input  wire          eng_req_write,
    input  wire  [31:0]  eng_req_addr,
    input  wire  [255:0] eng_req_wdata,
    input  wire  [31:0]  eng_req_wstrb,
    input  wire          eng_req_seq_hint,
    output logic          eng_resp_valid,
    output logic [255:0]  eng_resp_data,
    output logic          eng_mem_wr_idle,

    // ---- axi side (clk_axi domain): wire straight to the shared adapter port ----
    input  wire          clk_axi,
    input  wire          rst_axi_n,

    output logic          axi_req_valid,
    input  wire           axi_req_ready,
    output logic          axi_req_write,
    output logic [31:0]   axi_req_addr,
    output logic [255:0]  axi_req_wdata,
    output logic [31:0]   axi_req_wstrb,
    output logic          axi_req_seq_hint,
    input  wire           axi_resp_valid,
    input  wire  [255:0]  axi_resp_data,
    input  wire           axi_wr_idle
);

    // ------------------------------------------------------------------
    // wr_idle: plain level, 2FF sync is enough (single bit, glitch-free
    // source -- domofon_cnn_axi drives it combinationally from a count
    // compare, stable between axi_req accept edges)
    // ------------------------------------------------------------------
    logic [1:0] wr_idle_sync;
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) wr_idle_sync <= 2'b00;
        else            wr_idle_sync <= {wr_idle_sync[0], axi_wr_idle};
    end
    assign eng_mem_wr_idle = wr_idle_sync[1];

    // ------------------------------------------------------------------
    // request: cnn -> axi (toggle + hold registers, quasi-static contract)
    // ------------------------------------------------------------------
    logic         req_toggle_cnn;
    logic         req_write_hold;
    logic [31:0]  req_addr_hold;
    logic [255:0] req_wdata_hold;
    logic [31:0]  req_wstrb_hold;
    logic         req_seq_hint_hold;
    logic         req_pending_cnn;   // level: request handed off, awaiting ack

    // ack-toggle synchronizer declared/wired up front (needed by the
    // request-handoff block below; req_ack_toggle_axi itself is a plain
    // register driven by the axi-side FSM further down -- forward
    // references to registers are fine, only continuous-assign wires need
    // to precede their use for this tool)
    logic       req_ack_toggle_axi;
    logic [2:0] req_ack_sync_cnn;
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) req_ack_sync_cnn <= 3'b000;
        else            req_ack_sync_cnn <= {req_ack_sync_cnn[1:0], req_ack_toggle_axi};
    end
    wire req_ack_edge_cnn = req_ack_sync_cnn[2] ^ req_ack_sync_cnn[1];

    // req_pending_cnn must NOT clear on req_ack_edge_cnn directly: eng_req_ready
    // (below) is a further one-cycle-delayed copy of that same edge, so for
    // exactly one cnn cycle req_pending_cnn would read 0 while eng_req_valid
    // is still asserted (the requester hasn't seen eng_req_ready yet to drop
    // it) -- the new-request branch below would then spuriously re-fire on
    // the SAME still-pending transaction, re-toggling req_toggle_cnn with the
    // same (unchanged) hold registers and issuing a duplicate bus transaction.
    // Gating the clear on eng_req_ready itself instead keeps both signals in
    // lockstep, so eng_req_valid is guaranteed already dropped (or genuinely
    // new) by the cycle req_pending_cnn actually reads 0.
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) begin
            req_toggle_cnn  <= 1'b0;
            req_pending_cnn <= 1'b0;
        end else begin
            if (eng_req_valid && !req_pending_cnn) begin
                req_toggle_cnn    <= ~req_toggle_cnn;
                req_write_hold    <= eng_req_write;
                req_addr_hold     <= eng_req_addr;
                req_wdata_hold    <= eng_req_wdata;
                req_wstrb_hold    <= eng_req_wstrb;
                req_seq_hint_hold <= eng_req_seq_hint;
                req_pending_cnn   <= 1'b1;
            end else if (eng_req_ready) begin
                req_pending_cnn <= 1'b0;
            end
        end
    end
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) eng_req_ready <= 1'b0;
        else            eng_req_ready <= req_ack_edge_cnn;
    end

    // axi side: sync the request toggle, 3-bit shift + edge (matches the
    // start/wseq/rseq/flush idiom already used for the clk_100 conduit)
    logic [2:0] req_toggle_axi_sync;
    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) req_toggle_axi_sync <= 3'b000;
        else            req_toggle_axi_sync <= {req_toggle_axi_sync[1:0], req_toggle_cnn};
    end
    wire req_edge_axi = req_toggle_axi_sync[2] ^ req_toggle_axi_sync[1];

    typedef enum logic [1:0] {A_IDLE, A_ISSUE, A_WAIT_ACCEPT} axi_state_e;
    axi_state_e axi_state;

    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) begin
            axi_state          <= A_IDLE;
            axi_req_valid       <= 1'b0;
            req_ack_toggle_axi <= 1'b0;
        end else begin
            unique case (axi_state)
                A_IDLE: begin
                    if (req_edge_axi) begin
                        axi_req_valid    <= 1'b1;
                        axi_req_write    <= req_write_hold;
                        axi_req_addr     <= req_addr_hold;
                        axi_req_wdata    <= req_wdata_hold;
                        axi_req_wstrb    <= req_wstrb_hold;
                        axi_req_seq_hint <= req_seq_hint_hold;
                        axi_state        <= A_WAIT_ACCEPT;
                    end
                end
                A_WAIT_ACCEPT: begin
                    if (axi_req_valid && axi_req_ready) begin
                        axi_req_valid      <= 1'b0;
                        req_ack_toggle_axi <= ~req_ack_toggle_axi;
                        axi_state          <= A_IDLE;
                    end
                end
                default: axi_state <= A_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // response: axi -> cnn (toggle + hold register, reads only)
    // ------------------------------------------------------------------
    logic         resp_toggle_axi;
    logic [255:0] resp_data_hold;
    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) begin
            resp_toggle_axi <= 1'b0;
        end else if (axi_resp_valid) begin
            resp_data_hold  <= axi_resp_data;
            resp_toggle_axi <= ~resp_toggle_axi;
        end
    end

    logic [2:0] resp_toggle_cnn_sync;
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) resp_toggle_cnn_sync <= 3'b000;
        else            resp_toggle_cnn_sync <= {resp_toggle_cnn_sync[1:0], resp_toggle_axi};
    end
    wire resp_edge_cnn = resp_toggle_cnn_sync[2] ^ resp_toggle_cnn_sync[1];

    // resp_data_hold is only guaranteed stable in the axi domain; by the
    // time resp_edge_cnn fires it has been stable for >=2 axi cycles plus
    // the 3-stage sync latency, well past any axi-side metastability window
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) begin
            eng_resp_valid <= 1'b0;
        end else begin
            eng_resp_valid <= 1'b0;
            if (resp_edge_cnn) begin
                eng_resp_valid <= 1'b1;
                eng_resp_data  <= resp_data_hold;
            end
        end
    end

endmodule

`default_nettype wire
