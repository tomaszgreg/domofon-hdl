// domofon_cnn_top -- everything CNN that lives in golden_top: the engine,
// its AXI adapter, the clk_100 -> axi4_clk CDC for the accel_mm control
// conduit, and the trickle memory loader (HPS <-> LPDDR4B slow path used
// for blob upload and result readback until the fast stream path exists).
//
// Conduit protocol (see domofon_edge_accel_mm.sv): all cnn_* inputs here
// come from the clk_100 domain. Levels/buses are quasi-static by software
// contract (written before the seq toggle that consumes them; a toggle is
// observed here >= 3 axi4 cycles after the bus settled). Toggle-sequence
// bits are 2FF-synchronized and edge-detected. Status outputs going back
// are either single bits or buses that software only reads after the
// corresponding handshake (rack toggle / done), same discipline the
// LPDDR4B bring-up PIOs use.
//
// The engine and the trickle loader share the adapter's request port; the
// loader owns it whenever the engine is idle (software never trickles
// during a run).

`default_nettype none

module domofon_cnn_top (
    input  wire         clk_axi,          // LPDDR4B s0_axi4 clock
    input  wire         rst_n,            // cal_ready-derived, axi domain

    // conduit from accel_mm (clk_100 domain)
    input  wire         cnn_start_seq,
    input  wire [31:0]  cnn_blob_base,
    input  wire [31:0]  cnn_bufa,
    input  wire [31:0]  cnn_bufb,
    input  wire [31:0]  cnn_bufin,
    input  wire [31:0]  cnn_bufout,
    input  wire [31:0]  cnn_mem_addr,
    input  wire [31:0]  cnn_mem_wdata,
    input  wire         cnn_mem_wseq,
    input  wire         cnn_mem_rseq,
    input  wire         cnn_mem_flush_seq,
    output logic        cnn_busy,
    output logic        cnn_done,
    output logic [5:0]  cnn_layer,
    output logic [31:0] cnn_mem_rdata,
    output logic        cnn_mem_rack_seq,
    output logic [31:0] cnn_words_count,

    // AXI4 manager toward the s0_axi4 mux in golden_top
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
    input  wire          m_axi_awready,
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
    input  wire          m_axi_arready,
    output logic [255:0] m_axi_wdata,
    output logic [31:0]  m_axi_wstrb,
    output logic         m_axi_wlast,
    output logic         m_axi_wvalid,
    input  wire          m_axi_wready,
    output logic         m_axi_bready,
    input  wire  [6:0]   m_axi_bid,
    input  wire  [1:0]   m_axi_bresp,
    input  wire          m_axi_bvalid,
    output logic         m_axi_rready,
    input  wire  [255:0] m_axi_rdata,
    input  wire  [6:0]   m_axi_rid,
    input  wire  [1:0]   m_axi_rresp,
    input  wire          m_axi_rlast,
    input  wire          m_axi_rvalid
);

    // ------------------------------------------------------------------
    // CDC: 2FF + edge detect on the toggle-sequence bits
    // ------------------------------------------------------------------
    logic [2:0] start_sync, wseq_sync, rseq_sync, flush_sync;
    always_ff @(posedge clk_axi or negedge rst_n) begin
        if (!rst_n) begin
            start_sync <= '0;
            wseq_sync  <= '0;
            rseq_sync  <= '0;
            flush_sync <= '0;
        end else begin
            start_sync <= {start_sync[1:0], cnn_start_seq};
            wseq_sync  <= {wseq_sync[1:0],  cnn_mem_wseq};
            rseq_sync  <= {rseq_sync[1:0],  cnn_mem_rseq};
            flush_sync <= {flush_sync[1:0], cnn_mem_flush_seq};
        end
    end
    wire start_edge = start_sync[2] ^ start_sync[1];
    wire wseq_edge  = wseq_sync[2]  ^ wseq_sync[1];
    wire rseq_edge  = rseq_sync[2]  ^ rseq_sync[1];
    wire flush_edge = flush_sync[2] ^ flush_sync[1];

    // ------------------------------------------------------------------
    // engine + adapter
    // ------------------------------------------------------------------
    logic         eng_req_valid, eng_req_write;
    logic [31:0]  eng_req_addr;
    logic [255:0] eng_req_wdata;
    logic [31:0]  eng_req_wstrb;
    logic         eng_req_seq_hint;
    logic         eng_busy, eng_done_pulse;

    logic         ld_req_valid, ld_req_write;
    logic [31:0]  ld_req_addr;
    logic [255:0] ld_req_wdata;
    logic [31:0]  ld_req_wstrb;

    logic         port_ready, port_resp_valid;
    logic [255:0] port_resp_data;
    logic         port_wr_idle;

    // shared adapter port: engine owns it while busy, loader otherwise
    wire         sel_engine = eng_busy;
    wire         req_valid  = sel_engine ? eng_req_valid : ld_req_valid;
    wire         req_write  = sel_engine ? eng_req_write : ld_req_write;
    wire [31:0]  req_addr   = sel_engine ? eng_req_addr  : ld_req_addr;
    wire [255:0] req_wdata  = sel_engine ? eng_req_wdata : ld_req_wdata;
    wire [31:0]  req_wstrb  = sel_engine ? eng_req_wstrb : ld_req_wstrb;
    wire         req_hint   = sel_engine ? eng_req_seq_hint : 1'b0;

    domofon_cnn_axi u_axi (
        .clk(clk_axi), .rst_n(rst_n),
        .req_valid(req_valid), .req_ready(port_ready), .req_write(req_write),
        .req_addr(req_addr), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .req_seq_hint(req_hint),
        .resp_valid(port_resp_valid), .resp_data(port_resp_data),
        .wr_idle(port_wr_idle),
        .m_axi_awaddr(m_axi_awaddr), .m_axi_awburst(m_axi_awburst),
        .m_axi_awid(m_axi_awid), .m_axi_awlen(m_axi_awlen),
        .m_axi_awlock(m_axi_awlock), .m_axi_awqos(m_axi_awqos),
        .m_axi_awsize(m_axi_awsize), .m_axi_awvalid(m_axi_awvalid),
        .m_axi_awuser(m_axi_awuser), .m_axi_awprot(m_axi_awprot),
        .m_axi_awready(m_axi_awready),
        .m_axi_araddr(m_axi_araddr), .m_axi_arburst(m_axi_arburst),
        .m_axi_arid(m_axi_arid), .m_axi_arlen(m_axi_arlen),
        .m_axi_arlock(m_axi_arlock), .m_axi_arqos(m_axi_arqos),
        .m_axi_arsize(m_axi_arsize), .m_axi_arvalid(m_axi_arvalid),
        .m_axi_aruser(m_axi_aruser), .m_axi_arprot(m_axi_arprot),
        .m_axi_arready(m_axi_arready),
        .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb),
        .m_axi_wlast(m_axi_wlast), .m_axi_wvalid(m_axi_wvalid),
        .m_axi_wready(m_axi_wready),
        .m_axi_bready(m_axi_bready), .m_axi_bid(m_axi_bid),
        .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid),
        .m_axi_rready(m_axi_rready), .m_axi_rdata(m_axi_rdata),
        .m_axi_rid(m_axi_rid), .m_axi_rresp(m_axi_rresp),
        .m_axi_rlast(m_axi_rlast), .m_axi_rvalid(m_axi_rvalid)
    );

    domofon_cnn_engine u_engine (
        .clk(clk_axi), .rst_n(rst_n),
        .cfg_blob_base(cnn_blob_base),
        .cfg_bufa(cnn_bufa), .cfg_bufb(cnn_bufb),
        .cfg_bufin(cnn_bufin), .cfg_bufout(cnn_bufout),
        .start(start_edge), .busy(eng_busy), .done(eng_done_pulse),
        .status_layer(cnn_layer),
        .req_valid(eng_req_valid), .req_ready(sel_engine ? port_ready : 1'b0),
        .req_write(eng_req_write), .req_addr(eng_req_addr),
        .req_wdata(eng_req_wdata), .req_wstrb(eng_req_wstrb),
        .req_seq_hint(eng_req_seq_hint),
        .resp_valid(sel_engine ? port_resp_valid : 1'b0),
        .resp_data(port_resp_data),
        .mem_wr_idle(port_wr_idle)
    );

    assign cnn_busy = eng_busy;
    always_ff @(posedge clk_axi or negedge rst_n) begin
        if (!rst_n)              cnn_done <= 1'b0;
        else if (start_edge)     cnn_done <= 1'b0;
        else if (eng_done_pulse) cnn_done <= 1'b1;
    end

    // ------------------------------------------------------------------
    // trickle loader: stages 8x32b words into one 32B strobed write
    // ------------------------------------------------------------------
    logic [255:0] stage_data;
    logic [31:0]  stage_strb;
    logic [31:0]  stage_base;      // 32B-aligned target of the staged word
    logic         stage_dirty;

    typedef enum logic [2:0] {L_IDLE, L_WRITE, L_WRITE2, L_READ, L_READ_WAIT} lstate_e;
    lstate_e lstate;
    logic [31:0] pend_addr;        // captured word address for current op
    logic [2:0]  pend_lane;
    logic        pend_store;       // a store waits for the flush write to finish
    logic [31:0] pend_data;

    always_ff @(posedge clk_axi or negedge rst_n) begin
        if (!rst_n) begin
            lstate <= L_IDLE;
            ld_req_valid <= 1'b0;
            ld_req_write <= 1'b0;
            stage_dirty <= 1'b0;
            stage_strb <= '0;
            cnn_words_count <= '0;
            cnn_mem_rack_seq <= 1'b0;
            pend_store <= 1'b0;
        end else begin
            unique case (lstate)
                L_IDLE: begin
                    if (wseq_edge) begin
                        // store cnn_mem_wdata at (cnn_mem_addr - 4): the CSR
                        // auto-increments the address in the same write that
                        // flips wseq
                        automatic logic [31:0] a = cnn_mem_addr - 32'd4;
                        automatic logic [31:0] base = {a[31:5], 5'b0};
                        if (stage_dirty && base != stage_base) begin
                            // different 32B word: flush the stage first
                            ld_req_valid <= 1'b1;
                            ld_req_write <= 1'b1;
                            ld_req_addr  <= stage_base;
                            ld_req_wdata <= stage_data;
                            ld_req_wstrb <= stage_strb;
                            pend_store <= 1'b1;
                            pend_addr <= base;
                            pend_lane <= a[4:2];
                            pend_data <= cnn_mem_wdata;
                            lstate <= L_WRITE;
                        end else begin
                            stage_data[{a[4:2], 5'b0} +: 32] <= cnn_mem_wdata;
                            stage_strb[{a[4:2], 2'b0} +: 4] <= 4'hF;
                            stage_base <= base;
                            stage_dirty <= 1'b1;
                            cnn_words_count <= cnn_words_count + 32'd1;
                            if (a[4:2] == 3'd7) begin
                                // full word: write it out
                                ld_req_valid <= 1'b1;
                                ld_req_write <= 1'b1;
                                ld_req_addr  <= base;
                                ld_req_wdata <= {cnn_mem_wdata, stage_data[223:0]};
                                ld_req_wstrb <= stage_strb | 32'hF000_0000;
                                stage_dirty <= 1'b0;
                                stage_strb <= '0;
                                lstate <= L_WRITE;
                            end
                        end
                    end else if (flush_edge && stage_dirty) begin
                        ld_req_valid <= 1'b1;
                        ld_req_write <= 1'b1;
                        ld_req_addr  <= stage_base;
                        ld_req_wdata <= stage_data;
                        ld_req_wstrb <= stage_strb;
                        stage_dirty <= 1'b0;
                        stage_strb <= '0;
                        lstate <= L_WRITE;
                    end else if (rseq_edge) begin
                        ld_req_valid <= 1'b1;
                        ld_req_write <= 1'b0;
                        ld_req_addr  <= {cnn_mem_addr[31:5], 5'b0};
                        pend_lane <= cnn_mem_addr[4:2];
                        lstate <= L_READ;
                    end
                end
                L_WRITE: begin
                    if (!sel_engine && port_ready && ld_req_valid) begin
                        ld_req_valid <= 1'b0;
                        if (pend_store) begin
                            // now store the word that forced the flush
                            stage_data <= '0;
                            stage_strb <= '0;
                            stage_data[{pend_lane, 5'b0} +: 32] <= pend_data;
                            stage_strb[{pend_lane, 2'b0} +: 4] <= 4'hF;
                            stage_base <= pend_addr;
                            stage_dirty <= 1'b1;
                            pend_store <= 1'b0;
                            cnn_words_count <= cnn_words_count + 32'd1;
                        end
                        lstate <= L_IDLE;
                    end
                end
                L_READ: begin
                    if (!sel_engine && port_ready && ld_req_valid) begin
                        ld_req_valid <= 1'b0;
                        lstate <= L_READ_WAIT;
                    end
                end
                L_READ_WAIT: begin
                    if (!sel_engine && port_resp_valid) begin
                        cnn_mem_rdata <= port_resp_data[{pend_lane, 5'b0} +: 32];
                        cnn_mem_rack_seq <= ~cnn_mem_rack_seq;
                        lstate <= L_IDLE;
                    end
                end
                default: lstate <= L_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
