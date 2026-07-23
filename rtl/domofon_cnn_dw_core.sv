// domofon_cnn_dw_core -- depthwise 3x3 conv engine: one 32-channel tile
// pass over one layer (pad=1, stride 1 or 2), NHWC activations.
//
// The caller (TB / layer sequencer) per tile pass:
//  - streams the tile's weights: 16 beats x 32B, blob [c][16] rows
//    (channel c taps 0..8 in bytes 0..8 of its 16B row),
//  - preloads the tile's 32 requant param entries (par indices 0..31),
//  - streams input pixels row-major (one 32B beat = one pixel's 32 chans),
//  - consumes output pixels row-major (one 32B beat each).
//
// Internals: 3 rotating row buffers (input rows), output row y needs input
// rows y*s-1 .. y*s+1; missing border rows/columns contribute zeros (the
// int8 zero-point is 0, so padding is a plain zero -- format §2). Each
// output pixel takes 9 tap cycles on 32 parallel lanes, then the 32
// requant lanes produce the output beat.

`default_nettype none

module domofon_cnn_dw_core #(
    parameter int MaxW = 112
) (
    input  wire         clk,
    input  wire         rst_n,

    input  wire [7:0]   cfg_in_w,
    input  wire [7:0]   cfg_in_h,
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
    output logic [7:0]   out_x,
    output logic [7:0]   out_y
);

    // taps: [channel][tap] int8
    logic signed [7:0] taps [32][9];
    logic [3:0] w_row;

    logic [96:0] par_mem [32];
    always_ff @(posedge clk) begin
        if (par_we) par_mem[par_waddr] <= par_wdata;
    end

    // 3 row buffers packed into ONE M20K, addressed {slot[1:0], x[6:0]}.
    // A [3][MaxW]x256b register array cost ~86k registers; this single
    // dual-port RAM maps to M20K (headroom available) instead. Only one
    // read and one write happen per cycle (fill and compute are disjoint
    // states), so a simple dual-port RAM suffices.
    logic [255:0] rowbuf_mem [512];
    logic [7:0]   fill_x;
    logic [8:0]   fill_y;           // next input row index to load

    typedef enum logic [2:0] {S_IDLE, S_WEIGHTS, S_PRIME, S_ROW_LOAD, S_COMPUTE, S_DRAIN, S_DONE} state_e;
    state_e state;

    logic [7:0] out_w, out_h;
    logic [7:0] cy;                 // output row
    logic [7:0] cx;                 // output col
    logic [3:0] tap;                // 0..8, 9 = requant issue
    logic [8:0] in_rows_loaded;     // count of input rows consumed

    // which input rows are needed for output row cy: base = cy*s
    wire [8:0] need_top = {1'b0, cy} << (cfg_stride2 ? 1 : 0);
    // all rows for the current window present (or input exhausted)?
    wire rows_ok = (in_rows_loaded >= 9'(cfg_in_h)) ||
                   (in_rows_loaded >= need_top + 9'd2);

    assign w_ready = (state == S_WEIGHTS);
    // a_ready must drop in the same cycle rows_ok turns true: the FSM's
    // transition branch does not store, so an accepted beat would be lost
    assign a_ready = (state == S_PRIME) || (state == S_ROW_LOAD && !rows_ok);

    // tap arithmetic
    wire [8:0] iy = need_top + 9'(tap / 3) - 9'd1;       // input row for tap
    wire [8:0] ix = ({1'b0, cx} << (cfg_stride2 ? 1 : 0)) + 9'(tap % 3) - 9'd1;
    wire       oob = (iy == 9'h1FF) || (iy >= 9'(cfg_in_h)) ||
                     (ix == 9'h1FF) || (ix >= 9'(cfg_in_w));
    // row iy lives in buffer (iy mod 3) -- we always load rows in order, so
    // physical buffer = iy % 3
    wire [1:0] rb_idx = 2'(iy % 3);

    // MAC pipeline: T0 read rowbuf word, T1 multiply-accumulate
    logic         t1_valid, t1_last, t1_oob;
    logic [3:0]   t1_tap;
    logic [255:0] t1_word;

    // RAM: fill writes in S_PRIME/S_ROW_LOAD, compute reads in S_COMPUTE
    wire do_fill = ((state == S_PRIME) || (state == S_ROW_LOAD && !rows_ok)) && a_valid;
    wire [1:0] fill_slot = 2'(fill_y % 3);
    always_ff @(posedge clk) begin
        if (do_fill) rowbuf_mem[{fill_slot, fill_x[6:0]}] <= a_data;
        t1_word <= rowbuf_mem[{rb_idx, ix[6:0]}];
    end

    always_ff @(posedge clk) begin
        t1_valid <= (state == S_COMPUTE) && (tap < 4'd9);
        t1_last  <= (state == S_COMPUTE) && (tap == 4'd8);
        t1_oob   <= oob;
        t1_tap   <= tap;
    end

    // t2: register the 32 products (DSP-packable) so the act-read -> mult ->
    // accumulate path is split (closes 310MHz). Consecutive taps accumulate
    // into the same acc[c] one cycle apart, so the deeper RMW is race-free.
    //
    // The oob zeroing used to sit as a mux on t1_word feeding this multiply
    // (rowbuf M20K output register -> mux -> DSP -> product register, all
    // one cycle): that mux blocked Quartus from packing t1_word straight
    // into the DSP's own input register, leaving the whole mux+multiply
    // combinational in a single 3.226ns hop -- the worst path at 310MHz
    // (measured -3.301ns slack). Padding taps always land on real (if
    // stale/undefined) rowbuf contents now; the product is bounded (int8 x
    // int8) regardless, and t2_oob gates the accumulate instead so an oob
    // tap contributes exactly zero, same as before.
    logic         t2_valid, t2_oob;
    logic signed [31:0] t2_prod [32];
    always_ff @(posedge clk) begin
        t2_valid <= t1_valid;
        t2_oob   <= t1_oob;
        for (int c = 0; c < 32; c++)
            t2_prod[c] <= 32'(signed'(t1_word[c*8 +: 8])) * 32'(taps[c][t1_tap]);
    end

    logic signed [31:0] acc [32];
    always_ff @(posedge clk) begin
        if (state == S_COMPUTE && tap == 4'd0 && !t1_valid) begin
            // fresh pixel: clear before the first product retires
            for (int c = 0; c < 32; c++) acc[c] <= '0;
        end else if (t2_valid && !t2_oob) begin
            for (int c = 0; c < 32; c++)
                acc[c] <= acc[c] + t2_prod[c];
        end
    end

    // ------------------------------------------------------------------
    // shared requant: one unit, drained one lane per cycle (drain is
    // latency-tolerant). 32 parallel units cost ~19k ALUT + 64 DSP; this
    // is a single unit fed by a lane counter, results assembled into the
    // 256-bit output beat. Driven by the FSM's S_DRAIN phase (dl counter).
    // ------------------------------------------------------------------
    logic [5:0]  dl;                 // drain lane 0..31, set by FSM
    wire         rq_issue = (state == S_DRAIN); // one issue per lane, dl-aligned

    // Stage 0: register the wide 32-way acc[]/par_mem[] select before it
    // reaches the requant unit's own bias-add register. Reading acc[dl]
    // (a 32-way mux over 32-bit words) and feeding it straight into
    // u_rq's combinational bias-add in the same cycle was a second
    // 310MHz violator alongside the DSP-mux path fixed above (measured
    // -1.8ns): same fix shape, one more pipeline register. Confirmed on
    // the real GHRD build: fix #1 alone leaves worst slack -1.981ns/TNS
    // -12128; with this stage added, -1.929ns/TNS -11824 -- a small net
    // win, and bit-exact against golden (tb_domofon_cnn_engine).
    logic        rq_issue_d;
    logic [4:0]  lane_d [5];
    logic [96:0] rq_par_d;
    logic signed [31:0] rq_mac_d;
    logic        rq_ov;
    logic signed [7:0]  rq_oq;
    always_ff @(posedge clk) begin
        rq_issue_d <= rq_issue;
        lane_d[0]  <= dl[4:0];
        rq_par_d   <= par_mem[dl[4:0]];
        rq_mac_d   <= acc[dl[4:0]];
    end
    domofon_cnn_requant u_rq (
        .clk(clk), .in_valid(rq_issue_d), .mac_sum(rq_mac_d),
        .bias(rq_par_d[96:65]), .m_pos(rq_par_d[64:49]), .m_neg(rq_par_d[48:32]),
        .sh_pos(rq_par_d[31:26]), .sh_neg(rq_par_d[25:20]),
        .out_valid(rq_ov), .out_q(rq_oq)
    );

    // lane index + coords follow the issue through the new stage-0 register
    // plus the 3-stage requant pipe (4 slots total)
    logic [7:0] dx_d [5], dy_d [5];
    always_ff @(posedge clk) begin
        lane_d[1] <= lane_d[0]; lane_d[2] <= lane_d[1]; lane_d[3] <= lane_d[2]; lane_d[4] <= lane_d[3];
        dx_d[0] <= cx; dx_d[1] <= dx_d[0]; dx_d[2] <= dx_d[1]; dx_d[3] <= dx_d[2]; dx_d[4] <= dx_d[3];
        dy_d[0] <= cy; dy_d[1] <= dy_d[0]; dy_d[2] <= dy_d[1]; dy_d[3] <= dy_d[2]; dy_d[4] <= dy_d[3];
    end

    logic [255:0] out_asm;
    always_ff @(posedge clk) begin
        if (rq_ov) out_asm[lane_d[4]*8 +: 8] <= rq_oq;
    end

    // requant pipe occupancy: S_DONE must not finish while beats in flight
    logic [2:0] rq_inflight;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) rq_inflight <= '0;
        else unique case ({rq_issue_d, rq_ov})
            2'b10: rq_inflight <= rq_inflight + 3'd1;
            2'b01: rq_inflight <= rq_inflight - 3'd1;
            default: ;
        endcase
    end

    // emit the assembled beat the cycle the last lane's result lands
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) out_valid <= 1'b0;
        else begin
            out_valid <= 1'b0;
            if (rq_ov && lane_d[4] == 5'd31) begin
                out_valid <= 1'b1;
                out_data  <= {rq_oq, out_asm[247:0]}; // include lane 31 now
                out_x     <= dx_d[4];
                out_y     <= dy_d[4];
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
            w_row <= '0;
            fill_x <= '0;
            fill_y <= '0;
            in_rows_loaded <= '0;
            cy <= '0;
            cx <= '0;
            tap <= '0;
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
                        cx <= '0;
                        tap <= '0;
                        out_w <= cfg_stride2 ? 8'(cfg_in_w >> 1) : cfg_in_w;
                        out_h <= cfg_stride2 ? 8'(cfg_in_h >> 1) : cfg_in_h;
                        state <= S_WEIGHTS;
                    end
                end
                S_WEIGHTS: begin
                    if (w_valid) begin
                        // beat r carries channels 2r and 2r+1 (16B each)
                        for (int half = 0; half < 2; half++)
                            for (int t = 0; t < 9; t++)
                                taps[{w_row, half[0]}][t]
                                    <= signed'(w_data[half*128 + t*8 +: 8]);
                        if (w_row == 4'd15) begin
                            w_row <= '0;
                            state <= S_PRIME;
                        end else begin
                            w_row <= w_row + 4'd1;
                        end
                    end
                end
                S_PRIME: begin
                    // load input rows 0 and 1 (row -1 is border zeros)
                    if (a_valid) begin
                        // rowbuf_mem write handled by the RAM block (do_fill)
                        if (fill_x == cfg_in_w - 8'd1) begin
                            fill_x <= '0;
                            fill_y <= fill_y + 9'd1;
                            in_rows_loaded <= in_rows_loaded + 9'd1;
                            if (in_rows_loaded == 9'd1)  // rows 0,1 in
                                state <= S_COMPUTE;
                        end else begin
                            fill_x <= fill_x + 8'd1;
                        end
                    end
                end
                S_ROW_LOAD: begin
                    // stride 2 advances the window by TWO rows: keep loading
                    // until the bottom row (need_top+2) is in, or the input
                    // is exhausted (border rows below contribute zeros)
                    if (rows_ok) begin
                        state <= S_COMPUTE;
                    end else if (a_valid) begin
                        // rowbuf_mem write handled by the RAM block (do_fill)
                        if (fill_x == cfg_in_w - 8'd1) begin
                            fill_x <= '0;
                            fill_y <= fill_y + 9'd1;
                            in_rows_loaded <= in_rows_loaded + 9'd1;
                        end else begin
                            fill_x <= fill_x + 8'd1;
                        end
                    end
                end
                S_COMPUTE: begin
                    // sweep taps 0..9 (tap 9 lets the last accumulation
                    // retire into acc), then drain the 32 lanes serially
                    if (tap == 4'd10) begin   // +1 for the extra MAC pipeline stage
                        tap <= '0;
                        dl  <= '0;
                        state <= S_DRAIN;
                    end else begin
                        tap <= tap + 4'd1;
                    end
                end
                S_DRAIN: begin
                    // one requant issue per lane; acc is stable (fully
                    // accumulated) and each lane's mac is captured into the
                    // requant pipe at its issue cycle, so advancing the pixel
                    // (and clearing acc) after the last issue is safe.
                    if (dl == 6'd31) begin
                        dl <= '0;
                        if (cx == out_w - 8'd1) begin
                            cx <= '0;
                            if (cy == out_h - 8'd1) begin
                                state <= S_DONE;
                            end else begin
                                cy <= cy + 8'd1;
                                state <= S_ROW_LOAD;
                            end
                        end else begin
                            cx <= cx + 8'd1;
                            state <= S_COMPUTE;
                        end
                    end else begin
                        dl <= dl + 6'd1;
                    end
                end
                S_DONE: begin
                    // flush requant pipe then finish
                    if (rq_inflight == 3'd0 && !rq_issue) begin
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
