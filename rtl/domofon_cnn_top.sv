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
//
// CNN v2: the engine now runs on its own clk_cnn (190MHz, a dedicated PLL
// -- see GHRD/scripts/create_cnn_pll.tcl), decoupled from clk_axi (310MHz,
// what the LPDDR4B s0_axi4 mux actually needs). Sharing clk_axi directly,
// the engine landed at ~297-306MHz natively -- short of 310MHz. Moving it
// to its own clock was a fresh timing-closure problem in its own right (new
// PLL/clock tree/CDC bridge changed the fitter's placement for u_cnn_top's
// internals), not a discount inherited from that number: after a DSP-cascade
// scope fix and two per-layer setup multiplies needing their own pipeline
// stages (S_DERIVE1B/S_DERIVE1C in domofon_cnn_engine.sv), clk_cnn's real
// achievable Fmax landed at ~213MHz. That was attributed to an Agilex 5 DSP
// block's own ~3.6ns intrinsic combinational-multiply delay, and it is no
// longer what limits this clock -- measured 2026-08-07, the six worst paths
// in the clk_cnn domain are all one thing:
//
//   u_engine|rs_ix[5] -> u_engine|rs_iy[20..31]
//
// the carry-and-compare chain of the reshape address counters, which are
// 32-bit for image coordinates that never exceed ~2048. No DSP on the path at
// all. So adding pipeline registers inside the DSPs would buy nothing here
// today; narrowing those counters, or computing their compare a cycle ahead,
// is what would. 190MHz gives real margin below the measured 207.81MHz.
// This needs two CDC layers beyond the existing clk_100<->clk_axi
// conduit crossing:
//   1. the engine's memory request/response port: domofon_cnn_mem_cdc.sv
//      (built and verified in isolation earlier; not wired in until now).
//   2. control signals crossing clk_axi<->clk_cnn in both directions
//      (start into the engine; busy/done/layer back out) -- same
//      toggle+2FF-edge-detect / plain-2FF-level discipline already used
//      for the clk_100 conduit in this same file.

