// domofon_cnn_dw_core -- depthwise 3x3 conv engine: one 32-channel tile
// pass over one layer (pad=1, stride 1 or 2), NHWC activations. v2.
//
// Row-buffer fill (S_PRIME/S_ROW_LOAD), weight loading (S_WEIGHTS), and
// the row-buffer storage itself are UNCHANGED from v1 (see
// hdl/docs/cnn_v1_timing_retro.md) -- none of that was ever a timing
// violator, only the compute datapath was. The caller contract is
// identical to v1's.
//
// Compute is rebuilt around domofon_cnn_dw_mac_lane (verified standalone,
// including the 8-lane cross-instance test that actually matters -- see
// that module's header): 8 physical lanes, each handling one channel at a
// time, time-multiplexed 4x across 32 channels (channel group g = 0..3),
// each lane processing one kernel ROW (3 taps) per cycle rather than v1's
// one-tap-per-cycle. Per pixel: 9 row-buffer reads (3 kernel rows x 3
// columns, sequential single-port reads, cached), then 4 groups x 3 rows
// = 12 issue cycles to the lanes (g-outer, r-inner -- each lane's single
// physical accumulator must see all 3 rows for one channel group before
// the group changes, or it would be overwritten mid-accumulation), then a
// 32-lane serial requant drain (same shape as v1).
//
// Per the v2 plan's general rule, every array index or RAM address here
// gets its own register stage before use: the row-buffer address
// (rb_idx/ix select, itself indexed by the small r/c counters) is
// registered before addressing the RAM, and the channel-group byte slice
// is registered before feeding the lanes, rather than any of that combining
// combinationally with the read/multiply in the same cycle the way v1's
// original (fixed) violators did.

