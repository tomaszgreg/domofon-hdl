// domofon_cnn_pw_core -- pointwise (1x1) conv engine core, v2.
//
// Loop structure (docs/cnn_engine_format.md §5, blob tile layout):
//   for oc_tile (16 out channels):
//     for ic_tile (32 in channels):        <- weight tiles stream in
//       for pixel p in 0..n_pix-1:         <- 1 pixel/cycle, 16x32 MACs
//         acc[0..15][p] += dot32(w_tile[*], act[p][ic_tile])
//     drain: requant 16 lanes/cycle over n_pix pixels (raw i32 for FC)
//
// v1 (see hdl/docs/cnn_v1_timing_retro.md) had two unresolved violators
// this rebuilds around:
//   1. acc[l][s3_pix] <= acc[l][s3_pix] + s3_sum[l] -- a runtime-indexed
//      read-modify-write in the hot loop, fed the add combinationally in
//      the same cycle (-1.88ns measured). Fixed by replacing the manual
//      16-lane dot8 pipeline with 16 instances of the standalone-verified
//      domofon_cnn_pw_mac_lane, which registers the selected acc[pix] one
//      stage before the add.
//   2. the activation read address (pix*cfg_in_tiles+ict) landed directly
//      on act_mem's own physical output register, computed and consumed in
//      the same cycle (~1.86ns margin). Fixed by giving that address its
//      own register stage (a0_addr) before the RAM read.
// Same proactive fix applied to the requant/raw drain feed (index-selected
// acc/par reads registered before the add, not combined with it) even
// though the retrospective didn't independently call that out as the
// worst violator -- matching the general rule and the DW core's identical
// treatment of its acc32-drain feed.
//
// The caller (TB today, layer sequencer next) must:
//  - write the pixel-block activations into the block SRAM (32B words,
//    word index = pixel * cfg_in_tiles + ic_tile, NHWC),
//  - preload per-out-channel requant params via the param port,
//  - stream this layer's weight tiles in blob order ([oc_tile][ic_tile]
//    [16 rows x 32B], one 32B row per beat) -- byte-for-byte what
//    sface_compile.py emits,
//  - consume the output stream.
//
// Weight tiles are double-buffered (load 16 beats || compute n_pix
// cycles): with n_pix >= 16 the MAC array runs back to back.