`default_nettype none

module domofon_cnn_top (
    // Pre-processor client on the memory port (clk_axi domain), driven by
    // domofon_cnn_preproc_writer. Write-only; it never reads.
    input  wire          pre_req_valid,
    output wire          pre_req_ready,
    input  wire  [31:0]  pre_req_addr,
    input  wire  [255:0] pre_req_wdata,
    input  wire  [31:0]  pre_req_wstrb,
    // The adapter's write-idle, not this client's. Its consumer is the
    // pre-processor's "everything I sent has landed" status bit, which the
    // host reads before starting the engine -- at which point nothing else
    // is writing, so the adapter's idle IS the pre-processor's.
    output wire          pre_wr_idle,

    input  wire         clk_axi,          // LPDDR4B s0_axi4 clock
    input  wire         rst_n,            // cal_ready-derived, axi domain

    input  wire         clk_cnn,          // CNN engine's own clock (190MHz)
    input  wire         rst_cnn_n,        // cnn_pll locked-derived, cnn domain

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
    // Soft reset request, clk_100 domain, level (CONTROL bit 3 in
    // domofon_edge_accel_mm). Rising edge starts the drain-then-reset FSM
    // below. This exists because a server process that dies mid-inference
    // leaves the engine busy forever: nothing else in this design can bring
    // it back, and the board then needs a JTAG reprogram to be usable again.
    input  wire         cnn_soft_rst,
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
    // rst_cnn_n reset synchronizer
    // ------------------------------------------------------------------
    // rst_cnn_n arrives from golden_top.v as a raw combinational AND of
    // cnn_pll_locked (a register inside the PLL primitive itself, clocked by
    // the internal reference clock) and system_reset_n -- fine for
    // asynchronous assertion, but Qsys-generated reset conduits always
    // synchronize their reset INPUT internally before fanning it out, and
    // this raw RTL module didn't. Feeding the unsynchronized signal directly
    // into a wide fanout (every register in this module, plus everything
    // downstream in u_engine/u_mem_cdc) gave Quartus a genuine gate-level
    // path from the PLL's own internal lock-detection logic straight into
    // user registers' clock-enable inputs -- not a bogus/false path, a real
    // one, and it doesn't meet setup (first full build after adding this
    // reset showed 15752 failing endpoints, all through this exact
    // connection). Standard fix: async-assert / sync-deassert through 3
    // flops in the clk_cnn domain, same idiom used throughout this file for
    // every other CDC crossing, before using it as this module's actual
    // internal reset.
    // ------------------------------------------------------------------
    // Soft reset, in two stages and two domains. Driven by the FSM further
    // down; declared here because the gated resets have to exist before the
    // blocks that use them.
    //
    // Two stages because the master must not be pulled down with beats owed
    // to it. Stage one holds only the clk_cnn domain, which stops the engine
    // issuing; once the AXI channels report idle, stage two takes the
    // clk_axi domain too and both come back together.
    //
    // What is deliberately NOT soft-reset: the clk_100 -> clk_axi input
    // synchronisers (start_sync and friends). Clearing those while the host
    // holds a sequence bit high reloads the shift register on release and
    // manufactures an edge -- i.e. a start nobody asked for, running an
    // inference on whatever config happens to be in the registers.
    logic soft_rst_axi;      // stage two, clk_axi domain
    logic soft_rst_cnn_src;  // stage one, asserted in clk_axi, used in clk_cnn

    wire rst_axi_soft_n = rst_n && !soft_rst_axi;

    // The reset synchroniser below stays on the RAW rst_cnn_n, exactly as it
    // was before the soft reset existed. Folding the soft reset into ITS
    // async input is the obvious-looking arrangement and it is wrong twice:
    // it needs soft_rst_cnn, which is produced by a flop that would then need
    // resetting by its own output, and -- measured, not guessed -- it puts a
    // second consumer on the raw PLL-lock signal, which is the pathology this
    // module's header is about. Built that way it produced the design's only
    // failing endpoint: recovery -3.878ns from the PLL's own pll_ctrl_reg
    // into soft_rst_cnn_meta[1].
    logic [2:0] rst_cnn_n_meta;
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) rst_cnn_n_meta <= 3'b000;
        else            rst_cnn_n_meta <= {rst_cnn_n_meta[1:0], 1'b1};
    end
    wire rst_cnn_n_sync = rst_cnn_n_meta[2];

    // Synchronised into clk_cnn against the ALREADY-synchronised reset, which
    // both keeps the PLL path out and breaks the loop.
    logic [1:0] soft_rst_cnn_meta;
    always_ff @(posedge clk_cnn or negedge rst_cnn_n_sync) begin
        if (!rst_cnn_n_sync) soft_rst_cnn_meta <= 2'b00;
        else                 soft_rst_cnn_meta <= {soft_rst_cnn_meta[0], soft_rst_cnn_src};
    end
    wire soft_rst_cnn = soft_rst_cnn_meta[1];

    // What the clk_cnn logic actually resets on: the synchronised power-on
    // reset, plus the soft reset.
    wire rst_cnn_eff_n = rst_cnn_n_sync && !soft_rst_cnn;

    // ------------------------------------------------------------------
    // CDC: 2FF + edge detect on the toggle-sequence bits (clk_100 -> clk_axi)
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
    wire start_edge = start_sync[2] ^ start_sync[1];   // 1-cycle pulse, clk_axi domain
    wire wseq_edge  = wseq_sync[2]  ^ wseq_sync[1];

    // wseq_edge is a one-cycle pulse and the loader only looks at it in
    // L_IDLE, so any store arriving during an AXI write or a read simply
    // vanished. That was harmless while the only writer was the host CSR
    // trickle, which is ~40x slower than this loader's worst case and can
    // never catch it busy. A hardware burst writer can and does: it stalls
    // on every 8th word, exactly when the loader is in L_WRITE.
    //
    // One pending slot is enough and not by luck -- the burst FSM waits for
    // each word's acknowledgement (cnn_words_count advancing) before
    // offering the next, so at most one store can ever be outstanding.
    logic wseq_pending;
    wire rseq_edge  = rseq_sync[2]  ^ rseq_sync[1];
    wire flush_edge = flush_sync[2] ^ flush_sync[1];

    // ------------------------------------------------------------------
    // NEW: start, clk_axi -> clk_cnn (toggle + 2FF + edge, same idiom)
    // ------------------------------------------------------------------
    logic start_toggle_axi;
    always_ff @(posedge clk_axi or negedge rst_axi_soft_n) begin
        if (!rst_axi_soft_n) start_toggle_axi <= 1'b0;
        else if (start_edge) start_toggle_axi <= ~start_toggle_axi;
    end
    logic [2:0] start_toggle_cnn_sync;
    always_ff @(posedge clk_cnn or negedge rst_cnn_eff_n) begin
        if (!rst_cnn_eff_n) start_toggle_cnn_sync <= 3'b000;
        else                 start_toggle_cnn_sync <= {start_toggle_cnn_sync[1:0], start_toggle_axi};
    end
    wire eng_start_cnn = start_toggle_cnn_sync[2] ^ start_toggle_cnn_sync[1];

    // ------------------------------------------------------------------
    // engine (clk_cnn domain)
    // ------------------------------------------------------------------
    logic         eng_req_valid_cnn, eng_req_write_cnn;
    logic [31:0]  eng_req_addr_cnn;
    logic [255:0] eng_req_wdata_cnn;
    logic [31:0]  eng_req_wstrb_cnn;
    logic         eng_req_seq_hint_cnn;
    logic         eng_req_ready_cnn;
    logic         eng_resp_valid_cnn;
    logic [255:0] eng_resp_data_cnn;
    logic         eng_mem_wr_idle_cnn;
    logic         eng_busy_cnn, eng_done_pulse_cnn;
    logic [5:0]   eng_layer_cnn;

    domofon_cnn_engine u_engine (
        .clk(clk_cnn), .rst_n(rst_cnn_eff_n),
        .cfg_blob_base(cnn_blob_base),
        .cfg_bufa(cnn_bufa), .cfg_bufb(cnn_bufb),
        .cfg_bufin(cnn_bufin), .cfg_bufout(cnn_bufout),
        .start(eng_start_cnn), .busy(eng_busy_cnn), .done(eng_done_pulse_cnn),
        .status_layer(eng_layer_cnn),
        .req_valid(eng_req_valid_cnn), .req_ready(eng_req_ready_cnn),
        .req_write(eng_req_write_cnn), .req_addr(eng_req_addr_cnn),
        .req_wdata(eng_req_wdata_cnn), .req_wstrb(eng_req_wstrb_cnn),
        .req_seq_hint(eng_req_seq_hint_cnn),
        .resp_valid(eng_resp_valid_cnn), .resp_data(eng_resp_data_cnn),
        .mem_wr_idle(eng_mem_wr_idle_cnn)
    );

    // ------------------------------------------------------------------
    // NEW: busy, clk_cnn -> clk_axi (plain level, 2FF sync -- glitch-free
    // source, only needed for the sel_engine arbitration mux below and the
    // cnn_busy status output)
    // ------------------------------------------------------------------
    logic [1:0] eng_busy_axi_sync;
    always_ff @(posedge clk_axi or negedge rst_axi_soft_n) begin
        if (!rst_axi_soft_n) eng_busy_axi_sync <= 2'b00;
        else        eng_busy_axi_sync <= {eng_busy_axi_sync[0], eng_busy_cnn};
    end
    wire eng_busy = eng_busy_axi_sync[1];

    // NEW: done, clk_cnn -> clk_axi (toggle + 2FF + edge -- reconstructs
    // the single-cycle done pulse across the domain crossing)
    logic eng_done_toggle_cnn;
    always_ff @(posedge clk_cnn or negedge rst_cnn_eff_n) begin
        if (!rst_cnn_eff_n) eng_done_toggle_cnn <= 1'b0;
        else if (eng_done_pulse_cnn) eng_done_toggle_cnn <= ~eng_done_toggle_cnn;
    end
    logic [2:0] eng_done_toggle_axi_sync;
    always_ff @(posedge clk_axi or negedge rst_axi_soft_n) begin
        if (!rst_axi_soft_n) eng_done_toggle_axi_sync <= 3'b000;
        else        eng_done_toggle_axi_sync <= {eng_done_toggle_axi_sync[1:0], eng_done_toggle_cnn};
    end
    wire eng_done_pulse = eng_done_toggle_axi_sync[2] ^ eng_done_toggle_axi_sync[1];

    // NEW: layer, clk_cnn -> clk_axi (quasi-static bus, changes only once
    // per layer -- plain 2FF sync, same "quasi-static by contract"
    // discipline already applied to the clk_100 conduit's own buses;
    // status/diagnostic only, never used for control-flow correctness)
    logic [5:0] eng_layer_axi_sync0, eng_layer_axi_sync1;
    always_ff @(posedge clk_axi or negedge rst_axi_soft_n) begin
        if (!rst_axi_soft_n) begin
            eng_layer_axi_sync0 <= '0;
            eng_layer_axi_sync1 <= '0;
        end else begin
            eng_layer_axi_sync0 <= eng_layer_cnn;
            eng_layer_axi_sync1 <= eng_layer_axi_sync0;
        end
    end
    assign cnn_layer = eng_layer_axi_sync1;

    // ------------------------------------------------------------------
    // CDC bridge for the engine's memory request/response port
    // (domofon_cnn_mem_cdc.sv -- verified in isolation, wired in here)
    // ------------------------------------------------------------------
    logic         eng_req_valid, eng_req_write;
    logic [31:0]  eng_req_addr;
    logic [255:0] eng_req_wdata;
    logic [31:0]  eng_req_wstrb;
    logic         eng_req_seq_hint;

    // Declared here rather than after the instantiation below purely so this
    // module can be simulated: Quartus resolves declarations first, but a
    // standards-strict front end turns each use-before-declaration into an
    // implicit 1-bit net and then rejects the 32-bit part-select on
    // port_resp_data. Moving the declarations up is the whole fix -- no
    // logic changes -- and it is what let this path get a testbench at all.
    logic         ld_req_valid, ld_req_write;
    logic [31:0]  ld_req_addr;
    logic [255:0] ld_req_wdata;
    logic [31:0]  ld_req_wstrb;

    logic         port_ready, port_resp_valid;
    logic [255:0] port_resp_data;
    logic         port_wr_idle;
    wire          port_rd_idle;

    // Shared adapter port, three clients now.
    //
    // The pre-processor DOES write while the engine runs, and an earlier
    // version of this comment claimed it could not. It produces the input for
    // the NEXT detection, out of the frame stream, and the host deliberately
    // starts SFace inside that same frame pass so the inference overlaps the
    // Sobel/Hough work. So the two are concurrent by design, not by accident.
    //
    // That is why the engine's ownership is per request rather than for its
    // whole run. The pre-processor has one line of buffering: it emits 32
    // bytes about every 240ns of clk_100 and the pixel stream stalls the
    // moment it cannot place one. Handing the engine the port for the 54ms an
    // SFace inference takes would stall the frame pass behind exactly the
    // work it was arranged to overlap with. Per request, the engine still
    // wins every cycle it asks for anything.
    //
    // Responses are a different question and stay with the engine for the
    // whole run: an R beat arrives cycles after the request that asked for it,
    // on a cycle the engine may not be asking for anything, and routing those
    // by the current grant would drop them.
    //
    // Note for anyone adding a fourth client: mem_wr_idle below is the
    // ADAPTER's, not any one client's, and the engine uses it as a
    // read-after-write barrier at two points per inference. It needs an
    // instant of write-idle, not a quiet period -- which the pre-processor's
    // duty cycle leaves in every gap between its writes. A client that wrote
    // back to back would hold that barrier shut; this one cannot, because the
    // pixel rate it is fed at is what paces it.
    // eng_busy arrives here as the second stage of a synchronizer with wide
    // fanout, and the grant it feeds now has an AND in front of it that the
    // wholesale version did not. On a 310MHz clock that closed at +0.013ns
    // before, one extra level was enough: 8 endpoints failed at -0.031ns from
    // eng_busy_axi_sync[1] into the AXI adapter's prefetch address.
    //
    // A register of its own costs nothing that matters. Ownership is
    // quasi-static -- it holds for the 54ms of an inference -- so moving its
    // edges one clk_axi cycle later only means the pre-processor keeps its
    // grant one cycle into a run and the loader waits one cycle after one.
    // Responses cannot be affected: the first one of a run is many cycles
    // behind the first request, which is itself behind eng_busy rising.
    logic eng_owns;
    always_ff @(posedge clk_axi or negedge rst_axi_soft_n) begin
        if (!rst_axi_soft_n) eng_owns <= 1'b0;
        else        eng_owns <= eng_busy;
    end
    // The pre-processor's request reaches this mux from the other side of the
    // die: its CDC lives in golden_top, next to the accelerator's clock, while
    // the AXI adapter is here. A mux settles when its LAST input arrives, so a
    // far-away input delays the engine's path through the same mux -- measured
    // as 71 endpoints failing on the 310MHz clock, none of them the
    // pre-processor's own.
    //
    // One entry of buffering fixes it and costs the block nothing: it is the
    // only client with no deadline. Standard skid discipline -- the entry is
    // free when it is empty or being drained this cycle, and if both happen at
    // once the accept wins, which is a back-to-back handoff.
    logic         pre_q_valid;
    logic [31:0]  pre_q_addr;
    logic [255:0] pre_q_wdata;
    logic [31:0]  pre_q_wstrb;

    wire          sel_engine = eng_owns && eng_req_valid;
    wire          sel_pre    = !sel_engine && pre_q_valid;
    wire          pre_q_free = !pre_q_valid || (sel_pre && port_ready);

    always_ff @(posedge clk_axi or negedge rst_n) begin
        if (!rst_n) begin
            pre_q_valid <= 1'b0;
            pre_q_addr  <= '0;
            pre_q_wdata <= '0;
            pre_q_wstrb <= '0;
        end else begin
            if (sel_pre && port_ready) pre_q_valid <= 1'b0;
            if (pre_req_valid && pre_q_free) begin
                pre_q_valid <= 1'b1;
                pre_q_addr  <= pre_req_addr;
                pre_q_wdata <= pre_req_wdata;
                pre_q_wstrb <= pre_req_wstrb;
            end
        end
    end

    domofon_cnn_mem_cdc u_mem_cdc (
        .clk_cnn(clk_cnn), .rst_cnn_n(rst_cnn_eff_n),
        .eng_req_valid(eng_req_valid_cnn), .eng_req_ready(eng_req_ready_cnn),
        .eng_req_write(eng_req_write_cnn), .eng_req_addr(eng_req_addr_cnn),
        .eng_req_wdata(eng_req_wdata_cnn), .eng_req_wstrb(eng_req_wstrb_cnn),
        .eng_req_seq_hint(eng_req_seq_hint_cnn),
        .eng_resp_valid(eng_resp_valid_cnn), .eng_resp_data(eng_resp_data_cnn),
        .eng_mem_wr_idle(eng_mem_wr_idle_cnn),

        // Both sides of this bridge take the soft reset together. Resetting
        // one end of a toggle handshake and not the other is what invents
        // phantom requests -- the clk_cnn end is gated through
        // rst_cnn_eff_n, so this end has to be gated too.
        .clk_axi(clk_axi), .rst_axi_n(rst_axi_soft_n),
        .axi_req_valid(eng_req_valid), .axi_req_ready(sel_engine ? port_ready : 1'b0),
        .axi_req_write(eng_req_write), .axi_req_addr(eng_req_addr),
        .axi_req_wdata(eng_req_wdata), .axi_req_wstrb(eng_req_wstrb),
        .axi_req_seq_hint(eng_req_seq_hint),
        .axi_resp_valid(eng_owns ? port_resp_valid : 1'b0),
        .axi_resp_data(port_resp_data),
        .axi_wr_idle(port_wr_idle)
    );

    // ------------------------------------------------------------------
    // adapter (clk_axi domain, unchanged)
    // ------------------------------------------------------------------

    // shared adapter port: engine owns it while busy, loader otherwise
    wire         req_valid  = sel_engine ? eng_req_valid :
                              sel_pre    ? pre_q_valid   : ld_req_valid;
    wire         req_write  = sel_engine ? eng_req_write :
                              sel_pre    ? 1'b1          : ld_req_write;
    wire [31:0]  req_addr   = sel_engine ? eng_req_addr  :
                              sel_pre    ? pre_q_addr    : ld_req_addr;
    wire [255:0] req_wdata  = sel_engine ? eng_req_wdata :
                              sel_pre    ? pre_q_wdata   : ld_req_wdata;
    wire [31:0]  req_wstrb  = sel_engine ? eng_req_wstrb :
                              sel_pre    ? pre_q_wstrb   : ld_req_wstrb;
    wire         req_hint   = sel_engine ? eng_req_seq_hint : 1'b0;

    assign pre_req_ready = pre_q_free;

    // What the adapter compares against its prefetch head. The pre-processor
    // is write-only, so it has no business in this mux -- and this mux feeds a
    // 32-bit equality that gates req_ready and updates pf_addr in the same
    // cycle, which is the 310MHz clock's critical path. Keeping it two-way is
    // worth more than it looks: putting the third client in it cost 426
    // violated endpoints.
    wire [31:0]  req_raddr = sel_engine ? eng_req_addr : ld_req_addr;
    assign pre_wr_idle   = port_wr_idle;

    // ------------------------------------------------------------------
    // Soft reset FSM (clk_axi domain, and reset by rst_n alone -- it must
    // survive the reset it is generating).
    // ------------------------------------------------------------------
    localparam SR_IDLE = 2'd0, SR_DRAIN = 2'd1, SR_HOLD = 2'd2;
    // Drain bound: single-beat bursts to LPDDR4B come back in tens of
    // cycles, so 4095 clk_axi (~13us at 310MHz) is a backstop, not a budget.
    // It is a backstop rather than a hang because bready is tied high and
    // rready comes out of reset high -- late responses are absorbed either
    // way, they just are not counted.
    localparam SR_DRAIN_MAX = 12'd4095;

    logic [1:0]  sr_state;
    logic [11:0] sr_count;
    logic [2:0]  soft_req_sync;
    always_ff @(posedge clk_axi or negedge rst_n) begin
        if (!rst_n) soft_req_sync <= 3'b000;
        else        soft_req_sync <= {soft_req_sync[1:0], cnn_soft_rst};
    end
    wire soft_req_rise = soft_req_sync[1] && !soft_req_sync[2];

    always_ff @(posedge clk_axi or negedge rst_n) begin
        if (!rst_n) begin
            sr_state         <= SR_IDLE;
            sr_count         <= '0;
            soft_rst_axi     <= 1'b0;
            soft_rst_cnn_src <= 1'b0;
        end else begin
            unique case (sr_state)
                SR_IDLE: begin
                    soft_rst_axi     <= 1'b0;
                    soft_rst_cnn_src <= 1'b0;
                    if (soft_req_rise) begin
                        soft_rst_cnn_src <= 1'b1;   // stop the engine first
                        sr_count         <= '0;
                        sr_state         <= SR_DRAIN;
                    end
                end
                SR_DRAIN: begin
                    sr_count <= sr_count + 12'd1;
                    if ((port_wr_idle && port_rd_idle) || sr_count == SR_DRAIN_MAX) begin
                        soft_rst_axi <= 1'b1;
                        sr_count     <= '0;
                        sr_state     <= SR_HOLD;
                    end
                end
                SR_HOLD: begin
                    sr_count <= sr_count + 12'd1;
                    // 64 clk_axi is comfortably more than the 3-flop clk_cnn
                    // chain needs to see the assertion at 190MHz.
                    if (sr_count == 12'd63) begin
                        soft_rst_axi     <= 1'b0;
                        soft_rst_cnn_src <= 1'b0;
                        sr_state         <= SR_IDLE;
                    end
                end
                default: sr_state <= SR_IDLE;
            endcase
        end
    end

    domofon_cnn_axi u_axi (
        .clk(clk_axi), .rst_n(rst_axi_soft_n),
        .req_valid(req_valid), .req_ready(port_ready), .req_write(req_write),
        .req_addr(req_addr), .req_raddr(req_raddr),
        .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .req_seq_hint(req_hint),
        .resp_valid(port_resp_valid), .resp_data(port_resp_data),
        .wr_idle(port_wr_idle), .rd_idle(port_rd_idle),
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

    assign cnn_busy = eng_busy;
    always_ff @(posedge clk_axi or negedge rst_axi_soft_n) begin
        if (!rst_axi_soft_n)              cnn_done <= 1'b0;
        else if (start_edge)     cnn_done <= 1'b0;
        else if (eng_done_pulse) cnn_done <= 1'b1;
    end

    // ------------------------------------------------------------------
    // trickle loader: stages 8x32b words into one 32B strobed write
    // (clk_axi domain, unchanged)
    // ------------------------------------------------------------------
    logic [255:0] stage_data;
    logic [31:0]  stage_strb;
    logic [31:0]  stage_base;      // 32B-aligned target of the staged word
    logic         stage_dirty;

    typedef enum logic [2:0] {L_IDLE, L_WRITE, L_WRITE2, L_READ, L_READ_WAIT} lstate_e;
    lstate_e lstate;
    logic [31:0] pend_addr;        // captured word address for current op
    logic [2:0]  pend_lane;

    // Read-side staging word, the mirror of stage_data/stage_base above.
    //
    // The loader answered every 32-bit read with its own 256-bit port
    // transaction: one full memory round trip per FOUR BYTES. Measured on the
    // board at 285ns per word -- 28 cycles of LPDDR4B latency, exposed in
    // full, eight times per 32-byte line -- which is why reading YuNet's
    // detection heads (645KB) took 46ms, about 14MB/s against the 0.67GB/s
    // the engine itself sustains through the same port.
    //
    // A consecutive walk now costs one transaction per EIGHT words. Held only
    // while nothing can have changed underneath: any loader write, a staged
    // write flush, or the engine taking the port all drop it.
    logic [255:0] rstage_data;
    logic [31:0]  rstage_base;
    logic         rstage_valid;
    logic        pend_store;       // a store waits for the flush write to finish
    logic [31:0] pend_data;

    always_ff @(posedge clk_axi or negedge rst_axi_soft_n) begin
        if (!rst_axi_soft_n) begin
            lstate <= L_IDLE;
            wseq_pending <= 1'b0;
            ld_req_valid <= 1'b0;
            ld_req_write <= 1'b0;
            stage_dirty <= 1'b0;
            rstage_valid <= 1'b0;
            stage_strb <= '0;
            cnn_words_count <= '0;
            cnn_mem_rack_seq <= 1'b0;
            pend_store <= 1'b0;
        end else begin
            // Consumed exactly where L_IDLE acts on it, below.
            automatic logic wseq_consume = (lstate == L_IDLE) && wseq_pending;
            if (wseq_edge)   wseq_pending <= 1'b1;
            if (wseq_consume) wseq_pending <= 1'b0;
            // A store arriving in the same cycle one is consumed keeps the
            // slot set rather than being dropped by the clear.
            if (wseq_edge && wseq_consume) wseq_pending <= 1'b1;

            unique case (lstate)
                L_IDLE: begin
                    if (wseq_pending) begin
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
                        automatic logic [31:0] rbase = {cnn_mem_addr[31:5], 5'b0};
                        if (rstage_valid && rbase == rstage_base) begin
                            // already held: answer without touching memory
                            cnn_mem_rdata    <= rstage_data[{cnn_mem_addr[4:2], 5'b0} +: 32];
                            cnn_mem_rack_seq <= ~cnn_mem_rack_seq;
                        end else begin
                            ld_req_valid <= 1'b1;
                            ld_req_write <= 1'b0;
                            ld_req_addr  <= rbase;
                            pend_addr <= rbase;
                            pend_lane <= cnn_mem_addr[4:2];
                            lstate <= L_READ;
                        end
                    end
                end
                L_WRITE: begin
                    // eng_owns, not sel_engine: the loader must stay out for
                    // the engine's whole run, not merely on the cycles it is
                    // asking. Its reads share the response path.
                    if (!eng_owns && !sel_pre && port_ready && ld_req_valid) begin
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
                    // eng_owns for the same reason as L_WRITE, and here it is
                    // load-bearing rather than tidy: responses are routed to
                    // the engine's CDC for its whole run, so a loader read
                    // issued mid-run would have its answer delivered to the
                    // engine as well as read here.
                    if (!eng_owns && port_ready && ld_req_valid) begin
                        ld_req_valid <= 1'b0;
                        lstate <= L_READ_WAIT;
                    end
                end
                L_READ_WAIT: begin
                    if (!eng_owns && port_resp_valid) begin
                        cnn_mem_rdata <= port_resp_data[{pend_lane, 5'b0} +: 32];
                        cnn_mem_rack_seq <= ~cnn_mem_rack_seq;
                        // keep the whole line: the next seven words of a
                        // consecutive walk come out of here
                        rstage_data  <= port_resp_data;
                        rstage_base  <= pend_addr;
                        rstage_valid <= 1'b1;
                        lstate <= L_IDLE;
                    end
                end
                default: lstate <= L_IDLE;
            endcase

            // Placed AFTER the case so invalidation always wins: a store
            // landing in the same cycle a read response arrives must not
            // leave a line that no longer matches memory. eng_owns covers
            // the engine writing its layer outputs.
            if (wseq_edge || eng_owns) rstage_valid <= 1'b0;
        end
    end

endmodule

`default_nettype wire
