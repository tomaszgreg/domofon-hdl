// domofon_cnn_pw_core -- pointwise (1x1) conv engine core: one pixel-block
// pass over a full layer's output channels.
//
// Loop structure (docs/cnn_engine_format.md §5, blob tile layout):
//   for oc_tile (16 out channels):
//     for ic_tile (32 in channels):        <- weight tiles stream in
//       for pixel p in 0..n_pix-1:         <- 1 pixel/cycle, 16x32 MACs
//         acc[0..15][p] += dot32(w_tile[*], act[p][ic_tile])
//     drain: requant 16 lanes/cycle over n_pix pixels (raw i32 for FC)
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
//
// MAC pipeline is two stages: A issues (pix,ict) and presents the SRAM
// address; B (next cycle) has the activation word and accumulates. All
// B-side controls (valid, pix, tile select) are A-registered copies, so a
// mid-sweep stall or a buffer swap on the last beat cannot skew them.

`default_nettype none

module domofon_cnn_pw_core #(
    parameter int MaxPix = 8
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
    // weight tile double buffer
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
    // MAC pipeline: A (issue/address) -> B (data/accumulate)
    // ------------------------------------------------------------------
    // oct declared earlier (near par_raddr)
    logic [11:0] ict;
    logic [5:0]  pix;
    logic [1:0]  kk;                 // 8-wide MAC sub-step (0..3 covers 32 in)

    // ONE physical 8-wide MAC per lane (16x8=128 mults, DSP-friendly),
    // time-multiplexed over 4 sub-cycles to cover the 32 input channels of
    // an ic tile. A full 16x32 array (512 mults) is what overflowed the
    // A5EB013 logic; this quarters the multipliers and adder trees at ~4x
    // the compute cycles (128 MAC/cycle @ 310MHz still ~14ms/inference).
    wire a_step = (state == S_RUN) && wb_full[wb_comp_sel];
    assign tile_consumed = a_step && (pix == cfg_n_pix - 6'd1) && (kk == 2'd3);

    // ---- pipelined dot8 MAC: act read -> products -> tree -> accumulate ----
    // The old single-cycle act->8xmult->tree->acc path was 17.7ns (didn't
    // close 310MHz). Registering the products (DSP-friendly) and the tree
    // sum breaks it into ~3ns stages. The S_RUN loop is pix-INNER so
    // consecutive issues touch different acc[l][pix] entries: with MaxPix=8
    // in flight and a 4-deep pipeline, the per-entry RMW is hazard-free
    // (same entry revisited every 8 cycles, written back within 4).

    // Stage A: register the per-lane 8-channel weight slice for this kk, and
    // present the act address; s1_act arrives next cycle from the sync RAM.
    logic         s1_valid;
    logic [5:0]   s1_pix;
    logic [1:0]   s1_kk;
    logic [63:0]  s1_w [16];
    logic [255:0] s1_act;
    always_ff @(posedge clk) begin
        s1_valid <= a_step;
        s1_pix   <= pix;
        s1_kk    <= kk;
        for (int l = 0; l < 16; l++)
            s1_w[l] <= wbuf[wb_comp_sel][l][kk*64 +: 64];
        s1_act <= act_mem[11'((32'(pix) * 32'(cfg_in_tiles)) + 32'(ict))];
    end

    // Stage 1->2: 16x8 products (registered -> pack into DSP)
    logic         s2_valid;
    logic [5:0]   s2_pix;
    logic signed [15:0] s2_prod [16][8];
    always_ff @(posedge clk) begin
        s2_valid <= s1_valid;
        s2_pix   <= s1_pix;
        for (int l = 0; l < 16; l++)
            for (int k = 0; k < 8; k++)
                s2_prod[l][k] <= signed'(s1_w[l][k*8 +: 8])
                               * signed'(s1_act[s1_kk*64 + k*8 +: 8]);
    end

    // Stage 2->2b: pair-sum the 8 products (8->4), registered. Splitting the
    // adder tree keeps each stage ~half the delay so it closes 310MHz.
    logic         s2b_valid;
    logic [5:0]   s2b_pix;
    logic signed [17:0] s2b_h [16][4];
    always_ff @(posedge clk) begin
        s2b_valid <= s2_valid;
        s2b_pix   <= s2_pix;
        for (int l = 0; l < 16; l++)
            for (int j = 0; j < 4; j++)
                s2b_h[l][j] <= 18'(s2_prod[l][2*j]) + 18'(s2_prod[l][2*j+1]);
    end

    // Stage 2b->3: 4-input tree of the pair sums (registered)
    logic         s3_valid;
    logic [5:0]   s3_pix;
    logic signed [31:0] s3_sum [16];
    always_ff @(posedge clk) begin
        s3_valid <= s2b_valid;
        s3_pix   <= s2b_pix;
        for (int l = 0; l < 16; l++)
            s3_sum[l] <= (32'(s2b_h[l][0]) + 32'(s2b_h[l][1]))
                       + (32'(s2b_h[l][2]) + 32'(s2b_h[l][3]));
    end

    // Stage 3->4: accumulate
    logic signed [31:0] acc [16][MaxPix];
    always_ff @(posedge clk) begin
        if (state == S_IDLE || state == S_WAIT) begin
            for (int l = 0; l < 16; l++)
                for (int p = 0; p < MaxPix; p++)
                    acc[l][p] <= '0;
        end else if (s3_valid) begin
            for (int l = 0; l < 16; l++)
                acc[l][s3_pix] <= acc[l][s3_pix] + s3_sum[l];
        end
    end

    // ------------------------------------------------------------------
    // drain / requant
    // ------------------------------------------------------------------
    logic [5:0] dpix;               // drain pixel (int8 + raw)
    logic [4:0] dlane;              // drain lane 0..15 (int8 inner, raw outer)

    // Single shared requant unit (int8 mode): drained one lane per cycle,
    // pixel-outer/lane-inner, results assembled into the 128-bit beat.
    // 16 parallel units cost ~6k ALUT + 32 DSP; this is one, fed serially.
    wire         rq_issue = (state == S_DRAIN) && !cfg_raw_out;
    logic [96:0] rq_par_sel;
    logic signed [31:0] rq_mac;
    always_comb begin
        rq_par_sel = par_cur[dlane[3:0]];
        rq_mac     = acc[dlane[3:0]][dpix];
    end
    logic        rq_ov;
    logic signed [7:0] rq_oq;
    domofon_cnn_requant u_rq (
        .clk(clk), .in_valid(rq_issue), .mac_sum(rq_mac),
        .bias(rq_par_sel[96:65]), .m_pos(rq_par_sel[64:49]),
        .m_neg(rq_par_sel[48:32]), .sh_pos(rq_par_sel[31:26]),
        .sh_neg(rq_par_sel[25:20]), .out_valid(rq_ov), .out_q(rq_oq)
    );

    // lane/coord tags follow the issue through the 3-stage requant pipe
    logic [3:0] lane_d [4];
    logic [5:0] pix_d [4];
    logic [6:0] oct_d [4];
    always_ff @(posedge clk) begin
        lane_d[0] <= dlane[3:0]; lane_d[1] <= lane_d[0]; lane_d[2] <= lane_d[1]; lane_d[3] <= lane_d[2];
        pix_d[0]  <= dpix;       pix_d[1]  <= pix_d[0];  pix_d[2]  <= pix_d[1];  pix_d[3]  <= pix_d[2];
        oct_d[0]  <= oct;        oct_d[1]  <= oct_d[0];  oct_d[2]  <= oct_d[1];  oct_d[3]  <= oct_d[2];
    end

    logic [127:0] out_asm;
    always_ff @(posedge clk) begin
        if (rq_ov) out_asm[lane_d[3]*8 +: 8] <= rq_oq;
    end

    // raw (FC) output path registers (unchanged: no requant)
    logic        raw_valid;
    logic [31:0] raw_data;
    logic [5:0]  raw_pix;
    logic [4:0]  raw_lane;
    logic [6:0]  raw_oct;

    // requant pipe occupancy (issue..out): to know when flushed
    logic [2:0] rq_inflight;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) rq_inflight <= '0;
        else begin
            unique case ({rq_issue, rq_ov})
                2'b10: rq_inflight <= rq_inflight + 3'd1;
                2'b01: rq_inflight <= rq_inflight - 3'd1;
                default: ;
            endcase
        end
    end

    // int8 output: emit the assembled beat when lane 15's result lands
    logic         int8_valid;
    logic [127:0] int8_data;
    logic [5:0]   int8_pix;
    logic [6:0]   int8_oct;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) int8_valid <= 1'b0;
        else begin
            int8_valid <= 1'b0;
            if (rq_ov && lane_d[3] == 4'd15) begin
                int8_valid <= 1'b1;
                int8_data  <= {rq_oq, out_asm[119:0]};
                int8_pix   <= pix_d[3];
                int8_oct   <= oct_d[3];
            end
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
            raw_valid <= 1'b0;
        end else begin
            done <= 1'b0;
            raw_valid <= 1'b0;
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
                    // MaxPix distinct acc entries in flight so the deeper
                    // MAC pipeline never has a read-after-write hazard.
                    if (a_step) begin
                        if (pix != cfg_n_pix - 6'd1) begin
                            pix <= pix + 6'd1;
                        end else begin
                            pix <= '0;
                            if (kk != 2'd3) begin
                                kk <= kk + 2'd1;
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
                    // par_q into par_cur[pl-1] one cycle later.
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
                    if (cfg_raw_out) begin
                        raw_valid <= 1'b1;
                        // raw mode still owes the bias add (requant, which
                        // normally applies it, is bypassed) -- format §4
                        raw_data  <= 32'(acc[dlane[3:0]][dpix]
                                         + signed'(par_cur[dlane[3:0]][96:65]));
                        raw_pix   <= dpix;
                        raw_lane  <= dlane;
                        raw_oct   <= oct;
                        if (dlane == 5'd15) begin
                            dlane <= '0;
                            if (dpix == cfg_n_pix - 6'd1) state <= S_WAIT;
                            else dpix <= dpix + 6'd1;
                        end else begin
                            dlane <= dlane + 5'd1;
                        end
                    end else begin
                        // int8: pixel-outer, lane-inner through one requant
                        if (dlane == 5'd15) begin
                            dlane <= '0;
                            if (dpix == cfg_n_pix - 6'd1) state <= S_WAIT;
                            else dpix <= dpix + 6'd1;
                        end else begin
                            dlane <= dlane + 5'd1;
                        end
                    end
                end
                S_WAIT: begin
                    // wait for the requant pipe to flush before clearing acc
                    if (cfg_raw_out || (rq_inflight == 3'd0 && !rq_issue)) begin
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
    // output mux (requant lane outputs are already registered)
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
