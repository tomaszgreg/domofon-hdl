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

    // 3 row buffers
    logic [255:0] rowbuf [3][MaxW];
    logic [1:0]   fill_sel;         // buffer being filled
    logic [7:0]   fill_x;
    logic [8:0]   fill_y;           // next input row index to load
    logic [1:0]   rb_of_top;        // buffer holding input row (y*s-1)

    typedef enum logic [2:0] {S_IDLE, S_WEIGHTS, S_PRIME, S_ROW_LOAD, S_COMPUTE, S_DONE} state_e;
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

    always_ff @(posedge clk) begin
        t1_valid <= (state == S_COMPUTE) && (tap < 4'd9);
        t1_last  <= (state == S_COMPUTE) && (tap == 4'd8);
        t1_oob   <= oob;
        t1_tap   <= tap;
        t1_word  <= rowbuf[rb_idx][ix[6:0]];
    end

    logic signed [31:0] acc [32];
    always_ff @(posedge clk) begin
        if (state == S_COMPUTE && tap == 4'd0 && !t1_valid) begin
            // fresh pixel: clear before first tap retires
            for (int c = 0; c < 32; c++) acc[c] <= '0;
        end else if (t1_valid) begin
            for (int c = 0; c < 32; c++) begin
                automatic logic signed [7:0] a8 =
                    t1_oob ? 8'sd0 : signed'(t1_word[c*8 +: 8]);
                acc[c] <= acc[c] + 32'(a8) * 32'(taps[c][t1_tap]);
            end
        end
    end

    // requant lanes
    logic rq_issue;
    logic rq_out_valid [32];
    logic signed [7:0] rq_out [32];

    generate
        for (genvar c = 0; c < 32; c++) begin : g_rq
            domofon_cnn_requant u_rq (
                .clk       (clk),
                .in_valid  (rq_issue),
                .mac_sum   (acc[c]),
                .bias      (par_mem[c][96:65]),
                .m_pos     (par_mem[c][64:49]),
                .m_neg     (par_mem[c][48:32]),
                .sh_pos    (par_mem[c][31:26]),
                .sh_neg    (par_mem[c][25:20]),
                .out_valid (rq_out_valid[c]),
                .out_q     (rq_out[c])
            );
        end
    endgenerate

    // requant pipe occupancy: S_DONE must not finish while beats are in flight
    logic [2:0] rq_inflight;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) rq_inflight <= '0;
        else begin
            unique case ({rq_issue, rq_out_valid[0]})
                2'b10: rq_inflight <= rq_inflight + 3'd1;
                2'b01: rq_inflight <= rq_inflight - 3'd1;
                default: ;
            endcase
        end
    end

    // coordinate tags through the requant pipe (4 deep: issue reg + 3 stages)
    logic [7:0] tx_d [4];
    logic [7:0] ty_d [4];
    always_ff @(posedge clk) begin
        tx_d[0] <= cx;
        ty_d[0] <= cy;
        for (int i = 1; i < 4; i++) begin
            tx_d[i] <= tx_d[i-1];
            ty_d[i] <= ty_d[i-1];
        end
    end

    always_comb begin
        out_valid = rq_out_valid[0];
        for (int c = 0; c < 32; c++)
            out_data[c*8 +: 8] = rq_out[c];
        out_x = tx_d[3];
        out_y = ty_d[3];
    end

    // ------------------------------------------------------------------
    // FSM
    // ------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            busy  <= 1'b0;
            done  <= 1'b0;
            rq_issue <= 1'b0;
            w_row <= '0;
            fill_x <= '0;
            fill_y <= '0;
            in_rows_loaded <= '0;
            cy <= '0;
            cx <= '0;
            tap <= '0;
        end else begin
            done <= 1'b0;
            rq_issue <= 1'b0;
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
                        rowbuf[2'(fill_y % 3)][fill_x[6:0]] <= a_data;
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
                        rowbuf[2'(fill_y % 3)][fill_x[6:0]] <= a_data;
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
                    if (tap == 4'd9) begin
                        // wait one cycle for last MAC to retire, then requant
                        rq_issue <= 1'b1;
                        tap <= '0;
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
                        end
                    end else begin
                        tap <= tap + 4'd1;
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
