// domofon_cnn_engine -- layer sequencer + compute cores: executes a whole
// compiled network blob (docs/cnn_engine_format.md) out of one flat memory.
//
// Memory model v1: single-outstanding 32B-word port with byte strobes --
// deliberately simple (maps 1:1 onto an AXI4 adapter; bursts are a later,
// mechanical optimization since the cores consume streams).
//
//   read : req_valid/req_ready, !req_write -> one resp_valid/resp_data
//   write: req_valid/req_ready, req_write, wdata+wstrb, fire-and-forget
//
// Buffers (byte addresses): blob at cfg_blob_base, activation ping-pong at
// cfg_bufa/cfg_bufb, input (im2col patches, NHWC 32ch) at cfg_bufin, FC
// result (128 x i32) at cfg_bufout. Descriptor src/dst selects map onto
// these (format §2).
//
// Port arbitration: pending output writes always beat reads -- every core
// input stream tolerates stalls, and outputs only exist because compute
// already happened, so write-priority cannot deadlock.

`default_nettype none

module domofon_cnn_engine (
    input  wire         clk,
    input  wire         rst_n,

    input  wire [31:0]  cfg_blob_base,
    input  wire [31:0]  cfg_bufa,
    input  wire [31:0]  cfg_bufb,
    input  wire [31:0]  cfg_bufin,
    input  wire [31:0]  cfg_bufout,

    input  wire         start,
    output logic        busy,
    output logic        done,
    output logic [5:0]  status_layer,

    // memory port
    output logic         req_valid,
    input  wire          req_ready,
    output logic         req_write,
    output logic [31:0]  req_addr,
    output logic [255:0] req_wdata,
    output logic [31:0]  req_wstrb,
    // sequential-stream hint: the next reads will be consecutive 32B words
    // (lets an AXI adapter prefetch in bursts; pure hint, correctness never
    // depends on it)
    output logic         req_seq_hint,
    input  wire          resp_valid,
    input  wire [255:0]  resp_data,
    // all posted writes have completed (B responses in); the sequencer
    // waits for this before switching layers (read-after-write ordering)
    input  wire          mem_wr_idle
);

    // ------------------------------------------------------------------
    // compute cores
    // ------------------------------------------------------------------
    logic         pw_start, pw_busy, pw_done;
    logic [11:0]  pw_in_tiles;
    logic [6:0]   pw_out_tiles;
    logic [5:0]   pw_n_pix;
    logic         pw_raw;
    logic         pw_act_we;
    logic [10:0]  pw_act_waddr;
    logic [255:0] pw_act_wdata;
    logic         pw_par_we;
    logic [9:0]   pw_par_waddr;
    logic [96:0]  pw_par_wdata;
    logic         pw_w_valid, pw_w_ready;
    logic [255:0] pw_w_data;
    logic         pw_out_valid;
    logic [127:0] pw_out_q;
    logic [31:0]  pw_out_raw;
    logic [6:0]   pw_out_oct;
    logic [5:0]   pw_out_pix;
    logic [3:0]   pw_out_lane;

    domofon_cnn_pw_core u_pw (
        .clk(clk), .rst_n(rst_n),
        .cfg_in_tiles(pw_in_tiles), .cfg_out_tiles(pw_out_tiles),
        .cfg_n_pix(pw_n_pix), .cfg_raw_out(pw_raw),
        .start(pw_start), .busy(pw_busy), .done(pw_done),
        .act_we(pw_act_we), .act_waddr(pw_act_waddr), .act_wdata(pw_act_wdata),
        .par_we(pw_par_we), .par_waddr(pw_par_waddr), .par_wdata(pw_par_wdata),
        .w_valid(pw_w_valid), .w_ready(pw_w_ready), .w_data(pw_w_data),
        .out_valid(pw_out_valid), .out_q(pw_out_q), .out_raw(pw_out_raw),
        .out_oc_tile(pw_out_oct), .out_pix(pw_out_pix), .out_lane(pw_out_lane)
    );

    logic         dw_start, dw_busy, dw_done;
    logic [7:0]   dw_in_w, dw_in_h;
    logic         dw_stride2;
    logic         dw_w_valid, dw_w_ready;
    logic [255:0] dw_w_data;
    logic         dw_par_we;
    logic [4:0]   dw_par_waddr;
    logic [96:0]  dw_par_wdata;
    logic         dw_a_valid, dw_a_ready;
    logic [255:0] dw_a_data;
    logic         dw_out_valid;
    logic [255:0] dw_out_data;
    logic [7:0]   dw_out_x, dw_out_y;

    domofon_cnn_dw_core u_dw (
        .clk(clk), .rst_n(rst_n),
        .cfg_in_w(dw_in_w), .cfg_in_h(dw_in_h), .cfg_stride2(dw_stride2),
        .start(dw_start), .busy(dw_busy), .done(dw_done),
        .w_valid(dw_w_valid), .w_ready(dw_w_ready), .w_data(dw_w_data),
        .par_we(dw_par_we), .par_waddr(dw_par_waddr), .par_wdata(dw_par_wdata),
        .a_valid(dw_a_valid), .a_ready(dw_a_ready), .a_data(dw_a_data),
        .out_valid(dw_out_valid), .out_data(dw_out_data),
        .out_x(dw_out_x), .out_y(dw_out_y)
    );

    // ------------------------------------------------------------------
    // current-layer registers
    // ------------------------------------------------------------------
    logic [1:0]  d_kind;
    logic [31:0] d_in_c, d_in_h, d_in_w, d_out_c, d_out_h, d_out_w;
    logic [31:0] d_stride, d_waddr, d_paddr, d_src, d_dst;
    logic [31:0] in_cpad, out_cpad, in_tiles, oc_tiles, n_pix_total;
    logic [31:0] cur_src_base, cur_dst_base;
    logic [31:0] n_layers;
    logic [5:0]  layer;
    assign status_layer = layer;

    function automatic logic [31:0] buf_base(input logic [31:0] sel);
        case (sel)
            32'd0: return cfg_bufa;
            32'd1: return cfg_bufb;
            32'd2: return cfg_bufin;
            default: return cfg_bufout;
        endcase
    endfunction

    // 16B chparam entry -> core par word
    function automatic logic [96:0] par_unpack(input logic [127:0] h);
        return {h[31:0],                 // bias
                h[47:32],                // m_pos
                {h[63], h[63:48]},       // m_neg sign-extended to 17b
                h[69:64],                // sh_pos (low 6 bits of byte 8)
                h[77:72],                // sh_neg (low 6 bits of byte 9)
                20'd0};
    endfunction

    // ------------------------------------------------------------------
    // output-write FIFO (pushed by the collect block, popped by mem ctrl)
    // ------------------------------------------------------------------
    localparam int OfDepth = 64;
    logic [255:0] of_data [OfDepth];
    logic [31:0]  of_addr [OfDepth];
    logic [31:0]  of_strb [OfDepth];
    logic [6:0]   of_wr, of_rd;
    wire          of_empty = (of_wr == of_rd);

    logic [31:0] blk_base_pix;
    logic [31:0] cur_tile;
    logic [31:0] fc_stage [8];
    logic [2:0]  fc_stage_cnt;
    logic [31:0] fc_word_idx;
    logic        collect_reset;

    // 3-stage collect pipeline: the output byte address needs a multiply
    // (gpix*out_cpad, and for dw also y*d_out_w) which -- combined with the
    // adds and the of_addr RAM write in one cycle -- was the 17.6ns critical
    // path. Split each multiply into its own registered stage. Outputs are
    // sparse (>=1 cycle apart in the serial drains) so the added latency is
    // free; S_NEXT waits for the pipeline to drain via collect_busy.
    // mode: 0 = pw int8 (16B half-word), 1 = dw (full 32B), 2 = fc (full 32B)
    logic        c1_valid, c1b_valid, c2_valid, c3_valid;
    logic [1:0]  c1_mode, c1b_mode, c2_mode, c3_mode;
    logic [255:0] c1_data, c1b_data, c2_data, c3_data;
    logic [31:0] c1_gpix, c1b_mul, c2_byteoff;
    logic [31:0] c1_oct, c1_tile, c1_fcidx;
    logic [31:0] c1b_oct, c1b_tile, c1b_fcidx;
    logic [31:0] c3_addr, c3_strb;
    wire         collect_busy = c1_valid | c1b_valid | c2_valid | c3_valid;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            of_wr <= '0;
            fc_stage_cnt <= '0;
            fc_word_idx <= '0;
            c1_valid <= 1'b0; c1b_valid <= 1'b0; c2_valid <= 1'b0; c3_valid <= 1'b0;
        end else begin
            c1_valid <= 1'b0;
            if (collect_reset) begin
                of_wr <= '0;
                fc_stage_cnt <= '0;
                fc_word_idx <= '0;
                c1_valid <= 1'b0; c1b_valid <= 1'b0; c2_valid <= 1'b0; c3_valid <= 1'b0;
            end else begin
                // ---- input stage: gather outputs, one mult (dw gpix) ----
                if (pw_out_valid && !pw_raw) begin
                    c1_valid <= 1'b1;
                    c1_mode  <= 2'd0;
                    c1_gpix  <= blk_base_pix + 32'(pw_out_pix);
                    c1_oct   <= 32'(pw_out_oct);
                    c1_data  <= {128'd0, pw_out_q};   // half-word placed in c2
                end else if (pw_out_valid && pw_raw) begin
                    fc_stage[fc_stage_cnt] <= pw_out_raw;
                    if (fc_stage_cnt == 3'd7) begin
                        for (int i = 0; i < 7; i++) c1_data[i*32 +: 32] <= fc_stage[i];
                        c1_data[7*32 +: 32] <= pw_out_raw;
                        c1_valid <= 1'b1;
                        c1_mode  <= 2'd2;
                        c1_fcidx <= fc_word_idx;
                        fc_word_idx <= fc_word_idx + 32'd1;
                        fc_stage_cnt <= '0;
                    end else begin
                        fc_stage_cnt <= fc_stage_cnt + 3'd1;
                    end
                end else if (dw_out_valid) begin
                    c1_valid <= 1'b1;
                    c1_mode  <= 2'd1;
                    c1_gpix  <= 32'(dw_out_y) * d_out_w + 32'(dw_out_x);
                    c1_tile  <= cur_tile;
                    c1_data  <= dw_out_data;
                end

                // ---- stage 1b: the gpix*out_cpad multiply, isolated ----
                c1b_valid <= c1_valid;
                c1b_mode  <= c1_mode;
                c1b_data  <= c1_data;
                c1b_mul   <= c1_gpix * out_cpad;
                c1b_oct   <= c1_oct;
                c1b_tile  <= c1_tile;
                c1b_fcidx <= c1_fcidx;

                // ---- stage 2: add the (shift-only) offset -> byteoff ----
                c2_valid <= c1b_valid;
                c2_mode  <= c1b_mode;
                c2_data  <= c1b_data;
                unique case (c1b_mode)
                    2'd0: c2_byteoff <= c1b_mul + (c1b_oct << 4);
                    2'd1: c2_byteoff <= c1b_mul + (c1b_tile << 5);
                    default: c2_byteoff <= c1b_fcidx << 5; // fc: shift only
                endcase

                // ---- stage 3: form address + strobe/data placement ----
                c3_valid <= c2_valid;
                c3_mode  <= c2_mode;
                if (c2_mode == 2'd0) begin
                    c3_addr <= cur_dst_base + {c2_byteoff[31:5], 5'b0};
                    c3_strb <= c2_byteoff[4] ? 32'hFFFF_0000 : 32'h0000_FFFF;
                    c3_data <= c2_byteoff[4] ? {c2_data[127:0], 128'd0} : c2_data;
                end else begin
                    c3_addr <= cur_dst_base + c2_byteoff;
                    c3_strb <= 32'hFFFF_FFFF;
                    c3_data <= c2_data;
                end

                // ---- push into the output FIFO ----
                if (c3_valid) begin
                    of_addr[of_wr[5:0]] <= c3_addr;
                    of_strb[of_wr[5:0]] <= c3_strb;
                    of_data[of_wr[5:0]] <= c3_data;
                    of_wr <= of_wr + 7'd1;
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // memory controller: write-priority, single outstanding read
    // ------------------------------------------------------------------
    logic        rd_req;         // level from FSM
    logic [31:0] rd_addr;
    logic        rd_inflight;
    logic        rd_done;        // 1-cycle pulse with rd_data valid
    logic [255:0] rd_data;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            req_valid <= 1'b0;
            req_write <= 1'b0;
            rd_inflight <= 1'b0;
            rd_done <= 1'b0;
            of_rd <= '0;
        end else begin
            rd_done <= 1'b0;
            if (req_valid && req_ready)
                req_valid <= 1'b0;
            if (resp_valid && rd_inflight) begin
                rd_inflight <= 1'b0;
                rd_data <= resp_data;
                rd_done <= 1'b1;
            end
            if (!req_valid || req_ready) begin
                // port free next cycle: pick next op (writes first)
                if (!of_empty) begin
                    req_valid <= 1'b1;
                    req_write <= 1'b1;
                    req_addr  <= of_addr[of_rd[5:0]];
                    req_wdata <= of_data[of_rd[5:0]];
                    req_wstrb <= of_strb[of_rd[5:0]];
                    of_rd <= of_rd + 7'd1;
                end else if (rd_req && !rd_inflight && !rd_done) begin
                    req_valid <= 1'b1;
                    req_write <= 1'b0;
                    req_addr  <= rd_addr;
                    rd_inflight <= 1'b1;
                end
            end
            if (collect_reset)
                of_rd <= '0;
        end
    end

    // ------------------------------------------------------------------
    // sequencer FSM
    // ------------------------------------------------------------------
    typedef enum logic [4:0] {
        S_IDLE, S_HDR, S_DESC_LO, S_DESC_HI, S_DERIVE, S_DERIVE2, S_DERIVE3,
        P_PAR_RD, P_PAR_W,
        P_BLK, P_ACT_RD, P_ACT_W, P_GO, P_W_RD, P_W_PUSH, P_WAIT,
        D_TILE, D_PAR_RD, D_PAR_W, D_GO, D_W_RD, D_W_PUSH,
        D_FEED_RD, D_FEED_PUSH, D_WAIT,
        S_NEXT, S_DONE
    } state_e;
    state_e state;

    // sequential prefetch hint: everything the sequencer reads is a
    // consecutive run except the DW pixel feed with channel stride
    // (in_tiles > 1); the first dw layer (32ch) is fully sequential.
    always_comb begin
        case (state)
            D_FEED_RD, D_FEED_PUSH: req_seq_hint = (in_tiles == 32'd1);
            default:                req_seq_hint = 1'b1;
        endcase
    end

    logic [31:0] cnt;            // generic loop counter
    logic [31:0] dv_ihw, dv_npx, dv_icp, dv_np;  // S_DERIVE staged products
    // incremental PW read addressing (avoids per-block/pixel address mults
    // on the timing-critical rd_addr path)
    logic [31:0] in_cpad8;       // block stride in bytes = in_cpad << 3
    logic [31:0] wtiles;         // oc_tiles * in_tiles (for wbytes)
    logic [31:0] blk_src_base;   // byte addr of current pixel block's row 0
    logic [31:0] pix_src_base;   // byte addr of current pixel's tile 0
    logic [31:0] act_row;        // SRAM word base for current pixel = pix*in_tiles
    logic [31:0] dw_npix;        // d_in_h*d_in_w (dw feed pixel count)
    logic [31:0] feed_addr;      // byte addr of current dw feed pixel
    logic [31:0] blk, n_blocks;
    logic [31:0] act_pix, act_tile;
    logic [31:0] woff, wbytes;
    logic [31:0] feed_pix;
    logic [31:0] np;             // pixels in current block
    logic [127:0] par_half;
    logic         par_odd;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            busy <= 1'b0;
            done <= 1'b0;
            rd_req <= 1'b0;
            pw_start <= 1'b0;
            dw_start <= 1'b0;
            pw_w_valid <= 1'b0;
            dw_w_valid <= 1'b0;
            dw_a_valid <= 1'b0;
            pw_act_we <= 1'b0;
            pw_par_we <= 1'b0;
            dw_par_we <= 1'b0;
            collect_reset <= 1'b0;
            layer <= '0;
        end else begin
            done <= 1'b0;
            pw_start <= 1'b0;
            dw_start <= 1'b0;
            pw_act_we <= 1'b0;
            pw_par_we <= 1'b0;
            dw_par_we <= 1'b0;
            collect_reset <= 1'b0;

            unique case (state)
                S_IDLE: begin
                    if (start) begin
                        busy <= 1'b1;
                        layer <= '0;
                        collect_reset <= 1'b1;
                        rd_req <= 1'b1;
                        rd_addr <= cfg_blob_base;
                        state <= S_HDR;
                    end
                end
                S_HDR: begin
                    if (rd_done) begin
                        n_layers <= rd_data[64 +: 32];
                        rd_addr <= cfg_blob_base + 32'd64;
                        state <= S_DESC_LO;
                    end
                end
                S_DESC_LO: begin
                    // rd_addr preset by S_HDR / S_NEXT
                    rd_req <= 1'b1;
                    if (rd_done) begin
                        d_kind   <= rd_data[0 +: 2];
                        d_in_c   <= rd_data[32 +: 32];
                        d_in_h   <= rd_data[64 +: 32];
                        d_in_w   <= rd_data[96 +: 32];
                        d_out_c  <= rd_data[128 +: 32];
                        d_out_h  <= rd_data[160 +: 32];
                        d_out_w  <= rd_data[192 +: 32];
                        d_stride <= rd_data[224 +: 32];
                        rd_addr <= rd_addr + 32'd32;
                        state <= S_DESC_HI;
                    end
                end
                S_DESC_HI: begin
                    if (rd_done) begin
                        d_waddr <= rd_data[0 +: 32];
                        d_paddr <= rd_data[32 +: 32];
                        d_src   <= rd_data[64 +: 32];
                        d_dst   <= rd_data[96 +: 32];
                        rd_req <= 1'b0;
                        state <= S_DERIVE;
                    end
                end
                // per-layer derived values -- split across 3 cycles so the
                // chained multiplies (FC: d_in_c*d_in_h*d_in_w; conv:
                // d_out_h*d_out_w) don't form one ~6.6ns path. This runs once
                // per layer (28x/inference), so the extra cycles are free.
                S_DERIVE: begin        // stage 1: first-level products
                    dv_ihw <= d_in_h * d_in_w;      // FC inner (x d_in_c next)
                    dv_npx <= d_out_h * d_out_w;     // conv pixel count
                    state  <= S_DERIVE2;
                end
                S_DERIVE2: begin       // stage 2: finish icp/npx (one mult)
                    if (d_kind == 2'd2) begin
                        dv_icp <= d_in_c * dv_ihw;
                        dv_np  <= 32'd1;
                    end else begin
                        dv_icp <= ((d_in_c + 31) / 32) * 32;
                        dv_np  <= dv_npx;
                    end
                    state <= S_DERIVE3;
                end
                S_DERIVE3: begin       // stage 3: shifts/masks + dispatch
                    in_cpad  <= dv_icp;
                    in_tiles <= dv_icp / 32;
                    out_cpad <= ((d_out_c + 31) / 32) * 32;
                    oc_tiles <= (d_out_c + 15) / 16;
                    n_pix_total <= dv_np;
                    n_blocks <= (dv_np + 7) / 8;   // pixel block = 8
                    cur_src_base <= buf_base(d_src);
                    cur_dst_base <= buf_base(d_dst);
                    in_cpad8 <= dv_icp << 3;              // block byte stride
                    wtiles   <= ((d_out_c + 15) / 16) * (dv_icp / 32);
                    blk_src_base <= buf_base(d_src);      // first block at row 0
                    cnt <= '0;
                    par_odd <= 1'b0;
                    if (d_kind == 2'd1) begin
                        dw_in_w <= 8'(d_in_w);
                        dw_in_h <= 8'(d_in_h);
                        dw_stride2 <= (d_stride == 32'd2);
                        dw_npix <= dv_ihw;        // d_in_h*d_in_w, precomputed
                        cur_tile <= '0;
                        state <= D_TILE;
                    end else begin
                        pw_in_tiles  <= 12'(dv_icp / 32);
                        pw_out_tiles <= 7'((d_out_c + 15) / 16);
                        pw_raw <= (d_kind == 2'd2);
                        rd_addr <= cfg_blob_base + d_paddr;
                        rd_req <= 1'b1;
                        state <= P_PAR_RD;
                    end
                end

                // ---------------- pointwise / fc ----------------
                P_PAR_RD: begin
                    if (rd_done) begin
                        rd_req <= 1'b0;
                        par_half <= rd_data[127:0];
                        par_odd <= 1'b0;
                        state <= P_PAR_W;
                    end
                end
                P_PAR_W: begin
                    pw_par_we <= 1'b1;
                    pw_par_waddr <= 10'(cnt);
                    pw_par_wdata <= par_unpack(par_odd ? rd_data[255:128] : par_half);
                    if (!par_odd) begin
                        par_odd <= 1'b1;
                        cnt <= cnt + 32'd1;
                    end else begin
                        cnt <= cnt + 32'd1;
                        if (cnt + 32'd1 >= d_out_c) begin
                            blk <= '0;
                            state <= P_BLK;
                        end else begin
                            rd_addr <= rd_addr + 32'd32;
                            rd_req <= 1'b1;
                            state <= P_PAR_RD;
                        end
                    end
                end
                P_BLK: begin
                    np <= (blk == n_blocks - 1 && (n_pix_total % 8) != 0)
                          ? (n_pix_total % 8) : 8;
                    blk_base_pix <= blk * 8;              // blk<<3, shift
                    act_pix <= '0;
                    act_tile <= '0;
                    act_row <= '0;
                    pix_src_base <= blk_src_base;         // incremental, no mult
                    state <= P_ACT_RD;
                    rd_addr <= blk_src_base;
                    rd_req <= 1'b1;
                end
                P_ACT_RD: begin
                    if (rd_done) begin
                        rd_req <= 1'b0;
                        state <= P_ACT_W;
                    end
                end
                P_ACT_W: begin
                    pw_act_we <= 1'b1;
                    pw_act_waddr <= 11'(act_row + act_tile);   // incremental
                    pw_act_wdata <= rd_data;
                    if (act_tile + 1 >= in_tiles) begin
                        act_tile <= '0;
                        if (act_pix + 1 >= np) begin
                            state <= P_GO;
                        end else begin
                            act_pix <= act_pix + 32'd1;
                            act_row <= act_row + in_tiles;         // += stride
                            pix_src_base <= pix_src_base + in_cpad; // += stride
                            rd_addr <= pix_src_base + in_cpad;
                            rd_req <= 1'b1;
                            state <= P_ACT_RD;
                        end
                    end else begin
                        act_tile <= act_tile + 32'd1;
                        rd_addr <= rd_addr + 32'd32;
                        rd_req <= 1'b1;
                        state <= P_ACT_RD;
                    end
                end
                P_GO: begin
                    pw_n_pix <= 6'(np);
                    pw_start <= 1'b1;
                    woff <= '0;
                    wbytes <= wtiles << 9;   // oc_tiles*in_tiles*512, precomputed
                    rd_addr <= cfg_blob_base + d_waddr;
                    rd_req <= 1'b1;
                    state <= P_W_RD;
                end
                P_W_RD: begin
                    if (rd_done) begin
                        rd_req <= 1'b0;
                        pw_w_data <= rd_data;
                        pw_w_valid <= 1'b1;
                        state <= P_W_PUSH;
                    end
                end
                P_W_PUSH: begin
                    if (pw_w_valid && pw_w_ready) begin
                        pw_w_valid <= 1'b0;
                        if (woff + 32 >= wbytes) begin
                            state <= P_WAIT;
                        end else begin
                            woff <= woff + 32'd32;
                            rd_addr <= rd_addr + 32'd32;
                            rd_req <= 1'b1;
                            state <= P_W_RD;
                        end
                    end
                end
                P_WAIT: begin
                    if (pw_done) begin
                        if (blk + 1 >= n_blocks) begin
                            state <= S_NEXT;
                        end else begin
                            blk <= blk + 32'd1;
                            blk_src_base <= blk_src_base + in_cpad8; // += stride
                            state <= P_BLK;
                        end
                    end
                end

                // ---------------- depthwise ----------------
                D_TILE: begin
                    cnt <= '0;
                    rd_addr <= cfg_blob_base + d_paddr + cur_tile * 32 * 16;
                    rd_req <= 1'b1;
                    state <= D_PAR_RD;
                end
                D_PAR_RD: begin
                    if (rd_done) begin
                        rd_req <= 1'b0;
                        par_half <= rd_data[127:0];
                        par_odd <= 1'b0;
                        state <= D_PAR_W;
                    end
                end
                D_PAR_W: begin
                    dw_par_we <= 1'b1;
                    dw_par_waddr <= 5'(cnt);
                    dw_par_wdata <= par_unpack(par_odd ? rd_data[255:128] : par_half);
                    if (!par_odd) begin
                        par_odd <= 1'b1;
                        cnt <= cnt + 32'd1;
                    end else begin
                        cnt <= cnt + 32'd1;
                        if (cnt + 32'd1 >= 32) begin
                            state <= D_GO;
                        end else begin
                            rd_addr <= rd_addr + 32'd32;
                            rd_req <= 1'b1;
                            state <= D_PAR_RD;
                        end
                    end
                end
                D_GO: begin
                    dw_start <= 1'b1;
                    cnt <= '0;
                    rd_addr <= cfg_blob_base + d_waddr + cur_tile * 32 * 16;
                    rd_req <= 1'b1;
                    state <= D_W_RD;
                end
                D_W_RD: begin
                    if (rd_done) begin
                        rd_req <= 1'b0;
                        dw_w_data <= rd_data;
                        dw_w_valid <= 1'b1;
                        state <= D_W_PUSH;
                    end
                end
                D_W_PUSH: begin
                    if (dw_w_valid && dw_w_ready) begin
                        dw_w_valid <= 1'b0;
                        if (cnt + 1 >= 16) begin
                            feed_pix <= '0;
                            feed_addr <= cur_src_base + cur_tile * 32; // cur_tile<<5
                            rd_addr <= cur_src_base + cur_tile * 32;
                            rd_req <= 1'b1;
                            state <= D_FEED_RD;
                        end else begin
                            cnt <= cnt + 32'd1;
                            rd_addr <= rd_addr + 32'd32;
                            rd_req <= 1'b1;
                            state <= D_W_RD;
                        end
                    end
                end
                D_FEED_RD: begin
                    if (rd_done) begin
                        rd_req <= 1'b0;
                        dw_a_data <= rd_data;
                        dw_a_valid <= 1'b1;
                        state <= D_FEED_PUSH;
                    end
                end
                D_FEED_PUSH: begin
                    if (dw_a_valid && dw_a_ready) begin
                        dw_a_valid <= 1'b0;
                        if (feed_pix + 1 >= dw_npix) begin
                            state <= D_WAIT;
                        end else begin
                            feed_pix <= feed_pix + 32'd1;
                            feed_addr <= feed_addr + in_cpad;   // += stride
                            rd_addr <= feed_addr + in_cpad;
                            rd_req <= 1'b1;
                            state <= D_FEED_RD;
                        end
                    end
                end
                D_WAIT: begin
                    if (dw_done) begin
                        if (cur_tile + 1 >= in_tiles) begin
                            state <= S_NEXT;
                        end else begin
                            cur_tile <= cur_tile + 32'd1;
                            state <= D_TILE;
                        end
                    end
                end

                // ---------------- next layer ----------------
                S_NEXT: begin
                    // let the collect pipeline AND the write FIFO fully drain
                    // -- including posted writes still awaiting B responses --
                    // before switching layers (the next layer reads what this
                    // one wrote)
                    if (!collect_busy && of_empty && !req_valid && mem_wr_idle) begin
                        if (32'(layer) + 1 >= n_layers) begin
                            state <= S_DONE;
                        end else begin
                            layer <= layer + 6'd1;
                            rd_addr <= cfg_blob_base + 32'd64
                                       + (32'(layer) + 32'd1) * 64;
                            rd_req <= 1'b1;
                            state <= S_DESC_LO;
                        end
                    end
                end
                S_DONE: begin
                    busy <= 1'b0;
                    done <= 1'b1;
                    state <= S_IDLE;
                end
                default: state <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