`default_nettype none

module domofon_cnn_pw_core #(
    // EXPERIMENT (2026-07-25): 8 -> 16. Weights are re-streamed from DDR
    // for every pixel block (P_W_RD/P_W_PUSH inside the engine's per-block
    // loop, only a 2x16-beat double buffer on this side) -- measured real
    // weight traffic is ~76MB/inference at MaxPix=8, ~4x the blob size,
    // and dominates inference time. Bigger blocks divide the re-stream
    // count. 32 was tried first and DID NOT FIT: the acc[] register array
    // + its per-lane 32:1 read muxes pushed the design to 5398 LABs vs
    // the device's 4680 (fitter hard-stop). 16 halves the blowup (8K acc
    // regs, 16:1 muxes) while still halving weight traffic vs 8. Going
    // wider needs the acc storage moved to M20K RAM first (1R1W maps onto
    // the s3b-read/s4-write pipeline; clear becomes a 32-cycle sweep in
    // S_WAIT) -- queued as follow-up, not rushed into this round.
    parameter int MaxPix = 16
) (
    input  wire         clk,
    input  wire         rst_n,

    // layer/block config, stable while busy
    input  wire [11:0]  cfg_in_tiles,   // in_c_pad / 32 (FC: 1568)
    input  wire [6:0]   cfg_out_tiles,  // ceil(out_c / 16)
    input  wire [5:0]   cfg_n_pix,      // pixels in this block, 1..MaxPix
    input  wire         cfg_raw_out,    // FC: emit raw acc i32, skip requant

    input  wire         start,
    output logic        busy,
    output logic        done,           // 1-cycle pulse

    // activation block SRAM write port (32B words)
    input  wire         act_we,
    input  wire [10:0]  act_waddr,      // pixel*cfg_in_tiles + ic_tile
    input  wire [255:0] act_wdata,

    // per-out-channel requant params, whole layer preloaded
    // {bias[31:0], m_pos[15:0], m_neg[16:0], sh_pos[5:0], sh_neg[5:0]}
    input  wire         par_we,
    input  wire [9:0]   par_waddr,
    input  wire [96:0]  par_wdata,

    // weight tile stream
    input  wire         w_valid,
    output logic        w_ready,
    input  wire [255:0] w_data,

    // output: int8 mode: 16 lanes/beat (lane l = channel oc_tile*16+l);
    //         raw mode: one i32/beat, lane in out_lane
    output logic         out_valid,
    output logic [127:0] out_q,
    output logic [31:0]  out_raw,
    output logic [6:0]   out_oc_tile,
    output logic [5:0]   out_pix,
    output logic [3:0]   out_lane
);

    // ------------------------------------------------------------------
    // block activation SRAM: 2048 x 32B = 64KB covers both the conv case
    // (32 pix x <=32 tiles) and the FC case (1 pix x 1568 tiles)
    // ------------------------------------------------------------------
    logic [255:0] act_mem [2048];
    always_ff @(posedge clk) begin
        if (act_we)
            act_mem[act_waddr] <= act_wdata;
    end

    // Whole-layer requant params (up to 1024 out channels) live in an M20K
    // with a REGISTERED read -- a combinational-read [1024]x97 register
    // array cost ~92k registers (the design's single biggest register hog).
    // Before each oc tile's drain, the 16 params for that tile are copied
    // into the small par_cur[] register array (see S_FLUSH load loop).
    logic [96:0] par_mem [1024];
    logic [96:0] par_q;
    logic [4:0]  pl;             // par_cur load counter (declared early for par_raddr)
    logic [6:0]  oct;            // (declared here so par_raddr can use it)
    // combinational read address so par_q has exactly one cycle of latency
    wire [9:0]   par_raddr = 10'(32'(oct) * 32'd16 + 32'(pl));
    always_ff @(posedge clk) begin
        if (par_we)
            par_mem[par_waddr] <= par_wdata;
        par_q <= par_mem[par_raddr];
    end

    logic [96:0] par_cur [16];   // current oc tile's 16 requant params

    // ------------------------------------------------------------------
    // main FSM state (declared before first use in the weight buffer)
    // ------------------------------------------------------------------
    typedef enum logic [2:0] {S_IDLE, S_RUN, S_FLUSH, S_DRAIN, S_WAIT, S_DONE} state_e;
    state_e state;

    // ------------------------------------------------------------------
    // weight tile double buffer -- UNCHANGED from v1 (never a violator)
    // ------------------------------------------------------------------
    logic [255:0] wbuf [2][16];
    logic         wb_load_sel;
    logic [3:0]   wb_load_row;
    logic         wb_full [2];
    logic         wb_comp_sel;
    logic         tile_consumed;

    assign w_ready = !wb_full[wb_load_sel];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wb_load_sel <= 1'b0;
            wb_load_row <= '0;
            wb_full[0]  <= 1'b0;
            wb_full[1]  <= 1'b0;
        end else if (state == S_IDLE) begin
            wb_load_sel <= 1'b0;
            wb_load_row <= '0;
            wb_full[0]  <= 1'b0;
            wb_full[1]  <= 1'b0;
        end else begin
            if (w_valid && w_ready) begin
                wbuf[wb_load_sel][wb_load_row] <= w_data;
                if (wb_load_row == 4'd15) begin
                    wb_full[wb_load_sel] <= 1'b1;
                    wb_load_sel <= ~wb_load_sel;
                    wb_load_row <= '0;
                end else begin
                    wb_load_row <= wb_load_row + 4'd1;
                end
            end
            if (tile_consumed)
                wb_full[wb_comp_sel] <= 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // MAC array: issue -> address/tag registers -> act read -> 16 verified
    // MAC lanes (each its own 5-stage dot8-accumulate, fixed acc-select)
    // ------------------------------------------------------------------
    logic [11:0] ict;
    logic [5:0]  pix;
    logic        kk;                 // 16-wide MAC sub-step (0..1 covers 32 in) --
                                      // EXPERIMENT 2026-07-25: was [1:0] 8-wide
                                      // (0..3), halved to test higher PW
                                      // parallelism (see pw_mac_lane.sv header)

    // domofon_cnn_pw_mac_lane's accumulate-select fix (registering acc[pix]
    // before the add) needs the SAME pix slot revisited no sooner than its
    // pipeline depth -- true whenever cfg_n_pix >= that depth (pix cycles
    // through all of them before kk advances), but FC layers run with
    // cfg_n_pix == 1 (a single feature-vector "pixel"), where consecutive
    // issues would hit the SAME slot every cycle: a real read-before-write-
    // lands hazard v1's original atomic single-cycle accumulate never had
    // (caught via random-data raw-mode testing -- results off by small,
    // essentially garbage amounts, not the "index landed on the wrong tile"
    // shape of the wb_comp_sel bug above). Padding cycles below stretch the
    // revisit period out to the pipeline's minimum without changing which
    // pix values actually get valid MAC issues.
    //
    // EXPERIMENT 2026-07-25: pw_mac_lane's pipeline grew from 5 to 6 stages
    // (added 16->8 reduction level for the 16-wide widening) -- floor
    // raised from 5 to 6 to match, otherwise FC layers (cfg_n_pix==1) would
    // revisit the same acc[] slot one cycle before its write lands.
    wire [5:0] pix_bound  = (cfg_n_pix < 6'd6) ? 6'd6 : cfg_n_pix;
    // padding cycles (pix >= cfg_n_pix) need no weight/activation data --
    // they must advance unconditionally. tile_consumed frees wb_full as
    // soon as the last REAL issue happens (pix==cfg_n_pix-1), which is
    // BEFORE the padding cycles run when cfg_n_pix < 5; gating a_step_raw
    // on wb_full would then stall padding forever waiting on a buffer
    // that's already been (correctly) freed and isn't being refilled.
    wire       in_padding = (pix >= cfg_n_pix);
    wire       a_step_raw = (state == S_RUN) && (in_padding || wb_full[wb_comp_sel]);
    wire       a_step     = (state == S_RUN) && wb_full[wb_comp_sel] && !in_padding;
    assign tile_consumed = a_step && (pix == cfg_n_pix - 6'd1) && (kk == 1'b1);

    // Stage A0: register the activation address computation itself, one
    // cycle before it feeds act_mem's read -- v1 combined pix*cfg_in_tiles
    // +ict with the RAM read in one cycle, landing on act_mem's own
    // physical output register (~1.86ns margin measured). Tags (valid/
    // pix/kk) ride alongside so stage A1 doesn't need to re-read the live
    // FSM counters (which may have already moved on).
    logic         a0_valid;
    logic [5:0]   a0_pix;
    logic         a0_kk;
    logic [10:0]  a0_addr;
    logic         a0_comp_sel;
    always_ff @(posedge clk) begin
        a0_valid <= a_step;
        a0_pix   <= pix;
        a0_kk    <= kk;
        a0_addr  <= 11'((32'(pix) * 32'(cfg_in_tiles)) + 32'(ict));
        // tag wb_comp_sel alongside the other stage-A0 fields: on the last
        // issue of a tile (pix==n_pix-1 && kk==1), the FSM flips
        // wb_comp_sel in this SAME cycle (visible next cycle) -- stage A1
        // reading the live wb_comp_sel one cycle later would then pick up
        // the NEW buffer instead of the one this transaction actually
        // used, corrupting exactly that one issue (caught via ACCW tracing
        // showing only the pix==n_pix-1,kk==1 write landing as X).
        a0_comp_sel <= wb_comp_sel;
    end

    // Stage A1: read act_mem using the already-registered address; latch
    // the weight slice for this kk from the tagged buffer
    logic         s1_valid;
    logic [5:0]   s1_pix;
    logic         s1_kk;
    logic [127:0] s1_w [16];
    logic [255:0] s1_act;
    always_ff @(posedge clk) begin
        s1_valid <= a0_valid;
        s1_pix   <= a0_pix;
        s1_kk    <= a0_kk;
        for (int l = 0; l < 16; l++)
            s1_w[l] <= wbuf[a0_comp_sel][l][a0_kk*128 +: 128];
        s1_act <= act_mem[a0_addr];
    end

    // activation byte slice is identical for every lane (same input
    // channels feed every output channel this cycle); only the weight
    // slice differs per lane.
    logic signed [7:0] shared_a [16];
    generate
        for (genvar k = 0; k < 16; k++) begin : g_ashare
            assign shared_a[k] = signed'(s1_act[s1_kk*128 + k*8 +: 8]);
        end
    endgenerate

    // clear is a high-fanout control signal (128 acc registers: 16 lanes x
    // MaxPix slots each) -- the live "state==S_IDLE||state==S_WAIT" decode
    // was the design's worst path (0.034ns slack at 310MHz), state fanning
    // out combinationally to every one of those registers in one cycle.
    // Registering it costs nothing functionally: S_IDLE/S_WAIT each persist
    // for many cycles before any real MAC issue could land (the pipe needs
    // ~8 cycles from a_step to a write), so being 1 cycle late is safe --
    // unlike DW core's rows_ok, there's no tight single-cycle boundary here.
    logic clear_r;
    always_ff @(posedge clk) clear_r <= (state == S_IDLE || state == S_WAIT);

    logic signed [31:0] acc [16][MaxPix];
    generate
        for (genvar gl = 0; gl < 16; gl++) begin : g_lane
            logic signed [7:0] lane_w [16];
            for (genvar k = 0; k < 16; k++) begin : g_wslice
                assign lane_w[k] = signed'(s1_w[gl][k*8 +: 8]);
            end
            domofon_cnn_pw_mac_lane #(.MaxPix(MaxPix)) u_lane (
                .clk(clk), .rst_n(rst_n),
                .clear(clear_r),
                .valid(s1_valid), .pix(s1_pix[4:0]),
                .w(lane_w), .a(shared_a),
                .acc(acc[gl])
            );
        end
    endgenerate

    // ------------------------------------------------------------------
    // drain / requant
    // ------------------------------------------------------------------
    logic [5:0] dpix;               // drain pixel (int8 + raw)
    logic [4:0] dlane;              // drain lane 0..15 (int8 inner, raw outer)

    // EXPERIMENT (2026-07-25): int8 drain parallelized 1 -> 4 lanes/cycle.
    // The serial 1-value/cycle drain was ~7M cycles across the whole
    // network (one cycle per output value, PW+DW combined) -- second
    // largest cost after weight re-streaming. Four requant units drain a
    // 4-lane group per cycle (dlane steps 0,4,8,12), same
    // register-the-indexed-read-first discipline per unit. The per-unit
    // read muxes get SHALLOWER, not deeper: each unit's lane index is
    // {dlane[3:2], j} with j a per-unit constant, a 4:1 group select
    // instead of the old 16:1 full-lane select.
    wire         rq_issue = (state == S_DRAIN) && !cfg_raw_out;

    logic        rq_issue_d;
    logic [4:0]  lane_d [8];         // BASE lane of the group (0,4,8,12)
    logic [96:0] rq_par_d [4];
    logic signed [31:0] rq_mac_d [4];
    logic [5:0]  pix_d [8];
    logic [6:0]  oct_d [8];
    always_ff @(posedge clk) begin
        rq_issue_d <= rq_issue;
        lane_d[0]  <= dlane;
        for (int j = 0; j < 4; j++) begin
            rq_par_d[j] <= par_cur[{dlane[3:2], 2'(j)}];
            rq_mac_d[j] <= acc[{dlane[3:2], 2'(j)}][dpix];
        end
        pix_d[0]   <= dpix;
        oct_d[0]   <= oct;
        for (int i = 1; i < 8; i++) begin
            lane_d[i] <= lane_d[i-1];
            pix_d[i]  <= pix_d[i-1];
            oct_d[i]  <= oct_d[i-1];
        end
    end

    // 4 requant units, identical latency -- unit 0's out_valid is the
    // group marker (all four fire together)
    logic [3:0]  rq_ov;
    logic signed [7:0] rq_oq [4];
    generate
        for (genvar rq = 0; rq < 4; rq++) begin : g_rq
            domofon_cnn_requant u_rq (
                .clk(clk), .in_valid(rq_issue_d), .mac_sum(rq_mac_d[rq]),
                .bias(rq_par_d[rq][96:65]), .m_pos(rq_par_d[rq][64:49]),
                .m_neg(rq_par_d[rq][48:32]), .sh_pos(rq_par_d[rq][31:26]),
                .sh_neg(rq_par_d[rq][25:20]), .out_valid(rq_ov[rq]), .out_q(rq_oq[rq])
            );
        end
    endgenerate

    logic [127:0] out_asm;
    always_ff @(posedge clk) begin
        if (rq_ov[0])
            for (int j = 0; j < 4; j++)
                out_asm[(lane_d[7] + 5'(j))*8 +: 8] <= rq_oq[j];
    end

    // raw (FC) output path: same proactive fix as requant's bias add --
    // register the selected acc/bias one stage before adding them, rather
    // than combining the index read with the add in one cycle.
    logic        raw_v1;
    logic signed [31:0] raw_acc1;
    logic signed [31:0] raw_bias1;
    logic [5:0]  raw_pix1;
    logic [4:0]  raw_lane1;
    logic [6:0]  raw_oct1;
    always_ff @(posedge clk) begin
        raw_v1    <= (state == S_DRAIN) && cfg_raw_out;
        raw_acc1  <= acc[dlane[3:0]][dpix];
        raw_bias1 <= signed'(par_cur[dlane[3:0]][96:65]);
        raw_pix1  <= dpix;
        raw_lane1 <= dlane;
        raw_oct1  <= oct;
    end

    logic        raw_valid;
    logic [31:0] raw_data;
    logic [5:0]  raw_pix;
    logic [4:0]  raw_lane;
    logic [6:0]  raw_oct;

    // requant pipe occupancy (issue..out): to know when flushed -- 4 bits
    // since it must count up to the full rq_issue->rq_ov latency (8, see
    // lane_d above); 3 bits (max 7) would silently wrap at that count.
    logic [3:0] rq_inflight;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) rq_inflight <= '0;
        else begin
            unique case ({rq_issue_d, rq_ov[0]})
                2'b10: rq_inflight <= rq_inflight + 4'd1;
                2'b01: rq_inflight <= rq_inflight - 4'd1;
                default: ;
            endcase
        end
    end

    // int8 output: emit the assembled beat when the last group (lanes
    // 12..15) lands -- its 4 bytes come straight from the requant
    // outputs, the lower 12 from out_asm
    logic         int8_valid;
    logic [127:0] int8_data;
    logic [5:0]   int8_pix;
    logic [6:0]   int8_oct;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) int8_valid <= 1'b0;
        else begin
            int8_valid <= 1'b0;
            if (rq_ov[0] && lane_d[7] == 5'd12) begin
                int8_valid <= 1'b1;
                int8_data  <= {rq_oq[3], rq_oq[2], rq_oq[1], rq_oq[0], out_asm[95:0]};
                int8_pix   <= pix_d[7];
                int8_oct   <= oct_d[7];
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) raw_valid <= 1'b0;
        else begin
            raw_valid <= raw_v1;
            raw_data  <= 32'(raw_acc1 + raw_bias1);
            raw_pix   <= raw_pix1;
            raw_lane  <= raw_lane1;
            raw_oct   <= raw_oct1;
        end
    end

    // ------------------------------------------------------------------
    // FSM
    // ------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            busy  <= 1'b0;
            done  <= 1'b0;
            oct   <= '0;
            ict   <= '0;
            pix   <= '0;
            kk    <= '0;
            pl    <= '0;
            dpix  <= '0;
            dlane <= '0;
            wb_comp_sel <= 1'b0;
        end else begin
            done <= 1'b0;
            unique case (state)
                S_IDLE: begin
                    if (start) begin
                        busy <= 1'b1;
                        oct  <= '0;
                        ict  <= '0;
                        pix  <= '0;
                        kk   <= '0;
                        wb_comp_sel <= 1'b0;
                        state <= S_RUN;
                    end
                end
                S_RUN: begin
                    // pix INNER, kk middle, ict outer -- pix-inner keeps
                    // MaxPix distinct acc entries in flight so the MAC
                    // lane's own 5-stage pipeline never has a
                    // read-after-write hazard, as long as the revisit
                    // period (pix_bound cycles) is at least the pipeline
                    // depth -- pix_bound pads this out to 5 when cfg_n_pix
                    // is smaller (FC's cfg_n_pix==1), advancing through
                    // cfg_n_pix..pix_bound-1 with a_step low (no real
                    // issues, just spacing) before kk advances.
                    if (a_step_raw) begin
                        if (pix != pix_bound - 6'd1) begin
                            pix <= pix + 6'd1;
                        end else begin
                            pix <= '0;
                            if (kk != 1'b1) begin
                                kk <= kk + 1'b1;
                            end else begin
                                kk <= '0;
                                wb_comp_sel <= ~wb_comp_sel;
                                if (ict == cfg_in_tiles - 12'd1) begin
                                    ict   <= '0;
                                    state <= S_FLUSH;
                                end else begin
                                    ict <= ict + 12'd1;
                                end
                            end
                        end
                    end
                end
                S_FLUSH: begin
                    // copy this oc tile's 16 requant params from the par_mem
                    // RAM (registered read, 1-cycle latency) into par_cur[]
                    // before draining. pl 0..16: present addr at pl, capture
                    // par_q into par_cur[pl-1] one cycle later. This 17-cycle
                    // window also comfortably drains the MAC pipe's new
                    // 7-cycle latency (was 4 in v1) before S_DRAIN starts
                    // reading acc[].
                    if (pl != 5'd0)
                        par_cur[pl - 5'd1] <= par_q;
                    if (pl == 5'd16) begin
                        pl    <= '0;
                        dpix  <= '0;
                        dlane <= '0;
                        state <= S_DRAIN;
                    end else begin
                        pl <= pl + 5'd1;
                    end
                end
                S_DRAIN: begin
                    // int8 mode: 4-lane groups per cycle (dlane 0,4,8,12);
                    // raw/FC mode: unchanged serial 1/cycle (128 values
                    // total per inference -- not worth parallelizing, and
                    // the raw path's out_raw port is one value wide)
                    if (cfg_raw_out ? (dlane == 5'd15) : (dlane == 5'd12)) begin
                        dlane <= '0;
                        if (dpix == cfg_n_pix - 6'd1) state <= S_WAIT;
                        else dpix <= dpix + 6'd1;
                    end else begin
                        dlane <= dlane + (cfg_raw_out ? 5'd1 : 5'd4);
                    end
                end
                S_WAIT: begin
                    // wait for the requant pipe to flush before clearing
                    // acc; raw mode's own drain path trails independently
                    // (its own registers, safe regardless of state) so it
                    // doesn't need this gate.
                    if (cfg_raw_out || (rq_inflight == 4'd0 && !rq_issue)) begin
                        if (oct == cfg_out_tiles - 7'd1) begin
                            state <= S_DONE;
                        end else begin
                            oct   <= oct + 7'd1;
                            state <= S_RUN;
                        end
                    end
                end
                S_DONE: begin
                    busy  <= 1'b0;
                    done  <= 1'b1;
                    state <= S_IDLE;
                end
                default: state <= S_IDLE;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // output mux (requant/raw lane outputs are already registered)
    // ------------------------------------------------------------------
    always_comb begin
        if (cfg_raw_out) begin
            out_valid   = raw_valid;
            out_raw     = raw_data;
            out_pix     = raw_pix;
            out_lane    = raw_lane[3:0];
            out_oc_tile = raw_oct;
            out_q       = '0;
        end else begin
            out_valid   = int8_valid;
            out_q       = int8_data;
            out_raw     = '0;
            out_lane    = '0;
            out_pix     = int8_pix;
            out_oc_tile = int8_oct;
        end
    end

endmodule

`default_nettype wire
