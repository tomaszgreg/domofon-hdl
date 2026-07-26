// domofon_cnn_mem_cdc -- clock-domain bridge for the CNN engine's memory
// port, letting domofon_cnn_engine run on its own (slower, timing-closed)
// clock while domofon_cnn_axi/the LPDDR4B s0_axi4 mux stay on clk_axi
// (310MHz).
//
// EXPERIMENT (2026-07-25): real-hardware measurement found the CNN
// engine's memory traffic runs at ~0.08-0.09 GB/s average -- over 100x
// below the AXI4 interface's ~9.9 GB/s theoretical peak, despite the
// access pattern being purely sequential (weights in blob order,
// activations in row-major NHWC order, no scatter). Root cause: the
// engine issues single-outstanding reads (domofon_cnn_engine.sv's own
// comment: "single outstanding read"), and THIS module's original design
// paid a full clk_cnn<->clk_axi toggle-handshake round trip for EVERY
// individual 32B beat -- even though domofon_cnn_axi.sv already runs a
// 16-beat/512B burst prefetch (req_seq_hint) that serves consecutive
// beats with zero AXI-side latency. The prefetch FIFO's benefit was being
// thrown away by re-crossing the CDC boundary per beat instead of per
// burst.
//
// Fix: for req_seq_hint=1 reads, this module now maintains its OWN
// prefetch buffer on the clk_cnn side (cnn_buf[]). A miss triggers a bulk
// fetch: the axi-side FSM issues 16 back-to-back single-beat
// request/response cycles to domofon_cnn_axi.sv (all within clk_axi, no
// CDC cost per beat -- the first one misses domofon_cnn_axi's own FIFO
// and triggers its real burst read, the remaining 15 hit it with 1-cycle
// latency each), stages the whole 512B block, then crosses it to clk_cnn
// in ONE wide toggle-handshake (a plain register hold, same discipline as
// the narrower single-beat crossing below, just 16x wider). Subsequent
// sequential reads within that block are served directly from cnn_buf --
// zero further CDC crossings -- until the buffer is exhausted or a
// non-matching address forces a fresh bulk fetch.
//
// domofon_cnn_axi.sv is UNCHANGED: this module just drives its existing
// single-beat req_valid/req_ready/resp_valid port 16 times in a row
// instead of once, which is exactly the access pattern its own prefetch
// FIFO was already built to serve.
//
// Writes and req_seq_hint=0 reads (the DW pixel feed with channel stride,
// per domofon_cnn_engine.sv) keep the ORIGINAL single-beat toggle path
// unchanged below -- low volume, and correctness-proven in isolation
// (tb_domofon_cnn_mem_cdc.sv, thousands of ops, zero mismatches).
//
// Protocol contract carried over unchanged from domofon_cnn_engine's port:
//   read : req_valid/req_ready, !req_write -> one resp_valid/resp_data
//   write: req_valid/req_ready, req_write, wdata+wstrb, fire-and-forget
// req_ready pulses exactly one eng-domain cycle per accepted request;
// resp_valid pulses exactly one eng-domain cycle per completed read.