`default_nettype none

module domofon_cnn_dw_core #(
    // 112 covered SFace (its widest DW layer is 112px). YuNet's first DW
    // layer is 320 wide, so the row buffer and every position counter had
    // to grow: 3 rows x 320 words rounds up to a 1024-deep 256b RAM, 14
    // M20K against the old 7 -- affordable against the 12 free, with 5 to
    // spare. Nothing here is inherently limited to 320; it is the widest
    // YuNet needs at 640x384.
    parameter int MaxW = 320
) (
    input  wire         clk,
    input  wire         rst_n,

    input  wire [9:0]   cfg_in_w,
    input  wire [9:0]   cfg_in_h,
    input  wire         cfg_stride2,

    input  wire         start,
    output logic        busy,
    output logic        done,

    // weights: 16 beats of 32B
    input  wire         w_valid,
    output logic        w_ready,
    input  wire [255:0] w_data,

    // requant params for the tile's 32 channels
    input  wire         par_we,
    input  wire [4:0]   par_waddr,
    input  wire [96:0]  par_wdata,

    // input pixel stream (row-major)
    input  wire         a_valid,
    output logic        a_ready,
    input  wire [255:0] a_data,

    // output pixel stream
    output logic         out_valid,
    output logic [255:0] out_data,
    output logic [9:0]   out_x,
    output logic [9:0]   out_y
);

    // taps: [channel][tap] int8 -- UNCHANGED from v1
    // taps packed per kernel position: taps_p[k][ch*8 +: 8] is channel ch's
    // tap k. Packed rather than [32][9] so the lane feed can take a whole
    // channel group as one 64-bit slice -- see the group-slice comment
    // below. Nothing else reads it, and the loader writes the same bytes.
    logic [255:0] taps_p [9];
    logic [3:0] w_row;

    logic [96:0] par_mem [32];
    always_ff @(posedge clk) begin
        if (par_we) par_mem[par_waddr] <= par_wdata;
    end

    // 3 row buffers packed into ONE M20K -- UNCHANGED from v1
    // 3 slots x MaxW words, addressed arithmetically rather than by bit
    // concatenation: {slot, col} would need col to be ceil(log2(MaxW))=9
    // bits, so 2+9 = 11 address bits = 2048 words = 28 M20K, against the 12
    // free. slot*MaxW + col fits 3*320 = 960 words in a 1024-deep RAM (14
    // M20K) and costs a 3-way constant mux, not a multiplier.
    // THREE arrays, one per row slot, each indexed directly by the column.
    // Measured: a single array with an arithmetic address (slot*MaxW + col)
    // does NOT infer as memory at all -- 147,285 registers at MaxW=112 and
    // 278,270 at 320, against 16,399 with the original {slot, col}
    // concatenation. Quartus wants the index to be a plain signal, and a
    // concatenation cannot express a 320-word stride without rounding the
    // slot stride to 512 (11 address bits, ~26 M20K against 12 free).
    // Separate arrays sidestep the address arithmetic entirely.
    logic [255:0] rowbuf0 [MaxW];
    logic [255:0] rowbuf1 [MaxW];
    logic [255:0] rowbuf2 [MaxW];

    logic [9:0]   fill_x;
    logic [10:0]  fill_y;

    typedef enum logic [3:0] {
        S_IDLE, S_WEIGHTS, S_PRIME, S_ROW_LOAD,
        S_ADDR_SETUP, S_COL_READ, S_COL_WAIT, S_DONE
    } state_e;
    state_e state;

    logic [9:0] out_w, out_h;
    logic [9:0] cy;
    logic [9:0] cx;

    // which input rows are needed for output row cy. Registered rather than
    // a combinational cy-derived wire: that direct fanout (cy -> need_top ->
    // rows_ok -> do_fill) was landing on rowbuf_mem's write-enable register
    // in one cycle (0.077ns slack at 310MHz -- thin enough to be a real
    // integration risk). need_top_r is updated explicitly at every point cy
    // itself changes (see reset/S_IDLE/S_DRAIN below), using the SAME new
    // value in the SAME cycle -- NOT a generic 1-cycle-lagged copy of cy,
    // which would read stale for exactly the first cycle after cy changes
    // (tried that first; broke bit-exactness at every row boundary).
    logic [10:0] need_top_r;
    logic [10:0] in_rows_loaded;
    wire rows_ok = (in_rows_loaded >= 11'(cfg_in_h)) ||
                   (in_rows_loaded >= need_top_r + 11'd2);

    assign w_ready = (state == S_WEIGHTS);
    assign a_ready = (state == S_PRIME) || (state == S_ROW_LOAD && !rows_ok);

    wire do_fill = ((state == S_PRIME) || (state == S_ROW_LOAD && !rows_ok)) && a_valid;
    wire [1:0] fill_slot = 2'(fill_y % 3);

    // row-buffer fill write -- UNCHANGED from v1 (never a timing violator)
    always_ff @(posedge clk) begin
        if (do_fill) begin
            unique case (fill_slot)
                2'd0:    rowbuf0[fill_x] <= a_data;
                2'd1:    rowbuf1[fill_x] <= a_data;
                default: rowbuf2[fill_x] <= a_data;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // per-pixel address setup: precompute the 3 row-buffer slot indices
    // and 3 column positions once per pixel (cheap: only 3 of each), plus
    // their individual oob flags. Registered here, then just SELECTED (not
    // recomputed) by the small r/c counters during the read sequence.
    // ------------------------------------------------------------------
    logic [1:0] rb_idx_row [3];   // row-buffer slot for kernel row r
    logic       row_oob    [3];   // whole kernel row r is out of bounds (top/bottom)
    logic [9:0] col_x      [3];   // column for kernel col c
    logic       col_oob    [3];   // kernel col c is out of bounds (left/right)

    // address-setup is its own state so these are stable registers by the
    // time S_COL_READ uses them -- one register stage between "compute
    // the address" and "use the address", per the general rule
    always_ff @(posedge clk) begin
        if (state == S_ADDR_SETUP) begin
            for (int r = 0; r < 3; r++) begin
                automatic logic [10:0] iy = need_top_r + 11'(r) - 11'd1;
                rb_idx_row[r] <= 2'(iy % 3);
                row_oob[r]    <= (iy == 11'h7FF) || (iy >= 11'(cfg_in_h));
            end
            for (int c = 0; c < 3; c++) begin
                automatic logic [11:0] ix = ({2'b0, cx} << (cfg_stride2 ? 1 : 0)) + 12'(c) - 12'd1;
                col_x[c]   <= ix[9:0];
                col_oob[c] <= (ix == 12'hFFF) || (ix >= 12'(cfg_in_w));
            end
        end
    end

    // ------------------------------------------------------------------
    // 3-cycle column sweep: c_cnt walks the three kernel columns and every
    // cycle takes all three kernel ROWS at once (see rb_q0/1/2 below).
    // col_x[] is precomputed and registered, so the address still gets its
    // own stage before it reaches the RAM rather than being combined with
    // the read the way v1's rb_idx/ix fed rowbuf_mem in one cycle.
    // ------------------------------------------------------------------
    logic [1:0] c_cnt;
    logic [9:0] rd_col_r;
    logic       rd_valid_r;
    // All three row buffers, read at the SAME column in the SAME cycle.
    //
    // The 3x3 window used to be swept one word at a time, 9 sequential
    // reads, because rb_q muxed the DATA of one buffer per cycle. But the
    // three kernel rows of a given column share the column address exactly
    // -- they differ only in which buffer -- and rowbuf0/1/2 are three
    // separate arrays with three independent read ports. So a column costs
    // one cycle, not three, and the read phase goes 9 cycles to 3.
    //
    // Measured before this: the loop rate was 3.85 (row load) + max(14
    // read, 12 compute) = 17.85 cycles per pixel-tile, reads winning by one
    // cycle. With the read phase at 1+3+4 the compute side becomes the
    // bound at 12, so this alone is worth ~2 cycles per pixel-tile; the
    // rest needs the lane count doubled.
    wire [255:0] rb_q0 = rowbuf0[rd_col_r];
    wire [255:0] rb_q1 = rowbuf1[rd_col_r];
    wire [255:0] rb_q2 = rowbuf2[rd_col_r];

    // which buffer each kernel row wants, and its oob flag, carried
    // alongside the address so stage 2 pairs them without re-reading the
    // live counters
    logic [1:0] slot_d [3];
    logic [2:0] oob_d;

    always_ff @(posedge clk) begin
        rd_valid_r <= (state == S_COL_READ);
        rd_col_r   <= col_x[c_cnt];
        for (int r = 0; r < 3; r++) begin
            slot_d[r] <= rb_idx_row[r];
            oob_d[r]  <= row_oob[r] || col_oob[c_cnt];
        end
    end

    // 2026-07-27: the 3x3 window is double-buffered so the read phase for
    // pixel N+1 runs concurrently with the MAC issues for pixel N. Before
    // this the two were sequential states of one FSM (13 read + 12 compute
    // = 25 cycles per pixel); now the loop rate is max(13, 12) = 13.
    // Each buffer carries the pixel coordinates it belongs to, because
    // cx/cy belong to the READ side now and run ahead of compute.
    typedef enum logic [0:0] { C_IDLE, C_RUN } cstate_e;
    cstate_e cstate;

    // declared up here because the window handshake below references them
    logic [3:0] wait_cnt;     // fixed read-pipeline wait counter
    logic       pix_inflight; // any pixel still inside the MAC-lane pipeline

    logic [255:0] row_word     [2][3][3];
    logic         row_word_oob [2][3][3];
    logic [9:0]   win_x [2], win_y [2];
    logic         win_full [2];
    logic         win_wr, win_rd;

    logic [1:0]   rd_c_d;
    always_ff @(posedge clk) begin
        rd_c_d <= c_cnt;
        if (rd_valid_r) begin
            // win_wr is stable here: it only flips at the end of S_COL_WAIT,
            // 3 cycles after the last S_COL_READ, while writes land 2 cycles
            // after their read cycle.
            // One column, all three kernel rows at once. The per-row select
            // is a 3:1 over three registered words rather than the address
            // mux it replaced -- rb_idx_row[] is always a rotation of
            // {0,1,2} (three consecutive rows mod 3), so no row is ever
            // dropped or duplicated.
            for (int r = 0; r < 3; r++) begin
                row_word[win_wr][r][rd_c_d] <=
                    (slot_d[r] == 2'd0) ? rb_q0 :
                    (slot_d[r] == 2'd1) ? rb_q1 : rb_q2;
                row_word_oob[win_wr][r][rd_c_d] <= oob_d[r];
            end
        end
    end

    // window handshake in ONE block: set by the read side, cleared by the
    // compute side. They can never touch the same index in the same cycle
    // (produce needs !full, consume needs full).
    // handed over at the end of S_COL_WAIT, but only when the other buffer
    // is free -- the same condition the read FSM uses to advance, so the two
    // cannot disagree about whether a window was actually produced.
    wire win_produce  = (state == S_COL_WAIT) && (wait_cnt == 4'd2) && !win_full[~win_wr];
    logic win_consume;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            win_full[0] <= 1'b0; win_full[1] <= 1'b0;
        end else if (state == S_IDLE) begin
            win_full[0] <= 1'b0; win_full[1] <= 1'b0;
        end else begin
            if (win_produce) win_full[win_wr] <= 1'b1;
            if (win_consume) win_full[win_rd] <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // 8 MAC lanes, channel group g = 0..3 (32 channels / 8 lanes), kernel
    // row r = 0..2. g-outer/r-inner: each lane's single physical
    // accumulator must see all 3 rows for one group before g changes.
    // ------------------------------------------------------------------
    // NLanes physical MAC lanes, time-multiplexed over the tile's 32
    // channels: NGroups = 32/NLanes group steps, 3 kernel rows each, so the
    // compute side costs NGroups*3 cycles per pixel-tile. At 8 lanes that is
    // 12, which became the loop's binding constraint once the read phase
    // went 9 cycles -> 3. At 16 it is 6.
    localparam int NLanes   = 16;
    localparam int NGroups  = 32 / NLanes;          // 2
    localparam int GBits    = $clog2(NGroups);      // 1
    localparam int LBits    = $clog2(NLanes);       // 4
    localparam int GrpBits  = NLanes * 8;           // 128b activation slice

    logic [GBits-1:0] g_cnt;
    logic [1:0]       gr_cnt;   // kernel row within the group, always 0..2
    logic       lane_valid;
    logic       lane_first;
    logic       lane_last;
    logic [2:0] lane_oob [NLanes];
    logic signed [7:0] lane_a0 [NLanes], lane_a1 [NLanes], lane_a2 [NLanes];
    logic signed [7:0] lane_w0 [NLanes], lane_w1 [NLanes], lane_w2 [NLanes];
    logic signed [31:0] lane_acc [NLanes];
    logic [NLanes-1:0] lane_acc_valid;
    logic [NLanes-1:0] lane_acc_final;

    // group-sliced activation bytes, registered once per (g_cnt,gr_cnt)
    // issue rather than combined combinationally with the lane's multiply.
    //
    // AREA (2026-08-10): the lane index is `ch = {g_cnt, l}`, so the
    // lanes read 8 CONSECUTIVE bytes starting at g_cnt*8. Written per lane,
    // that reads as eight independent byte selects out of a 256-bit word,
    // each also muxed by win_rd and gr_cnt -- and Quartus built it that
    // way: g_cnt[0]/g_cnt[1] came out of the fit at 964 and 902 ALMs with
    // fanout 774 apiece, the largest single entries on the device.
    //
    // Selecting the 64-bit GROUP slice once and cutting it with constant
    // indices is the same function with one 4:1 mux instead of eight 32:1
    // ones. Same cycle, same values -- the bench proves that bit for bit.
    // `taps` is mirrored packed for the identical reason: the read index is
    // the same {g_cnt, l} pair, so the group's 8 weights are one slice too.
    logic [GrpBits-1:0] grp_a0, grp_a1, grp_a2, grp_w0, grp_w1, grp_w2;
    always_comb begin
        automatic int unsigned gsel = 32'(g_cnt) * GrpBits;
        automatic int unsigned rsel = 32'(gr_cnt) * 3;
        grp_a0 = row_word[win_rd][gr_cnt][0][gsel +: GrpBits];
        grp_a1 = row_word[win_rd][gr_cnt][1][gsel +: GrpBits];
        grp_a2 = row_word[win_rd][gr_cnt][2][gsel +: GrpBits];
        grp_w0 = taps_p[rsel + 0][gsel +: GrpBits];
        grp_w1 = taps_p[rsel + 1][gsel +: GrpBits];
        grp_w2 = taps_p[rsel + 2][gsel +: GrpBits];
    end

    always_ff @(posedge clk) begin
        lane_valid <= (cstate == C_RUN);
        lane_first <= (cstate == C_RUN) && (gr_cnt == 2'd0);
        lane_last  <= (cstate == C_RUN) && (gr_cnt == 2'd2);
        for (int l = 0; l < NLanes; l++) begin
            lane_a0[l] <= signed'(grp_a0[l*8 +: 8]);
            lane_a1[l] <= signed'(grp_a1[l*8 +: 8]);
            lane_a2[l] <= signed'(grp_a2[l*8 +: 8]);
            lane_w0[l] <= signed'(grp_w0[l*8 +: 8]);
            lane_w1[l] <= signed'(grp_w1[l*8 +: 8]);
            lane_w2[l] <= signed'(grp_w2[l*8 +: 8]);
            lane_oob[l] <= {row_word_oob[win_rd][gr_cnt][2], row_word_oob[win_rd][gr_cnt][1], row_word_oob[win_rd][gr_cnt][0]};
        end
    end

    genvar gl;
    generate
        for (gl = 0; gl < NLanes; gl++) begin : g_lane
            domofon_cnn_dw_mac_lane u_lane (
                .clk(clk),
                .valid(lane_valid), .pixel_first(lane_first), .row_last(lane_last),
                .oob(lane_oob[gl]),
                .a0(lane_a0[gl]), .a1(lane_a1[gl]), .a2(lane_a2[gl]),
                .w0(lane_w0[gl]), .w1(lane_w1[gl]), .w2(lane_w2[gl]),
                .acc(lane_acc[gl]), .acc_valid(lane_acc_valid[gl]),
                .acc_final(lane_acc_final[gl])
            );
        end
    endgenerate

    // acc_final (see domofon_cnn_dw_mac_lane) pulses exactly when acc_valid
    // does AND the row that produced it was gr_cnt==2 -- threaded through
    // the SAME v1/v2/v3 pipeline stages as acc_valid itself, inside the
    // lane, so it is structurally guaranteed to align (an EARLIER version
    // of this fix tried to replicate that timing externally with a
    // manually-sized delay chain off lane_valid/gr_cnt; that is exactly the
    // kind of off-by-one this replaces -- see git history). Without
    // something equivalent to this (the bug found via real-SFace
    // hardware/sim testing: dw_core's own testbench and the
    // addressing-only synthetic testbench both used trivial cases that
    // never exposed it), acc32 ends up with whichever of the three
    // per-row partial-or-final sums happens to land last, which for a
    // real (non-identity) 3-row kernel is not necessarily the true
    // gr_cnt==2 final one -- silently dropping part of the kernel's
    // accumulation from every depthwise convolution.
    //
    // g_done_d: track which group g_cnt was in effect when THIS lane's
    // acc_final issue happened, so the capture below indexes acc32
    // correctly. Total latency from g_cnt/gr_cnt being read to
    // acc_valid/acc_final pulsing is 5 cycles (1 for lane_valid/lane_last's
    // own registration + 4 for the lane's v1/v2/v3/acc_valid stages), so
    // this needs 5 pipeline stages (index 0..4), not 4 -- an earlier
    // version of this array was sized 4 and was one cycle short.
    // acc32 buffer selects + the pixel coordinates that belong to each
    // buffer, declared here because wbuf_d below samples acc_wr_buf.
    logic       acc_wr_buf;      // buffer the lanes accumulate into
    logic       acc_rd_buf;      // buffer the drain is reading
    logic [9:0] acc_x [2], acc_y [2];

    logic [GBits-1:0] g_done_d [5];
    logic       wbuf_d   [5];    // ktory bufor acc32 obowiazywal przy tym wydaniu
    always_ff @(posedge clk) begin
        g_done_d[0] <= g_cnt;
        wbuf_d[0]   <= acc_wr_buf;
        for (int i = 1; i < 5; i++) begin
            g_done_d[i] <= g_done_d[i-1];
            wbuf_d[i]   <= wbuf_d[i-1];
        end
    end

    // acc[] snapshot per group: since each physical lane's acc is reused
    // (time-multiplexed) across groups, capture the finished group's 8
    // values into a 32-wide array before the lanes move on to the next
    // group and overwrite them.
    // 2026-07-26: double-buffered so the drain can read pixel N's results
    // while the MAC lanes are already accumulating pixel N+1 into the other
    // half. wbuf_d[4] is the buffer that was current when THIS issue was
    // made -- it has to ride the same 5 stages as g_done_d, for exactly the
    // reason g_done_d itself does.
    logic signed [31:0] acc32 [2][32];
    always_ff @(posedge clk) begin
        for (int l = 0; l < NLanes; l++)
            if (lane_acc_final[l])
                acc32[wbuf_d[4]][5'({g_done_d[4], LBits'(l)})] <= lane_acc[l];
    end

    // A pixel's accumulation is complete when the LAST channel group (3)
    // retires. That pulse hands the buffer to the drain FSM.
    wire pixel_acc_done = lane_acc_final[0] && (g_done_d[4] == GBits'(NGroups-1));

    // ------------------------------------------------------------------
    // shared requant drain. EXPERIMENT (2026-07-25): parallelized 1 -> 4
    // lanes/cycle (dl steps 0,4,...,28; 4 requant units; unit 0's
    // out_valid is the group marker). Same register-the-indexed-read
    // discipline per unit as the single-unit version (v1's acc-select fix
    // carried forward); the per-unit read muxes get SHALLOWER: each
    // unit's index is {dl[4:2], j} with j a per-unit constant -- an 8:1
    // group select instead of the old 32:1 full-lane select.
    // ------------------------------------------------------------------
    // Drain runs as its OWN small FSM now, concurrent with the main
    // per-pixel loop. Before this it was states S_COMPUTE_WAIT (6) +
    // S_DRAIN (8) inside that loop = 14 of the 39 cycles a pixel took,
    // with the MAC lanes and the row-buffer read port both idle throughout.
    // Measured (tb_domofon_cnn_engine_realL01, DW state profile): the
    // per-pixel loop is 87% of dw_core's time and only 31% of it issued
    // MACs.
    logic [5:0]  dl;
    logic        drain_busy;
    logic        drain_pending;
    logic        done_buf;
    logic [9:0]  drain_x, drain_y;
    wire         rq_issue = drain_busy;

    // Which buffer is ready to drain THIS cycle: on a retirement it is the
    // one that issue was tagged with (wbuf_d[4]); otherwise it is whatever
    // an earlier retirement parked in done_buf. Written as a wire because
    // done_buf is assigned non-blocking in the same block -- reading it
    // there would take the stale value.
    wire       ready_buf   = pixel_acc_done ? wbuf_d[4] : done_buf;
    wire       drain_can_go = !drain_busy && (pixel_acc_done || drain_pending);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            acc_wr_buf    <= 1'b0;
            acc_rd_buf    <= 1'b0;
            drain_busy    <= 1'b0;
            drain_pending <= 1'b0;
            done_buf      <= 1'b0;
            dl            <= '0;
            drain_x       <= '0;
            drain_y       <= '0;
        end else if (state == S_IDLE) begin
            acc_wr_buf    <= 1'b0;
            acc_rd_buf    <= 1'b0;
            drain_busy    <= 1'b0;
            drain_pending <= 1'b0;
            dl            <= '0;
        end else begin
            // A pixel retiring always hands its buffer over and flips the
            // lanes to the other one, whether or not the drain can start
            // right now.
            // The lanes move to the other acc32 half as soon as a pixel is
            // fully ISSUED, not when it retires. wbuf_d carries the correct
            // (old) buffer alongside the results still in the lane pipeline,
            // so the two pixels overlap safely -- and the compute FSM no
            // longer has to wait ~5 cycles for a retirement before starting
            // the next pixel, which is what was costing 5 of every 18 cycles
            // once the read phase stopped being the serial bottleneck.
            if (win_consume)   acc_wr_buf <= ~acc_wr_buf;
            if (pixel_acc_done) done_buf  <= wbuf_d[4];

            // drain_pending is a latch, not a bet on timing: without it, a
            // retirement landing while the drain was still busy would be
            // dropped silently. The ~25-cycle gap between retirements makes
            // that impossible today, but this module's history is a list of
            // things that held until a parameter moved.
            if (pixel_acc_done && !drain_can_go) drain_pending <= 1'b1;

            if (drain_can_go) begin
                drain_pending <= 1'b0;
                acc_rd_buf    <= ready_buf;
                drain_x       <= acc_x[ready_buf];
                drain_y       <= acc_y[ready_buf];
                drain_busy    <= 1'b1;
                dl            <= '0;
            end else if (drain_busy) begin
                if (dl == 6'd28) begin
                    drain_busy <= 1'b0;
                    dl         <= '0;
                end else begin
                    dl <= dl + 6'd4;
                end
            end
        end
    end

    // (acc_x/acc_y declared above with the buffer selects) -- taken from the
    // window's own tag, not from cx/cy, which now belong to the read side
    // and run up to one pixel ahead.
    always_ff @(posedge clk) begin
        if (cstate == C_IDLE && win_full[win_rd]) begin
            acc_x[acc_wr_buf] <= win_x[win_rd];
            acc_y[acc_wr_buf] <= win_y[win_rd];
        end
    end

    logic        rq_issue_d;
    // lane_d/dx_d/dy_d must track the total dl->rq_ov latency: 1 cycle
    // (rq_issue_d) + domofon_cnn_requant's 7-stage pipeline = 8 total: [0]
    // is the issue-aligned tag, [1..7] are 7 more shifts to land alongside
    // rq_ov/rq_oq (was sized for v1's 4-stage requant -- depth 5 -- and
    // never updated when v2's requant grew to 7 stages; caught via
    // DRAIN_ISSUE/RQ_OV tracing showing lane_d[4] running 3 dl's ahead of
    // the result it was tagging).
    logic [4:0]  lane_d [8];         // BASE lane of the group (0,4,...,28)
    logic [96:0] rq_par_d [4];
    logic signed [31:0] rq_mac_d [4];
    logic [3:0]  rq_ov;
    logic signed [7:0]  rq_oq [4];
    logic [9:0] dx_d [8], dy_d [8];
    always_ff @(posedge clk) begin
        rq_issue_d <= rq_issue;
        lane_d[0]  <= dl[4:0];
        for (int j = 0; j < 4; j++) begin
            rq_par_d[j] <= par_mem[{dl[4:2], 2'(j)}];
            rq_mac_d[j] <= acc32[acc_rd_buf][{dl[4:2], 2'(j)}];
        end
        dx_d[0]    <= drain_x;
        dy_d[0]    <= drain_y;
        for (int i = 1; i < 8; i++) begin
            lane_d[i] <= lane_d[i-1];
            dx_d[i]   <= dx_d[i-1];
            dy_d[i]   <= dy_d[i-1];
        end
    end
    generate
        for (genvar rq = 0; rq < 4; rq++) begin : g_rq
            domofon_cnn_requant u_rq (
                .clk(clk), .in_valid(rq_issue_d), .mac_sum(rq_mac_d[rq]),
                .bias(rq_par_d[rq][96:65]), .m_pos(rq_par_d[rq][64:49]),
                .m_neg(rq_par_d[rq][48:32]), .sh_pos(rq_par_d[rq][31:26]),
                .sh_neg(rq_par_d[rq][25:20]),
                .out_valid(rq_ov[rq]), .out_q(rq_oq[rq])
            );
        end
    endgenerate

    logic [255:0] out_asm;
    always_ff @(posedge clk) begin
        if (rq_ov[0])
            for (int j = 0; j < 4; j++)
                out_asm[(lane_d[7] + 5'(j))*8 +: 8] <= rq_oq[j];
    end

    // needs to count up to the full dl->rq_ov latency (8, see lane_d above)
    // in-flight requests -- 3 bits (max 7) would silently wrap at exactly
    // that steady-state count. Counts GROUPS (one issue pulse covers 4
    // lanes), matching the group-marker rq_ov[0].
    logic [3:0] rq_inflight;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) rq_inflight <= '0;
        else unique case ({rq_issue_d, rq_ov[0]})
            2'b10: rq_inflight <= rq_inflight + 4'd1;
            2'b01: rq_inflight <= rq_inflight - 4'd1;
            default: ;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) out_valid <= 1'b0;
        else begin
            out_valid <= 1'b0;
            if (rq_ov[0] && lane_d[7] == 5'd28) begin
                out_valid <= 1'b1;
                out_data  <= {rq_oq[3], rq_oq[2], rq_oq[1], rq_oq[0], out_asm[223:0]};
                out_x     <= dx_d[7];
                out_y     <= dy_d[7];
            end
        end
    end

    // ------------------------------------------------------------------
    // FSM
    // ------------------------------------------------------------------
    // fixed cycle counts for the read/compute waits (pipeline depths are
    // constants of the design, not data-dependent, so plain counters are
    // fine here -- not the kind of runtime-index-into-arithmetic pattern
    // the general rule is about)

    // One pixel at a time inside the MAC-lane pipeline. The next pixel's
    // read phase (13 cycles) always covers the lanes' 5-cycle drain, so
    // this gate never actually stalls today -- it is here so that stops
    // being something the design DEPENDS on. Set when a pixel's last
    // issue leaves S_COMPUTE, cleared when that pixel retires into acc32.
    // No longer gates the compute FSM (see acc_wr_buf above) -- kept purely
    // so S_DONE can tell whether a pixel is still inside the lane pipeline.
    // Counts issued-but-not-retired pixels; 2 can overlap now.
    logic [1:0] pix_inflight_cnt;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)               pix_inflight_cnt <= '0;
        else if (state == S_IDLE) pix_inflight_cnt <= '0;
        else begin
            unique case ({win_consume, pixel_acc_done})
                2'b10: pix_inflight_cnt <= pix_inflight_cnt + 2'd1;
                2'b01: pix_inflight_cnt <= pix_inflight_cnt - 2'd1;
                default: ;
            endcase
        end
    end
    assign pix_inflight = (pix_inflight_cnt != 2'd0);

    // ------------------------------------------------------------------
    // compute FSM -- consumes filled windows, independent of the read side
    // ------------------------------------------------------------------
    assign win_consume = (cstate == C_RUN) && (gr_cnt == 2'd2) && (g_cnt == GBits'(NGroups-1));

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cstate <= C_IDLE;
            g_cnt  <= '0; gr_cnt <= '0;
            win_rd <= 1'b0;
        end else if (state == S_IDLE) begin
            cstate <= C_IDLE;
            g_cnt  <= '0; gr_cnt <= '0;
            win_rd <= 1'b0;
        end else begin
            unique case (cstate)
                C_IDLE: begin
                    // Hold the next pixel only when the buffer it is about
                    // to write is the one the drain is still reading.
                    //
                    // acc32 is double-buffered on the assumption of a
                    // "~25-cycle gap between retirements", which held while a
                    // pixel-tile took 17 cycles and the drain 8. Doubling the
                    // lanes took compute to 6 and the loop to 11, and the
                    // assumption stopped holding: results were overwritten
                    // before the drain read them. The corruption grew along
                    // the image -- early rows mostly right, the last 98%
                    // wrong -- which is what a drifting race looks like, and
                    // is how it was told apart from a channel-mapping error.
                    //
                    // Blocking on drain_busy ALONE (the first version of this
                    // guard) verified but cost more than the lane doubling
                    // gained: 3,281,708 cycles against 3,197,900 at 8 lanes,
                    // because it serialised compute behind every drain
                    // instead of only behind a conflicting one.
                    if (win_full[win_rd]
                        && !(drain_busy    && (acc_rd_buf == acc_wr_buf))
                        && !(drain_pending && (done_buf   == acc_wr_buf))) begin
                        g_cnt <= '0; gr_cnt <= '0;
                        cstate <= C_RUN;
                    end
                end
                C_RUN: begin
                    if (gr_cnt == 2'd2) begin
                        gr_cnt <= '0;
                        if (g_cnt == GBits'(NGroups-1)) begin
                            win_rd <= ~win_rd;   // window released above
                            cstate <= C_IDLE;
                        end else begin
                            g_cnt <= g_cnt + GBits'(1);
                        end
                    end else begin
                        gr_cnt <= gr_cnt + 2'd1;
                    end
                end
                default: cstate <= C_IDLE;
            endcase
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            busy  <= 1'b0;
            done  <= 1'b0;
            w_row <= '0;
            fill_x <= '0;
            fill_y <= '0;
            in_rows_loaded <= '0;
            cy <= '0;
            need_top_r <= '0;
            cx <= '0;
            c_cnt <= '0;
            win_wr <= 1'b0;   // MUST be reset: win_full[~win_wr] with an X
                              // index evaluates X and deadlocks S_COL_WAIT
            wait_cnt <= '0;   // dl/g_cnt/gr_cnt belong to the drain and
                              // compute FSMs now
        end else begin
            done <= 1'b0;
            unique case (state)
                S_IDLE: begin
                    if (start) begin
                        busy  <= 1'b1;
                        w_row <= '0;
                        fill_x <= '0;
                        fill_y <= '0;
                        in_rows_loaded <= '0;
                        cy <= '0;
                        need_top_r <= '0;
                        cx <= '0;
                        win_wr <= 1'b0;
                        out_w <= cfg_stride2 ? 10'(cfg_in_w >> 1) : cfg_in_w;
                        out_h <= cfg_stride2 ? 10'(cfg_in_h >> 1) : cfg_in_h;
                        state <= S_WEIGHTS;
                    end
                end
                S_WEIGHTS: begin
                    if (w_valid) begin
                        for (int half = 0; half < 2; half++)
                            for (int t = 0; t < 9; t++)
                                taps_p[t][{w_row, half[0]} * 8 +: 8]
                                    <= w_data[half*128 + t*8 +: 8];
                        if (w_row == 4'd15) begin
                            w_row <= '0;
                            state <= S_PRIME;
                        end else begin
                            w_row <= w_row + 4'd1;
                        end
                    end
                end
                S_PRIME: begin
                    if (a_valid) begin
                        if (fill_x == cfg_in_w - 10'd1) begin
                            fill_x <= '0;
                            fill_y <= fill_y + 11'd1;
                            in_rows_loaded <= in_rows_loaded + 11'd1;
                            if (in_rows_loaded == 11'd1) state <= S_ADDR_SETUP;
                        end else begin
                            fill_x <= fill_x + 10'd1;
                        end
                    end
                end
                S_ROW_LOAD: begin
                    if (rows_ok) begin
                        state <= S_ADDR_SETUP;
                    end else if (a_valid) begin
                        if (fill_x == cfg_in_w - 10'd1) begin
                            fill_x <= '0;
                            fill_y <= fill_y + 11'd1;
                            in_rows_loaded <= in_rows_loaded + 11'd1;
                        end else begin
                            fill_x <= fill_x + 10'd1;
                        end
                    end
                end
                S_ADDR_SETUP: begin
                    // one cycle to let rb_idx_row/col_x/oob registers land
                    c_cnt <= '0;
                    state <= S_COL_READ;
                end
                S_COL_READ: begin
                    // three columns, one cycle each -- the kernel rows come
                    // out together now, so r_cnt no longer walks here
                    if (c_cnt == 2'd2) begin
                        c_cnt    <= '0;
                        wait_cnt <= '0;
                        state    <= S_COL_WAIT;
                    end else begin
                        c_cnt <= c_cnt + 2'd1;
                    end
                end
                S_COL_WAIT: begin
                    // drain the 2-stage read pipeline (rd_valid_r -> cache
                    // write) before compute starts consuming row_word[][]
                    // window for this pixel is complete: hand it over and
                    // move straight on to the next one, provided the other
                    // buffer is free (win_wr flips here, so check it).
                    if (wait_cnt == 4'd2) begin
                        if (!win_full[~win_wr]) begin
                            win_x[win_wr] <= cx;
                            win_y[win_wr] <= cy;
                            win_wr <= ~win_wr;
                            if (cx == out_w - 10'd1) begin
                                cx <= '0;
                                if (cy == out_h - 10'd1) begin
                                    state <= S_DONE;
                                end else begin
                                    cy <= cy + 10'd1;
                                    need_top_r <= ({1'b0, cy + 10'd1}) << (cfg_stride2 ? 1 : 0);
                                    state <= S_ROW_LOAD;
                                end
                            end else begin
                                cx <= cx + 10'd1;
                                state <= S_ADDR_SETUP;
                            end
                        end
                    end else begin
                        wait_cnt <= wait_cnt + 4'd1;
                    end
                end
                S_DONE: begin
                    // now also waits for the concurrent drain and for the
                    // last pixel still inside the lane pipeline
                    if (rq_inflight == 4'd0 && !rq_issue && !drain_busy
                        && !drain_pending && !pix_inflight
                        && cstate == C_IDLE && !win_full[0] && !win_full[1]) begin
                        busy  <= 1'b0;
                        done  <= 1'b1;
                        state <= S_IDLE;
                    end
                end
                default: state <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
