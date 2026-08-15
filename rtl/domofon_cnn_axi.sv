// domofon_cnn_axi -- bridges the CNN engine's single-word memory port onto
// the LPDDR4B s0_axi4 interface (same signal shape the bringup master
// uses: 30-bit address, 256-bit data, AXI4 incr bursts).
//
// Reads: a sequential prefetcher. When the engine's req_seq_hint is set,
// a read miss issues an INCR burst of PF_LEN beats into a FIFO; the
// engine's subsequent consecutive reads pop it with zero latency. A miss
// (address != expected next) drops the FIFO and issues a fresh burst.
// With hint clear, single-beat reads bypass the FIFO entirely.
//
// Writes: posted with strobes, up to MaxWr outstanding (single AXI ID, so
// they stay ordered); wr_idle reports all B responses received -- the
// sequencer uses it as its read-after-write barrier at layer boundaries.

`default_nettype none

module domofon_cnn_axi #(
    // 32 beats (1KB), was 16. The stall this attacks is at the BURST
    // BOUNDARY: ar_busy blocks a fresh AR until the current burst's RLAST, so
    // every time the FIFO drains the engine eats the full memory latency
    // again. Doubling the burst halves how often that happens.
    //
    // Why this and not multi-outstanding reads: same target, far less risk on
    // a path where a bug returns wrong inference results silently rather than
    // failing. Writes already pipeline to MaxWr and cost ~0; reads allow one
    // burst and cost 24% of engine time, on a port at 12% of its ceiling --
    // so the headroom is latency, and a longer burst spends it directly.
    //
    // 32 x 32B = 1KB, well inside AXI4's 256-beat limit.
    parameter int PF_LEN = 32,
    parameter int MaxWr  = 8
) (
    input  wire          clk,
    input  wire          rst_n,

    // engine port
    input  wire          req_valid,
    output logic         req_ready,
    input  wire          req_write,
    input  wire  [31:0]  req_addr,
    // The address of whichever client could be READING. Every use of it below
    // sits under !req_write, so it only has to equal req_addr on read cycles
    // -- and that lets the caller keep write-only clients out of the mux that
    // feeds the prefetch comparator.
    //
    // That comparator is this design's critical path on the 310MHz clock: a
    // 32-bit equality whose result gates req_ready and updates pf_addr in the
    // same cycle. Widening its input mux from two clients to three moved 426
    // endpoints into violation. Tie this to req_addr for the old behaviour.
    input  wire  [31:0]  req_raddr,
    input  wire  [255:0] req_wdata,
    input  wire  [31:0]  req_wstrb,
    input  wire          req_seq_hint,
    output logic         resp_valid,
    output logic [255:0] resp_data,
    output logic         wr_idle,
    // rd_idle completes the pair: wr_idle alone says nothing about the read
    // channel, and a soft reset that fires with a burst still owed beats
    // would drop them on the floor. Both must be true before the reset FSM
    // in domofon_cnn_top is allowed to pull the master down.
    output wire          rd_idle,

    // AXI4 manager (matches emif_lpddr4b_s0_axi4 flat wiring)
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

    // static AXI attributes
    assign m_axi_awburst = 2'b01;    // INCR
    assign m_axi_awid    = 7'd1;
    assign m_axi_awlock  = 1'b0;
    assign m_axi_awqos   = 4'd0;
    assign m_axi_awsize  = 3'd5;     // 32B
    assign m_axi_awuser  = 14'd0;
    assign m_axi_awprot  = 3'd0;
    assign m_axi_arburst = 2'b01;
    assign m_axi_arid    = 7'd1;
    assign m_axi_arlock  = 1'b0;
    assign m_axi_arqos   = 4'd0;
    assign m_axi_arsize  = 3'd5;
    assign m_axi_aruser  = 14'd0;
    assign m_axi_arprot  = 3'd0;
    assign m_axi_bready  = 1'b1;

    // ------------------------------------------------------------------
    // write path: one in flight on AW/W (simple), MaxWr posted via B count
    // ------------------------------------------------------------------
    logic [3:0] wr_outstanding;
    wire        wr_ch_busy = m_axi_awvalid || m_axi_wvalid;
    assign wr_idle = (wr_outstanding == 4'd0) && !wr_ch_busy;

    // ------------------------------------------------------------------
    // read prefetch FIFO
    // ------------------------------------------------------------------
    // Pointer width follows PF_LEN instead of being a literal 5 with a [3:0]
    // index. It was pinned to 16 beats in four places, so PF_LEN could not
    // actually be swept -- and the read path is where 24% of engine time
    // goes, on a memory port running at 12% of its ceiling, so sweeping it is
    // exactly the experiment worth being able to run.
    localparam int PF_AW = $clog2(PF_LEN);
    logic [255:0] pf_data [PF_LEN];
    logic [PF_AW:0] pf_wr, pf_rd;
    logic [31:0]  pf_addr;         // address of FIFO head (pf_rd entry)
    logic         ar_busy;         // burst issued, beats pending
    logic         single_pending;  // non-seq single read awaiting data
    logic         first_pending;   // first beat of a fresh burst owed to engine
    assign rd_idle = !ar_busy && !single_pending && !first_pending;

    wire          pf_nonempty = (pf_wr != pf_rd);
    wire          rd_hit = pf_nonempty && (req_raddr == pf_addr);

    // a read is accepted only when it can be served: an immediate FIFO hit,
    // or the channel is free to issue a fresh transfer for it
    assign req_ready = req_write
        ? (!wr_ch_busy && wr_outstanding < 4'(MaxWr))
        : (!single_pending && !first_pending && (rd_hit || !ar_busy));

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_axi_awvalid <= 1'b0;
            m_axi_wvalid  <= 1'b0;
            wr_outstanding<= '0;
            m_axi_arvalid <= 1'b0;
            ar_busy       <= 1'b0;
            pf_wr <= '0;
            pf_rd <= '0;
            single_pending <= 1'b0;
            first_pending  <= 1'b0;
            resp_valid <= 1'b0;
            m_axi_rready <= 1'b1;
        end else begin
            resp_valid <= 1'b0;

            // ---- write channel ----
            if (m_axi_awvalid && m_axi_awready)
                m_axi_awvalid <= 1'b0;
            if (m_axi_wvalid && m_axi_wready)
                m_axi_wvalid <= 1'b0;
            if (m_axi_bvalid && !(req_valid && req_ready && req_write))
                wr_outstanding <= wr_outstanding - 4'd1;

            if (req_valid && req_ready && req_write) begin
                m_axi_awvalid <= 1'b1;
                m_axi_awaddr  <= req_addr[29:0];
                m_axi_awlen   <= 8'd0;
                m_axi_wvalid  <= 1'b1;
                m_axi_wdata   <= req_wdata;
                m_axi_wstrb   <= req_wstrb;
                m_axi_wlast   <= 1'b1;
                if (!m_axi_bvalid)
                    wr_outstanding <= wr_outstanding + 4'd1;
            end

            // ---- read data return ----
            if (m_axi_rvalid && m_axi_rready) begin
                if (single_pending) begin
                    resp_valid <= 1'b1;
                    resp_data  <= m_axi_rdata;
                    single_pending <= 1'b0;
                    ar_busy <= 1'b0;
                end else if (first_pending) begin
                    // head beat of a fresh burst goes straight to the engine
                    resp_valid <= 1'b1;
                    resp_data  <= m_axi_rdata;
                    first_pending <= 1'b0;
                    if (m_axi_rlast) ar_busy <= 1'b0;
                end else begin
                    pf_data[pf_wr[PF_AW-1:0]] <= m_axi_rdata;
                    pf_wr <= pf_wr + 1'b1;
                    if (m_axi_rlast) ar_busy <= 1'b0;
                end
            end

            if (m_axi_arvalid && m_axi_arready)
                m_axi_arvalid <= 1'b0;

            // ---- engine read requests ----
            if (req_valid && req_ready && !req_write) begin
                if (rd_hit) begin
                    resp_valid <= 1'b1;
                    resp_data  <= pf_data[pf_rd[PF_AW-1:0]];
                    pf_rd <= pf_rd + 1'b1;
                    pf_addr <= pf_addr + 32'd32;
                end else begin
                    // !ar_busy guaranteed by req_ready: flush + fresh transfer
                    pf_wr <= '0;
                    pf_rd <= '0;
                    m_axi_arvalid <= 1'b1;
                    m_axi_araddr  <= req_raddr[29:0];
                    ar_busy <= 1'b1;
                    if (req_seq_hint) begin
                        m_axi_arlen   <= 8'(PF_LEN - 1);
                        first_pending <= 1'b1;
                        pf_addr <= req_raddr + 32'd32;
                    end else begin
                        m_axi_arlen    <= 8'd0;
                        single_pending <= 1'b1;
                    end
                end
            end
        end
    end

endmodule

`default_nettype wire