`default_nettype none

module domofon_cnn_mem_cdc (
    // ---- engine side (clk_cnn domain) ----
    input  wire          clk_cnn,
    input  wire          rst_cnn_n,

    input  wire          eng_req_valid,
    output wire          eng_req_ready,
    input  wire          eng_req_write,
    input  wire  [31:0]  eng_req_addr,
    input  wire  [255:0] eng_req_wdata,
    input  wire  [31:0]  eng_req_wstrb,
    input  wire          eng_req_seq_hint,
    output logic          eng_resp_valid,
    output wire  [255:0]  eng_resp_data,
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

    localparam int BurstLen = 16;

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
    // clk_cnn-side burst buffer: serves req_seq_hint=1 reads after the
    // first beat of a run with zero further CDC crossings.
    // ------------------------------------------------------------------
    // WINDOWED buffer (round 4): the buffer holds one naturally-aligned
    // 512B window and serves ANY beat inside it, rather than only the one
    // strictly-next sequential address. Two reasons:
    //  - the DW activation feed walks pixels with a channel stride
    //    (in_cpad bytes apart, not consecutive), so strict-sequential
    //    matching never hit and every beat fell back to the single-beat
    //    path -- measured ~50 cycles/beat, which is why the strided DW
    //    layers (L03/L05/L07) dominated the DW time.
    //  - it costs nothing: same 16 entries, the compare just moves from
    //    "== next address" to "same window", and the index becomes a
    //    slice of the address instead of a running counter.
    // The window lives in ONE dual-clock RAM, written a beat at a time from
    // clk_axi as the burst arrives and read a beat at a time from clk_cnn.
    //
    // It used to be two 256-bit x 16 REGISTER arrays -- axi_burst_stage
    // gathered on clk_axi, then copied wholesale (4096 bits in one cycle)
    // into cnn_buf on clk_cnn. That cost 5,350 ALMs and 9,155 registers,
    // 11% of the device, for what is simply a 512-byte buffer; Quartus's
    // congestion report also put u_mem_cdc among the worst-routed
    // hierarchies. A RAM removes both arrays AND the wide copy.
    //
    // Safe without a second buffer because a gather only ever starts on a
    // MISS, and on a miss the engine stalls (eng_req_ready low) holding the
    // same address until the data lands -- so clk_cnn never reads the
    // window while clk_axi is refilling it. The existing toggle handshake
    // still gates first access until all BurstLen beats are written.
    logic [255:0] win_mem [BurstLen];
    logic [31:0]  cnn_buf_base;   // 512B-aligned base of the held window
    logic         cnn_buf_valid;

    localparam logic [31:0] WinMask = ~32'(BurstLen*32 - 1);

    wire is_bulk_read = eng_req_valid && !eng_req_write && eng_req_seq_hint;
    wire [31:0] req_win_base = eng_req_addr & WinMask;
    // gated on is_bulk_read itself: without this, a stale eng_req_addr
    // (e.g. during a write, or while eng_req_valid is low) could
    // coincidentally match the held window and spuriously fire a response
    // for a request that was never actually made.
    wire buf_hit  = is_bulk_read && cnn_buf_valid && (req_win_base == cnn_buf_base);
    wire [3:0] buf_idx = eng_req_addr[8:5];   // beat within the window

    // ------------------------------------------------------------------
    // ORIGINAL single-beat path: writes and req_seq_hint=0 reads only.
    // Unchanged from the pre-experiment design.
    // ------------------------------------------------------------------
    logic         req_toggle_cnn;
    logic         req_write_hold;
    logic [31:0]  req_addr_hold;
    logic [255:0] req_wdata_hold;
    logic [31:0]  req_wstrb_hold;
    logic         req_seq_hint_hold;
    logic         req_pending_cnn;

    wire single_beat_fire = eng_req_valid && !req_pending_cnn &&
                             (eng_req_write || !eng_req_seq_hint);

    // cache coherency: a write anywhere invalidates the whole cnn_buf,
    // otherwise a later sequential read could serve a stale pre-write
    // value cached from an earlier bulk fetch. Coarse (whole-buffer, not
    // per-address) but writes are far rarer than reads in this engine's
    // real traffic pattern (docs/fpga_cnn_perf_investigation.md), and in
    // production usage writes to a buffer's address range only happen
    // between layers, when the buffer is already stale/exhausted anyway
    // -- this exists to make the coarse case provably safe, not because
    // it's expected to cost much in practice.
    wire write_fire = single_beat_fire && eng_req_write;

    logic       req_ack_toggle_axi;
    logic [2:0] req_ack_sync_cnn;
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) req_ack_sync_cnn <= 3'b000;
        else            req_ack_sync_cnn <= {req_ack_sync_cnn[1:0], req_ack_toggle_axi};
    end
    wire req_ack_edge_cnn = req_ack_sync_cnn[2] ^ req_ack_sync_cnn[1];

    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) begin
            req_toggle_cnn  <= 1'b0;
            req_pending_cnn <= 1'b0;
        end else begin
            if (single_beat_fire) begin
                req_toggle_cnn    <= ~req_toggle_cnn;
                req_write_hold    <= eng_req_write;
                req_addr_hold     <= eng_req_addr;
                req_wdata_hold    <= eng_req_wdata;
                req_wstrb_hold    <= eng_req_wstrb;
                req_seq_hint_hold <= eng_req_seq_hint;
                req_pending_cnn   <= 1'b1;
            end else if (eng_req_ready && req_pending_cnn) begin
                req_pending_cnn <= 1'b0;
            end
        end
    end

    logic [2:0] req_toggle_axi_sync;
    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) req_toggle_axi_sync <= 3'b000;
        else            req_toggle_axi_sync <= {req_toggle_axi_sync[1:0], req_toggle_cnn};
    end
    wire req_edge_axi = req_toggle_axi_sync[2] ^ req_toggle_axi_sync[1];

    // ------------------------------------------------------------------
    // NEW bulk-fetch path: req_seq_hint=1 reads that miss cnn_buf.
    // ------------------------------------------------------------------
    logic         bulk_req_toggle_cnn;
    logic [31:0]  bulk_addr_hold;     // window base being fetched (aligned)
    logic [3:0]   bulk_idx_hold;      // beat inside it the engine asked for
    logic         bulk_pending_cnn;   // fetch handed off, awaiting the data

    // !eng_req_ready guards against re-triggering on the SAME still-valid
    // request the cycle after it was just answered (via buf_hit or a
    // fresh bulk-data landing): eng_req_valid/addr don't change until the
    // engine sees eng_req_ready and clears them one cycle later, so
    // without this guard a just-served request would look like a fresh
    // miss (its address no longer matches the now-advanced cnn_buf_addr)
    // and spuriously kick off a redundant bulk fetch for stale data.
    wire bulk_fire = is_bulk_read && !buf_hit && !bulk_pending_cnn && !eng_req_ready;

    logic       bulk_data_toggle_axi;
    logic [2:0] bulk_data_sync_cnn;
    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) bulk_data_sync_cnn <= 3'b000;
        else            bulk_data_sync_cnn <= {bulk_data_sync_cnn[1:0], bulk_data_toggle_axi};
    end
    wire bulk_data_edge_cnn = bulk_data_sync_cnn[2] ^ bulk_data_sync_cnn[1];

    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) begin
            bulk_req_toggle_cnn <= 1'b0;
            bulk_pending_cnn    <= 1'b0;
        end else begin
            if (bulk_fire) begin
                bulk_req_toggle_cnn <= ~bulk_req_toggle_cnn;
                bulk_addr_hold      <= req_win_base;   // fetch the whole window
                bulk_idx_hold       <= buf_idx;
                bulk_pending_cnn    <= 1'b1;
            end else if (bulk_data_edge_cnn && bulk_pending_cnn) begin
                bulk_pending_cnn <= 1'b0;
            end
        end
    end

    logic [2:0] bulk_req_toggle_axi_sync;
    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) bulk_req_toggle_axi_sync <= 3'b000;
        else            bulk_req_toggle_axi_sync <= {bulk_req_toggle_axi_sync[1:0], bulk_req_toggle_cnn};
    end
    wire bulk_req_edge_axi = bulk_req_toggle_axi_sync[2] ^ bulk_req_toggle_axi_sync[1];

    // axi-side burst-gather FSM: on a bulk-fetch request, drive BurstLen
    // back-to-back single-beat req_valid/resp_valid cycles at
    // domofon_cnn_axi.sv (same seq_hint=1 protocol it already serves for
    // the engine directly -- beat 0 misses its prefetch FIFO and triggers
    // a real 16-beat AXI4 burst read; beats 1..15 hit that FIFO with
    // 1-cycle latency each). Fully serialized with the single-beat path
    // below via axi_owner (only one of the two drives axi_req_valid at a
    // time) since they share the same physical axi_req_* port.
    typedef enum logic [1:0] {AB_IDLE, AB_ISSUE, AB_WAIT} bulk_axi_state_e;
    bulk_axi_state_e bulk_axi_state;
    logic [4:0]   bulk_beat;         // 0..15 while gathering
    logic         axi_owner_bulk;    // 1 while the bulk FSM drives axi_req_*

    // window RAM write port (clk_axi): one beat per accepted response
    wire         win_we    = (bulk_axi_state == AB_WAIT) && axi_resp_valid;
    wire [3:0]   win_waddr = bulk_beat[3:0];
    always_ff @(posedge clk_axi) begin
        if (win_we) win_mem[win_waddr] <= axi_resp_data;
    end

    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) begin
            bulk_axi_state       <= AB_IDLE;
            bulk_beat            <= '0;
            axi_owner_bulk       <= 1'b0;
            bulk_data_toggle_axi <= 1'b0;
        end else begin
            unique case (bulk_axi_state)
                AB_IDLE: begin
                    if (bulk_req_edge_axi) begin
                        bulk_beat      <= '0;
                        axi_owner_bulk <= 1'b1;
                        bulk_axi_state <= AB_ISSUE;
                    end
                end
                AB_ISSUE: begin
                    // axi_req_* driven combinationally below while in this
                    // state (see mux); wait for the shared port to accept
                    if (axi_req_valid && axi_req_ready)
                        bulk_axi_state <= AB_WAIT;
                end
                AB_WAIT: begin
                    if (axi_resp_valid) begin
                        // data itself goes to win_mem via the write port above
                        if (bulk_beat == BurstLen[4:0] - 5'd1) begin
                            axi_owner_bulk       <= 1'b0;
                            bulk_data_toggle_axi <= ~bulk_data_toggle_axi;
                            bulk_axi_state       <= AB_IDLE;
                        end else begin
                            bulk_beat      <= bulk_beat + 5'd1;
                            bulk_axi_state <= AB_ISSUE;
                        end
                    end
                end
                default: bulk_axi_state <= AB_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // shared axi_req_* port mux: single-beat FSM when idle-on-bulk,
    // bulk-gather FSM while axi_owner_bulk is set
    // ------------------------------------------------------------------
    typedef enum logic [1:0] {A_IDLE, A_WAIT_ACCEPT} axi_state_e;
    axi_state_e axi_state;

    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) begin
            axi_state          <= A_IDLE;
            axi_req_valid      <= 1'b0;
            req_ack_toggle_axi <= 1'b0;
        end else begin
            unique case (axi_state)
                A_IDLE: begin
                    if (axi_owner_bulk && bulk_axi_state == AB_ISSUE && !axi_req_valid) begin
                        axi_req_valid    <= 1'b1;
                        axi_req_write    <= 1'b0;
                        axi_req_addr     <= bulk_addr_hold + {22'd0, bulk_beat, 5'd0};
                        axi_req_seq_hint <= 1'b1;
                    end else if (!axi_owner_bulk && req_edge_axi) begin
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
            // bulk beat's own valid/ready handshake (independent of
            // axi_state, which only tracks the single-beat path) --
            // dropped as soon as accepted so AB_ISSUE can re-fire per beat
            if (axi_owner_bulk && axi_req_valid && axi_req_ready)
                axi_req_valid <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // response: axi -> cnn (toggle + hold register, single-beat reads only)
    // ------------------------------------------------------------------
    logic         resp_toggle_axi;
    logic [255:0] resp_data_hold;
    always_ff @(posedge clk_axi or negedge rst_axi_n) begin
        if (!rst_axi_n) begin
            resp_toggle_axi <= 1'b0;
        end else if (axi_resp_valid && !axi_owner_bulk) begin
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

    // ------------------------------------------------------------------
    // cnn-side response mux + buffer fill: local buf hit (1 cycle), fresh
    // bulk data landing (also refills the buffer, serves beat 0 as this
    // request's answer), or the original single-beat response.
    // ------------------------------------------------------------------
    // window RAM read port (clk_cnn). On a hit the address is the requested
    // beat; on the cycle a burst lands it is the beat that originally
    // missed. Registered read, so data appears the cycle eng_resp_valid
    // does -- the same relative timing the register array had.
    wire [3:0] win_raddr = bulk_data_edge_cnn ? bulk_idx_hold : buf_idx;
    logic [255:0] win_q;
    always_ff @(posedge clk_cnn) win_q <= win_mem[win_raddr];

    // eng_resp_data can no longer be a register of its own: win_q IS the
    // registered read, so registering it again would land a cycle late.
    // A flag says which source this response came from.
    //
    // resp_data_hold lives in clk_axi, so it must NOT feed this mux
    // directly -- eng_resp_data is now a wire, so the clk_axi -> clk_cnn
    // crossing would land on whatever engine register consumes it and be
    // timed as a real path (measured: 256 failing endpoints, -6.5ns, one
    // per data bit). Sample it into clk_cnn here instead, and false-path
    // THIS register in ghrd_timing.sdc. No latency cost: resp_data_hold is
    // written when resp_toggle_axi flips and is therefore stable for the
    // three sync stages before resp_edge_cnn fires.
    logic [255:0] resp_data_cnn;
    always_ff @(posedge clk_cnn) resp_data_cnn <= resp_data_hold;

    logic win_src_d;
    assign eng_resp_data = win_src_d ? win_q : resp_data_cnn;

    always_ff @(posedge clk_cnn or negedge rst_cnn_n) begin
        if (!rst_cnn_n) begin
            eng_resp_valid <= 1'b0;
            cnn_buf_valid  <= 1'b0;
            win_src_d      <= 1'b0;
        end else begin
            eng_resp_valid <= 1'b0;

            if (buf_hit) begin
                eng_resp_valid <= 1'b1;
                win_src_d      <= 1'b1;
            end else if (bulk_data_edge_cnn) begin
                eng_resp_valid <= 1'b1;
                win_src_d      <= 1'b1;
                cnn_buf_base   <= bulk_addr_hold;
                cnn_buf_valid  <= 1'b1;
            end else if (resp_edge_cnn) begin
                eng_resp_valid <= 1'b1;
                win_src_d      <= 1'b0;
            end

            // write coherency override: always wins (last assignment in
            // this block), even if a bulk fetch's data landed the same
            // cycle -- a write in flight means that fresh data can't be
            // trusted stale-free either, so drop it rather than risk
            // serving it as if it were current.
            if (write_fire) cnn_buf_valid <= 1'b0;
        end
    end

    // eng_req_ready is COMBINATIONAL on a window hit (round 4). It used to
    // be registered, which capped sequential reads at 2 cycles/beat: the
    // engine issued in cycle N, saw ready in N+1, and could only present
    // the next address in N+2. Accepting in the same cycle the hit is
    // detected sustains 1 beat/cycle, with the data still arriving one
    // cycle later (eng_resp_valid stays registered) -- the engine's
    // contract only requires req_ready to free the port, it does not
    // require ready and resp to be simultaneous.
    //
    // No combinational loop: buf_hit depends on eng_req_valid/addr, and
    // the engine turns req_ready into a registered next-address, so the
    // path ends at a flop. It does lengthen a clk_cnn path -- watch the
    // Fmax margin (183MHz achieved vs 150MHz target leaves room).
    assign eng_req_ready = buf_hit || bulk_data_edge_cnn || req_ack_edge_cnn;

endmodule

`default_nettype wire
