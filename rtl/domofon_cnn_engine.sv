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

module domofon_cnn_engine #(
    // Pixel block size. MUST equal the MaxPix that u_pw is built with --
    // the engine uploads exactly this many pixels of activations per block
    // and pw_core indexes acc[] by the same number. It used to be hardcoded
    // as a literal 16 in four separate places (n_blocks, in_cpad8, the
    // last-block remainder, blk_base_pix), which is exactly the shape of
    // thing that drifts out of sync with pw_core's parameter; it is now
    // passed down to u_pw so the two cannot disagree.
    //
    // Weights are re-streamed from DDR for EVERY pixel block (P_W_RD /
    // P_W_PUSH below), so this number directly divides total weight
    // traffic: ~76MB/inference at 8, half at 16, half again at 32.
    // Must be a power of two (the arithmetic below uses shifts and masks).
    parameter int PixBlock = 32
) (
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

    localparam int PixShift = $clog2(PixBlock);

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

    // On-chip weight cache. PW reloads the layer's ENTIRE weight block from
    // LPDDR4B for every 32-pixel block, so measured across YuNet it reads
    // 211,456 words out of a blob that is 3,460 words long -- a 61x re-read,
    // and 45% of PW's memory traffic. The widest layer's weight block is 128
    // words (4KB), against 112 free M20K, so the whole thing fits on-chip
    // several times over.
    //
    // Filled opportunistically from the FIRST block's normal load rather than
    // by a separate pass: no extra traffic, and nothing to keep coherent.
    // Cleared per layer. Layers whose block does not fit (SFace's FC has 6MB)
    // simply never set wcache_ok and keep streaming.
    // 128 words, not 512: YuNet's widest weight block is exactly 128 (L13 and
    // friends, 64 in x 64 out), and SFace's PW layers are far past any cache
    // this size so they gain nothing from the extra depth either way. The
    // first cut used 512 and cost 15 MHz of clk_cnn (205.13 -> 190.37) for
    // depth nothing uses.
    localparam int WCacheWords = 128;
    logic [255:0] wcache [WCacheWords];
    logic [31:0]  wc_i;          // plain register index -- never an expression
    logic [31:0]  wc_len;        // words in this layer's weight block
    logic         wcache_fit;    // block fits the cache
    logic         wcache_ok;     // cache holds THIS layer's weights
    logic [255:0] pw_w_data;
    logic         pw_out_valid;
    logic [127:0] pw_out_q;
    logic [31:0]  pw_out_raw;
    logic [6:0]   pw_out_oct;
    logic [5:0]   pw_out_pix;
    logic [3:0]   pw_out_lane;

    domofon_cnn_pw_core #(.MaxPix(PixBlock)) u_pw (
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
    // 10 bits since the DW core grew past SFace's 112px ceiling: YuNet's
    // first depthwise layer is 320 wide, and 8'(320) truncates to 64 --
    // which is exactly how the first YuNet run hung, at layer 2.
    logic [9:0]   dw_in_w, dw_in_h;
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
    logic [9:0]   dw_out_x, dw_out_y;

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
    // 3 bits since format v2: kinds 3=maxpool, 4=resize, 5=add joined
    // 0=pw / 1=dw / 2=fc. Blobs written for v1 leave the upper bit clear.
    logic [2:0]  d_kind;
    logic [31:0] d_in_c, d_in_h, d_in_w, d_out_c, d_out_h, d_out_w;
    logic [31:0] d_stride, d_waddr, d_paddr, d_src, d_dst;
    logic [31:0] d_src_off, d_dst_off, d_src2_off;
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
    // EXPERIMENT (2026-07-25): 64 -> 128 alongside the bigger pixel blocks +
    // 4x-parallel drains -- a full oc-tile drain burst now lands np
    // entries (one beat per pixel) at 1 beat / 4 cycles, and two adjacent
    // oc tiles' bursts can overlap the FIFO before writes (~10 cycles
    // each, write-priority) catch up; 64 was projected to peak within a
    // few entries of full. There is NO overflow check on the push side
    // (silent data loss), so the margin has to come from capacity.
    localparam int OfDepth = 128;
    logic [255:0] of_data [OfDepth];
    logic [31:0]  of_addr [OfDepth];
    logic [31:0]  of_strb [OfDepth];
    logic [7:0]   of_wr, of_rd;
    wire          of_empty = (of_wr == of_rd);
    // The expander pushes far faster than the write path drains, so unlike
    // the core drains (which are naturally paced by compute) it has to be
    // told to wait. The FIFO has no overflow detection -- an overrun would
    // silently corrupt output -- so the margin is deliberately generous.
    wire          of_room  = ((of_wr - of_rd) < 8'(OfDepth - 4));

    // Write batching. The port arbitration below used to take a write the
    // moment one existed, which turned every isolated write into TWO bus
    // turnarounds -- 458ns of the 229ns-a-piece penalty for a 32B write that
    // the board cost model measures at ~0 on its own. That is how writes end
    // up costing 5% of engine time while turnarounds cost 10%.
    //
    // MEASURED NULL RESULT (2026-08-15): this bought nothing. SFace 52.51 ->
    // 52.53ms and YuNet's engine 52.3 -> 52.3ms on the board, i.e. inside
    // noise, against a cost-model estimate of ~5ms. The reason is that
    // !rd_req is almost always true when writes are queued -- the engine
    // already alternates compute-and-store phases with read phases, so writes
    // were leaving in runs before this existed and the condition below is
    // satisfied on arrival.
    //
    // Kept because it is correct, bounded and costs nothing, and it removes a
    // pathology that simply does not arise in these two networks. Do NOT read
    // it as "writes are batched now" and build on that: the 10% the cost
    // model attributes to turnarounds comes from the read/write structure of
    // a layer, not from this arbitration, and no arbitration tweak reaches it.
    //
    // So hold writes until a run is worth starting, then drain the whole run.
    // Three things force a drain regardless, and between them there is no way
    // to sit on a partial batch forever:
    //   - the FIFO is filling (of_room), which would stall the producer
    //   - no read is pending (!rd_req), i.e. the port would idle anyway
    //   - a run already started (wr_run), which finishes what it began
    // The layer barrier needs no special case: it waits on of_empty with
    // rd_req low, so !rd_req releases the batch.
    localparam int OF_BATCH = 16;   // 8x margin to OfDepth's 128
    logic         wr_run;
    wire [7:0]    of_level = of_wr - of_rd;

    // expander -> output FIFO handoff (the FIFO is written in the collect
    // block; a second driver there would be a multi-driver error)
    logic        xp_push;
    logic [31:0] xp_push_addr;
    logic [255:0] xp_push_data;

    // ---- maxpool 2x2 stride 2 (kind 3) ----------------------------------
    // No MACs, no cores: read the four input words of each 2x2 window,
    // take a per-lane signed max over the 32 int8 channels, push one word.
    // Channels are the innermost loop so the four corner reads for
    // successive channel tiles land next to each other.
    logic [31:0] mp_oy, mp_ox, mp_ct;
    logic [1:0]  mp_step;              // which corner of the window
    logic [255:0] mp_acc;
    // Per-tile partial maxima, so one output pixel's whole even row (and then
    // its whole odd row) can be READ AS ONE STREAM instead of a blocking
    // round trip per word. A pixel's in_tiles tiles are contiguous in memory
    // and the window's two columns are adjacent, so those 2*in_tiles words
    // are consecutive -- exactly what the stream engine wants.
    //
    // Measured before the change: maxpool 21.72ms of a 101ms inference for
    // 0.6 of 240 MMAC, at 153-307 cycles per output pixel, because M_RD
    // issued one read and waited for it, four or eight times per pixel.
    // Sized in ACCUMULATORS, not pixels: one chunk holds mp_px output pixels of
    // in_tiles tiles each, so a deep layer takes fewer pixels per chunk and the
    // array stays one size. 16 x 256b is 4Kb.
    //
    // Chunking matters as much as streaming did. With one pixel per chunk the
    // of_empty gate in front of every stream put the previous pixel's WRITE
    // round trip in series with the next pixel's reads, which is why L3
    // (in_tiles=1, one output word per pixel) gained 4% while L12 (in_tiles=2)
    // gained 49%. Consecutive output pixels read adjacent input columns, so
    // 2*mp_px*in_tiles words are still consecutive -- one stream amortises both
    // the memory latency and the of_empty wait across the whole chunk.
    localparam int MpAccs = 16;
    logic [255:0] mp_accs [MpAccs];
    logic [11:0]  mp_i;              // response index inside the current stream
    logic [11:0]  mp_words;          // words in the current chunk's stream
    logic [31:0]  mp_t;              // tile the current response belongs to
    logic         mp_c;              // which of the window's two columns
    logic [31:0]  mp_base;           // first accumulator of the current pixel
    // Plain REGISTER used as the array index, never an expression. Indexing
    // mp_accs[(mp_base + mp_t) & 4'hf] cost 2,036 ALMs (86% -> 90%) because
    // arithmetic in the index blocks RAM inference and Quartus builds the
    // array out of registers plus per-lane muxes instead -- the same trap
    // recorded for the Hough accumulator. Carrying the index by addition into
    // its own register keeps the array a memory.
    logic [31:0]  mp_idx;
    logic [31:0]  mp_px;             // pixels per chunk for this layer
    logic [31:0]  mp_chunk;          // pixels in the CURRENT chunk (tail may be short)
    logic [31:0]  mp_cstride;        // source bytes the whole chunk covers
    logic [31:0]  mp_pdone;          // pixels pushed from this chunk
    logic [31:0]  mp_wr;             // linear accumulator index for the push
    logic         mp_row;            // 0 = even input row, 1 = odd
    logic [31:0] mp_push_addr;
    // Maxpool writes its output tiles in exactly the order they are laid out
    // (ct innermost, then ox, then oy), so the destination address is simply
    // linear: +32B per push. That removes BOTH multiplies of the original
    // ((oy*out_w + ox)*in_tiles + ct)<<5 -- which, as a continuous assign
    // feeding the of_addr RAM write in one cycle, was a -5.12ns violator at
    // 180MHz (10.85ns against a 5.555ns period). Same mistake the pw/fc path
    // already made once and fixed with the c1_gpix/c1b_mul/c2_byteoff split.
    logic [31:0] mp_addr_r;
    // Read side needs the same treatment as resize's write side: the 2x2
    // window straddles two input rows, so a row base plus a column offset
    // plus two muxes, and no multiply on the rd_addr path.
    logic [31:0] mp_src_row;     // input row 2*mp_oy, col 0
    logic [31:0] mp_src_col;     // (2*mp_ox*in_tiles + mp_ct) << 5
    logic [31:0] mp_src_base_r;  // mp_src_row + mp_src_col, pre-summed
    logic [31:0] mp_row_stride;  // bytes per INPUT row = d_in_w*in_tiles<<5
    logic [31:0] mp_tile32;      // bytes per input pixel = in_tiles << 5
    // Resize reads ct, then ix, then iy -- exactly the input tensor's own
    // layout -- so its read address is a plain linear counter.
    logic [31:0] rs_rd_addr_r;
    logic [255:0] mp_push_data;
    logic        mp_push;
    logic        rs_push;
    logic [31:0] rs_push_addr;
    // Resize cannot use a single linear counter: the four quads of one input
    // pixel land on TWO different output rows. Split into a row base and a
    // column offset, both maintained incrementally, so the per-quad address
    // is adds and muxes only -- no multiply on the push path.
    logic [31:0] rs_row_base;    // byte addr of output row 2*rs_iy, col 0
    logic [31:0] rs_col_off;     // (2*rs_ix*in_tiles + rs_ct) << 5
    logic [31:0] rs_pix_base;    // rs_row_base + rs_col_off, pre-summed
    logic [31:0] rs_row_stride;  // bytes per output row = d_out_w*in_tiles<<5
    logic [31:0] rs_tile32;      // bytes per output pixel = in_tiles << 5
    logic        ad_push;

    // ---- resize nearest 2x (kind 4) -------------------------------------
    // One source word feeds four output words. Iterating the INPUT grid and
    // pushing four copies reads each source once; iterating the output grid
    // would read it four times.
    //
    // These three counters carry clk_cnn's critical path: at 32 bits their
    // carry chains are the longest thing in the domain, and resize is 2 of 89
    // layers, so the logic sits there costing Fmax while barely running.
    //
    // 12 bits, and deliberately NOT sized from what resize needs. Measured
    // 2026-08-17 over both blobs: resize layers peak at in_w 40, in_h 24 and
    // TWO channel tiles. Sizing from that is precisely the mistake that made
    // rd_stream_len slice in_tiles[6:0] because "YuNet never exceeds 2" --
    // it truncated SFace's 1568 tiles to 32 and stopped face recognition
    // matching anyone for a day (0ab4546). So the width comes from the
    // largest value any layer of either network carries: in_w 320 (9 b) and
    // in_tiles 1568 (11 b). 12 leaves margin over both.
    localparam int RS_W = 12;
    logic [RS_W-1:0] rs_iy, rs_ix, rs_ct;
    // Registered bounds, computed once when the layer starts. The loop must
    // not compare against the 32-bit descriptor fields: `rs_ix + 32'd1 <
    // d_in_w` widens the arithmetic back to 32 bits and leaves the wide
    // comparator on the path, so narrowing the counters alone buys nothing.
    // Comparing for equality against a registered last value keeps both the
    // adder and the comparator at RS_W.
    logic [RS_W-1:0] rs_iy_last, rs_ix_last, rs_ct_last;
    logic [1:0]  rs_quad;
    logic [255:0] rs_word;

    // ---- element-wise add (kind 5) --------------------------------------
    // Two reads, saturating int8 add per lane. Both operands share a scale
    // by construction (the compiler forces the producing layers onto one),
    // so this is a plain add and not a rescale.
    logic [31:0] ad_idx;
    // Total 32B words in the tensor, computed once per layer. It used to be
    // the loop bound itself -- `ad_idx+1 < (d_out_h*d_out_w*in_tiles)` --
    // two chained multiplies evaluated every cycle, and after the maxpool
    // and resize address paths were fixed this became the worst path at
    // -0.969ns. Third instance of the same class in this engine: a runtime
    // product on a per-cycle path. The other two hid in addresses, this one
    // in a comparison, which is why an address-only sweep missed it.
    logic [31:0] ad_total;
    logic [255:0] ad_a;
    // Same treatment maxpool got, and for the same reason: A_RD0/A_RD1 were
    // two blocking round trips per 32B word, 306 cycles per output pixel for
    // one saturating add. Both operands walk the tensor linearly, so a run of
    // words is consecutive in each -- one stream per operand per chunk.
    //
    // Two buffers rather than one with a read-modify-write: it keeps the adder
    // exactly where it already is (the FIFO write), and both arrays are read
    // at a PLAIN REGISTER index. Indexing by an expression is what cost the
    // maxpool array 2,095 ALMs and 15 MHz.
    localparam int AdChunk = 16;
    logic [255:0] ad_bufa [AdChunk];
    logic [255:0] ad_bufb [AdChunk];
    logic [31:0]  ad_n;              // words in the current chunk
    logic [31:0]  ad_i;              // fill index / push index
    logic [31:0]  ad_wr;

    function automatic logic [255:0] add_sat_i8x32(input logic [255:0] a,
                                                   input logic [255:0] b);
        for (int i = 0; i < 32; i++) begin
            automatic logic signed [9:0] t =
                $signed({{2{a[i*8+7]}}, a[i*8 +: 8]}) +
                $signed({{2{b[i*8+7]}}, b[i*8 +: 8]});
            add_sat_i8x32[i*8 +: 8] = (t >  10'sd127) ?  8'sd127 :
                                      (t < -10'sd127) ? -8'sd127 : t[7:0];
        end
    endfunction

    // per-lane signed max of two packed 32x int8 words
    function automatic logic [255:0] max_i8x32(input logic [255:0] a,
                                               input logic [255:0] b);
        for (int i = 0; i < 32; i++)
            max_i8x32[i*8 +: 8] = ($signed(a[i*8 +: 8]) > $signed(b[i*8 +: 8]))
                                  ? a[i*8 +: 8] : b[i*8 +: 8];
    endfunction

    logic [31:0] blk_base_pix;
    logic [31:0] cur_tile;
    logic        dw_tile_tog;  // flips once per D_TILE entry (see collect
                                // pipeline's dw_byteoff_r below)
    logic [31:0] fc_stage [8];
    logic [2:0]  fc_stage_cnt;
    logic [31:0] fc_word_idx;
    logic        collect_reset;

    // DW output byte offset (gpix*out_cpad + tile*32), maintained as a
    // running counter instead of recomputed via two multiplies per pixel.
    // DW emits pixels in strict raster order (x 0..w-1 per row, then y),
    // and the output buffer is row-major too, so successive pixels' byte
    // offsets differ by exactly out_cpad every single time -- no per-pixel
    // multiply needed, just an add of a per-layer-constant stride. Reset to
    // tile*32 (a cheap shift, not a real multiply) once per tile pass at
    // D_TILE entry, far from any timing-critical cycle. This is what
    // actually eliminated the 152MHz "c1_gpix"/mult_0 bottleneck below --
    // splitting the multiply into its own stage (the existing 3-stage
    // collect pipeline) was never going to help a multiply that isn't
    // needed in the hot path to begin with.
    logic [31:0] dw_byteoff_r;

    // 3-stage collect pipeline: the output byte address needs a multiply
    // (gpix*out_cpad) for pw/fc modes, which -- combined with the adds and
    // the of_addr RAM write in one cycle -- was the 17.6ns critical path.
    // Split each multiply into its own registered stage. Outputs are
    // sparse (>=1 cycle apart in the serial drains) so the added latency is
    // free; S_NEXT waits for the pipeline to drain via collect_busy.
    // mode: 0 = pw int8 (16B half-word), 1 = dw (full 32B), 2 = fc (full 32B)
    logic        c1_valid, c1b_valid, c2_valid, c3_valid;
    logic [1:0]  c1_mode, c1b_mode, c2_mode, c3_mode;
    logic [255:0] c1_data, c1b_data, c2_data, c3_data;
    logic [31:0] c1_gpix, c1b_mul, c2_byteoff;
    logic [31:0] c1_oct, c1_fcidx;
    logic [31:0] c1b_oct, c1b_fcidx;
    logic [31:0] c3_addr, c3_strb;
    wire         collect_busy = c1_valid | c1b_valid | c2_valid | c3_valid;

    // local shadow of dw_tile_tog (driven by the main FSM, toggled once per
    // D_TILE entry -- see below) to detect a new DW tile pass starting.
    // Deliberately NOT comparing cur_tile's own value: two single-tile DW
    // layers back to back would both have cur_tile==0, so a value-based
    // shadow could miss the boundary between them. A toggle always flips
    // on every real tile-pass start regardless of what cur_tile's value
    // happens to be.
    logic dw_tile_tog_shadow;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            of_wr <= '0;
            fc_stage_cnt <= '0;
            fc_word_idx <= '0;
            dw_byteoff_r <= '0;
            dw_tile_tog_shadow <= 1'b0;
            c1_valid <= 1'b0; c1b_valid <= 1'b0; c2_valid <= 1'b0; c3_valid <= 1'b0;
        end else begin
            c1_valid <= 1'b0;
            if (collect_reset) begin
                of_wr <= '0;
                fc_stage_cnt <= '0;
                fc_word_idx <= '0;
                dw_byteoff_r <= '0;
                dw_tile_tog_shadow <= dw_tile_tog;
                c1_valid <= 1'b0; c1b_valid <= 1'b0; c2_valid <= 1'b0; c3_valid <= 1'b0;
            end else begin
                // ---- input stage: gather outputs, one mult (dw gpix) ----
                if (dw_tile_tog != dw_tile_tog_shadow) begin
                    // new DW tile pass started: reset the running byte
                    // offset to tile*32 (cheap shift, rare event -- happens
                    // once per tile, nowhere near the per-pixel hot path)
                    dw_tile_tog_shadow <= dw_tile_tog;
                    dw_byteoff_r        <= cur_tile << 5;
                end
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
                    c1_gpix  <= dw_byteoff_r;   // already the full byte offset
                    c1_data  <= dw_out_data;
                    dw_byteoff_r <= dw_byteoff_r + out_cpad;
                end

                // ---- stage 1b: the gpix*out_cpad multiply, isolated (pw/fc
                // only -- dw's c1_gpix is already the full byte offset, see
                // dw_byteoff_r above, so it just rides through unchanged) ----
                // c1_gpix/out_cpad are declared 32-bit but any realistic
                // layer's pixel index / padded-channel-count fit comfortably
                // in 14/11 bits (same reasoning as dv_icp's narrowing above)
                // -- forced to fabric logic (c1b_mul below, to keep it clear
                // of the cross-instance DSP cascade that plagues the DW/PW
                // MAC lanes; see the DSP_BLOCK_BALANCING_IMPLEMENTATION
                // comment in golden_top.qsf), a full 32x32 multiply was too
                // slow for one cycle at 250MHz (same class of issue dv_icp
                // had before its own narrowing); a 14x11 is not.
                c1b_valid <= c1_valid;
                c1b_mode  <= c1_mode;
                c1b_data  <= c1_data;
                // 14 bits capped the pixel index at 16,383 -- fine for
                // SFace (112x112 = 12,544) but YuNet's first layer has
                // 192x320 = 61,440, so the index wrapped and later pixels
                // overwrote earlier ones. Widened to 18 bits (262,143);
                // the multiply is now 18x11 rather than 14x11, against a
                // 180MHz clock instead of the 250MHz the original
                // narrowing was fighting.
                c1b_mul   <= (c1_mode == 2'd1) ? c1_gpix : (32'(c1_gpix[17:0]) * 32'(out_cpad[10:0]));
                c1b_oct   <= c1_oct;
                c1b_fcidx <= c1_fcidx;

                // ---- stage 2: add the (shift-only) offset -> byteoff ----
                c2_valid <= c1b_valid;
                c2_mode  <= c1b_mode;
                c2_data  <= c1b_data;
                unique case (c1b_mode)
                    2'd0: c2_byteoff <= c1b_mul + (c1b_oct << 4);
                    2'd1: c2_byteoff <= c1b_mul;           // already complete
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
                // c3_valid (core outputs) and xp_push (im2col pre-pass) are
                // mutually exclusive by construction: the pre-pass runs to
                // completion before any layer starts, so no core can be
                // producing output while it pushes.
                if (c3_valid) begin
                    of_addr[of_wr[6:0]] <= c3_addr;
                    of_strb[of_wr[6:0]] <= c3_strb;
                    of_data[of_wr[6:0]] <= c3_data;
                    of_wr <= of_wr + 8'd1;
                end else if (xp_push) begin
                    of_addr[of_wr[6:0]] <= xp_push_addr;
                    of_strb[of_wr[6:0]] <= 32'hFFFF_FFFF;
                    of_data[of_wr[6:0]] <= xp_push_data;
                    of_wr <= of_wr + 8'd1;
                end else if (mp_push) begin
                    of_addr[of_wr[6:0]] <= mp_push_addr;
                    of_strb[of_wr[6:0]] <= 32'hFFFF_FFFF;
                    of_data[of_wr[6:0]] <= mp_push_data;
                    of_wr <= of_wr + 8'd1;
                end else if (rs_push) begin
                    of_addr[of_wr[6:0]] <= rs_push_addr;
                    of_strb[of_wr[6:0]] <= 32'hFFFF_FFFF;
                    of_data[of_wr[6:0]] <= rs_word;
                    of_wr <= of_wr + 8'd1;
                end else if (ad_push) begin
                    of_addr[of_wr[6:0]] <= cur_dst_base + (ad_idx << 5);
                    of_strb[of_wr[6:0]] <= 32'hFFFF_FFFF;
                    of_data[of_wr[6:0]] <= add_sat_i8x32(ad_bufa[ad_wr[3:0]],
                                                        ad_bufb[ad_wr[3:0]]);
                    of_wr <= of_wr + 8'd1;
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // memory controller: write-priority, single outstanding read, plus a
    // pipelined STREAM read mode (EXPERIMENT 2026-07-25 round 3).
    //
    // The FSM's per-beat request/response ping-pong (P_W_RD <-> P_W_PUSH
    // etc.) cost ~5-7 cycles per 32B beat even when mem_cdc's cnn-side
    // burst buffer had the data locally -- across ~1.2M weight beats per
    // inference that alone was ~40-55ms. Stream mode issues the NEXT
    // sequential read as soon as the port ACCEPTS the previous one
    // (req_ready) instead of waiting for its response; against buf hits
    // (ready+resp one cycle after issue) this sustains ~2 cycles/beat
    // with the bridge completely unchanged. Each beat still lands as a
    // normal rd_done/rd_data pulse, in issue order (the bridge is
    // single-outstanding-friendly and strictly ordered).
    //
    // Contract with the FSM: rd_stream_start is a 1-cycle pulse with
    // rd_stream_addr/len latched here on that pulse; the FSM only pulses
    // it when (a) no single-beat read is pending, (b) of_empty (write
    // backlog drains BETWEEN streams -- preserves the write-priority
    // discipline; a stream, once started, owns the port), and (c) the
    // sink is guaranteed ready for every beat of the whole stream (wbuf
    // slot free / act_mem write port -- both accept 1/cycle
    // unconditionally in the states that stream).
    // ------------------------------------------------------------------
    logic        rd_req;         // level from FSM
    // Batch-release condition, here rather than beside OF_BATCH because it
    // needs rd_req, which is declared at this point.
    wire         of_drain = (of_level >= 8'(OF_BATCH)) || !rd_req || !of_room;
    logic [31:0] rd_addr;
    logic        rd_inflight;
    logic        rd_done;        // 1-cycle pulse with rd_data valid
    logic [255:0] rd_data;

    logic        rd_stream_start;  // 1-cycle pulse from FSM
    logic [11:0] rd_stream_len;    // beats, 1..1568 (FC act load is the max)
    logic [31:0] rd_stream_addr;
    // Beat-to-beat address step in 32-byte words, 1 = consecutive. Every
    // caller but the DW pixel feed leaves it at 1 (defaulted alongside
    // rd_stream_start), so "consecutive only" was a convention of this
    // engine, not a property of the memory: each beat is an independent
    // 32B request either way, and the port returns them in order whatever
    // the addresses. Kept in 32B units so the increment stays an add on
    // bits [31:5] -- the same shape as the old +32 constant, rather than a
    // full-width variable add on a path that already sets clk_cnn.
    logic [10:0] rd_stream_stride;
    logic [10:0] str_stride_r;
    logic        str_active;
    logic [11:0] str_issue_cnt;
    logic [11:0] str_resp_cnt;
    logic [11:0] str_len_r;
    logic [31:0] str_addr_next;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            req_valid <= 1'b0;
            req_write <= 1'b0;
            wr_run    <= 1'b0;
            rd_inflight <= 1'b0;
            rd_done <= 1'b0;
            of_rd <= '0;
            str_active <= 1'b0;
            str_issue_cnt <= '0;
            str_resp_cnt <= '0;
        end else begin
            rd_done <= 1'b0;
            if (req_valid && req_ready)
                req_valid <= 1'b0;
            if (resp_valid && rd_inflight) begin
                rd_inflight <= 1'b0;
                rd_data <= resp_data;
                rd_done <= 1'b1;
            end
            // stream beat completion (rd_inflight is never set while a
            // stream is active -- FSM guarantee (a) above)
            if (resp_valid && str_active) begin
                rd_data <= resp_data;
                rd_done <= 1'b1;
                str_resp_cnt <= str_resp_cnt + 12'd1;
                if (str_resp_cnt + 12'd1 == str_len_r)
                    str_active <= 1'b0;
            end
            if (rd_stream_start) begin
                str_active    <= 1'b1;
                str_len_r     <= rd_stream_len;
                str_stride_r  <= rd_stream_stride;
                str_issue_cnt <= '0;
                str_resp_cnt  <= '0;
                str_addr_next <= rd_stream_addr;
            end
            // pipelined stream issue: next request as soon as the port
            // frees, NOT gated on the previous response
            if (str_active && (!req_valid || req_ready)
                && str_issue_cnt < str_len_r) begin
                req_valid <= 1'b1;
                req_write <= 1'b0;
                req_addr  <= str_addr_next;
                str_addr_next <= str_addr_next + {16'd0, str_stride_r, 5'd0};
                str_issue_cnt <= str_issue_cnt + 12'd1;
            end
            if (!str_active && !rd_stream_start && (!req_valid || req_ready)) begin
                // port free next cycle. Writes still win when they go, but
                // they go in runs now rather than one at a time.
                if (of_empty) wr_run <= 1'b0;
                if (!of_empty && (wr_run || of_drain)) begin
                    req_valid <= 1'b1;
                    req_write <= 1'b1;
                    wr_run    <= 1'b1;
                    req_addr  <= of_addr[of_rd[6:0]];
                    req_wdata <= of_data[of_rd[6:0]];
                    req_wstrb <= of_strb[of_rd[6:0]];
                    of_rd <= of_rd + 8'd1;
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
    typedef enum logic [5:0] {
        S_IDLE, S_HDR, S_DESC_LO, S_DESC_HI, S_DERIVE, S_DERIVE1B, S_DERIVE1C, S_DERIVE2, S_DERIVE3,
        X_LOAD_RD, X_LOAD_UNP, X_SWEEP_A, X_SWEEP_B, X_SWEEP_C, X_SWEEP_D, X_DRAIN,
        P_PAR_RD, P_PAR_W,
        P_BLK, P_ACT_STR, P_ACT_FEED, P_GO, P_W_STR, P_W_FEED, P_WAIT,
        D_TILE, D_PAR_RD, D_PAR_W, D_GO, D_W_STR, D_W_FEED,
        D_FEED_RD, D_FEED_PUSH, D_WAIT,
        D_FEED_STR, D_FEED_FILL, D_FEED_DRAIN,  // buffered feed, in_tiles==1
        M_SETUP, M_STR, M_ACC, M_PUSH, // maxpool 2x2/2 (format v2, kind 3)
        R_SETUP, R_RD, R_PUSH, // resize nearest 2x (kind 4)
        A_SETUP, A_STR0, A_FILL0, A_STR1, A_FILL1, A_PUSH, // element-wise add (kind 5)
        P_W_REPLAY,   // weights served from the on-chip cache
        // buffered expander row load -- appended here rather than next to
        // X_LOAD_RD so the existing state numbers (and the bench histogram
        // that names them) do not all shift
        X_LOAD_FILL, X_LOAD_UNP0,

        S_NEXT, S_DONE
    } state_e;
    state_e state;

    // maxpool write path (declared here: needs `state` and the enum above)
    assign mp_push = (state == M_PUSH) && of_room;
    assign mp_push_data = mp_accs[mp_wr[3:0]];
    // maxpool keeps the channel count, so out_tiles == in_tiles
    assign mp_push_addr = mp_addr_r;

    assign rs_push = (state == R_PUSH) && of_room;
    assign rs_push_addr = rs_pix_base
        + (rs_quad[1] ? rs_row_stride : 32'd0)
        + (rs_quad[0] ? rs_tile32    : 32'd0);

    assign ad_push = (state == A_PUSH) && of_room;

    // Prefetch hint. Everything the sequencer reads is a consecutive run
    // except the DW pixel feed, which is channel-strided: consecutive
    // pixels sit in_cpad bytes apart.
    //
    // The bridge holds one 512B window and serves any beat inside it, so a
    // strided walk still hits 512/in_cpad times per fetch. That is a large
    // win while the stride is small (L03 7.44 -> 3.61ms, L05 6.15 -> 4.86,
    // L07 3.72 -> 2.38 when this was turned on unconditionally) but turns
    // into pure overhead once in_cpad reaches the window size, because then
    // every single access lands in a fresh window and fetches 512B to use
    // 32 of them.
    //
    // That last case was measured, not predicted: turning the hint on
    // unconditionally REGRESSED every 512-channel DW layer (in_cpad == 512
    // exactly) by ~0.44ms each -- L13/L15/L17/L19/L21 and L23 -- plus L25
    // (1024ch, in_cpad 1024) by 0.23ms. Gating on in_cpad < 512 keeps the
    // win where the stride is small and takes the single-beat path back
    // where over-fetching costs more than it saves.
    //
    // 2026-08-10: the strided feed streams now, so the hint moves to the
    // states that issue those beats. The gate is unchanged -- in_tiles == 1
    // (consecutive) satisfies in_tiles < 16 too, so those layers keep the
    // hint they had.
    always_comb begin
        case (state)
            D_FEED_STR, D_FEED_FILL, D_FEED_DRAIN:
                     req_seq_hint = (in_tiles < 32'd16);
            default: req_seq_hint = 1'b1;
        endcase
    end

    // ------------------------------------------------------------------
    // im2col expansion pre-pass (round 4)
    //
    // The CPU used to build the 27-channel im2col tensor itself and push
    // all 401KB over the h2f_lw CSR trickle. That upload measured ~43ms
    // (425ns per 32-bit word, and the cost is the bridge round trip, not
    // the store -- a barrier-free store only got it from 605 to 425ns), so
    // it alone exceeded the whole latency target. LPDDR4B has no HPS-side
    // data mapping, so the only way down is to send fewer bytes.
    //
    // Now the CPU sends the plain 112x112 image as 4 bytes/pixel (BGR +
    // one pad byte, 50KB -> ~5ms) and this pre-pass expands it in place
    // into the layout L00 expects. 4 bytes rather than 3 purely so a pixel
    // never straddles a 32B beat: it costs 12.5KB of upload and removes
    // all byte-shifting logic.
    //
    // Enabled by bit 0 of cfg_bufin, which is otherwise always 0 (buffers
    // are 32B-aligned). Using a spare address bit rather than a new
    // control register keeps this a pure-RTL change -- a new CSR would
    // mean regenerating the Qsys system, which this project treats as the
    // risky operation (see qsys-generation-pitfalls). Callers that already
    // upload pre-expanded tensors pass an aligned address and are
    // unaffected.
    //
    // Channel order must match CNNQuantizeInput exactly:
    //   ch = ((ky+1)*3 + (kx+1))*3 + c,  ky,kx in -1..1, c = 0..2 (BGR)
    // with zeros outside the image.
    // ------------------------------------------------------------------
    // Source geometry is a runtime property now, not SFace's 112x112.
    // XP_MAX_W only sizes the row caches; everything else comes from the
    // blob header (source width/height) and layer 0's descriptor (the
    // output grid, hence the stride).
    localparam int XP_MAX_W = 640;
    // Far enough past the expanded tensor that the source image cannot land
    // inside it: YuNet's expansion is 1.97MB at 640x384, where the old
    // 512KB offset put the source in the middle of its own output.
    localparam logic [31:0] XP_SRC_OFF = 32'h0020_0000;

    logic [10:0] xp_src_w, xp_src_h;   // input image, from the blob header
    logic [10:0] xp_out_w, xp_out_h;   // expansion grid, from descriptor 0
    logic        xp_stride2;           // 1 when the first conv strides by 2
    logic        xp_done;              // expansion already ran this start
    logic [12:0] xp_rowbeats;          // src_w*4/32 = src_w>>3
    logic [31:0] xp_row_bytes;         // src_w*4
    logic [10:0] xp_sx;                // source column = xp_x << stride
    logic [10:0] xp_sy;                // source row    = xp_y << stride
    logic [31:0] xp_dst_off;           // running output offset, no multiply
    // Address of the CURRENT output row's centre source row, advanced by
    // stride*row_bytes once per output row. The three cached rows are then
    // this minus, plus or exactly one row_bytes -- a 3-way mux.
    //
    // This replaces xp_row_idx * xp_row_bytes, which was a runtime product
    // feeding rd_addr in the same cycle and cost -3.194ns on clk_cnn with
    // 266 failing endpoints. The multiply was harmless while the width was
    // a compile-time constant; making the geometry runtime made it real.
    logic [31:0] xp_row0_addr;

    logic [31:0] xp_dst_base, xp_src_base;
    logic [10:0] xp_y, xp_x;
    logic [1:0]  xp_slot;        // which of the 3 cached rows is loading
    logic [6:0]  xp_beat;
    logic [2:0]  xp_unp;
    logic [255:0] xp_beat_data;
    // Row beats arrive by stream now. X_LOAD_RD used to issue ONE read per
    // beat and wait for it: 46,080 round trips per expansion (3 source rows
    // x 80 beats x 192 output rows), 8.8ms of pure memory latency on the
    // board and only 4% of the run against a 1-cycle memory model. The
    // unpack is 8 cycles per beat and cannot accept a beat every cycle, so
    // -- exactly like the DW feed -- a buffer sits between the stream and it.
    localparam int XpChunk = 32;
    logic [255:0] xpbuf [XpChunk];
    // 6 bits, not 32: these only ever address XpChunk=32 entries, and a
    // 32-bit counter whose "+1 >= n" compare resolves in the same cycle put
    // the carry chain dwb_i[1]->dwb_i[4] on clk_cnn's critical path (setup
    // slack 0.037ns, Fmax 198.33 -> 181.23MHz against a 180MHz PLL). Same
    // defect class as the four in cnn-engine wide-arithmetic notes.
    logic [5:0]   xpb_i;         // plain register index, never an expression
    logic [5:0]   xpb_n;         // beats in this chunk
    logic [31:0] rowpix0 [XP_MAX_W];
    logic [31:0] rowpix1 [XP_MAX_W];
    logic [31:0] rowpix2 [XP_MAX_W];
    logic        xp_rowok [3];   // row in bounds (else the whole row reads 0)
    logic [23:0] xp_p [3][2];    // captured kx=-1 and kx=0 pixels per row

    // three separate arrays, not one [3][112]: each needs its own read
    // port during the sweep, and separate arrays is what makes Quartus
    // infer three independent M20Ks rather than one array it cannot
    // multi-port (registers would cost ~10k FFs, which do not fit at 94%).
    // Read the SOURCE column, which is the output column times the stride.
    // xp_sx is kept incrementally rather than multiplied here: a runtime
    // product on a per-cycle path is the shape that has cost this engine
    // three separate timing failures.
    logic [9:0]  xp_rd_idx;
    logic [31:0] xp_q0, xp_q1, xp_q2;
    always_comb begin
        unique case (state)
            X_SWEEP_A: xp_rd_idx = 10'(xp_sx) - 10'd1;
            X_SWEEP_B: xp_rd_idx = 10'(xp_sx);
            default:   xp_rd_idx = 10'(xp_sx) + 10'd1;
        endcase
    end
    always_ff @(posedge clk) begin
        xp_q0 <= rowpix0[xp_rd_idx];
        xp_q1 <= rowpix1[xp_rd_idx];
        xp_q2 <= rowpix2[xp_rd_idx];
    end

    // row index currently being loaded, and whether it is inside the image
    wire signed [12:0] xp_row_idx = 13'(xp_sy) - 13'sd1 + 13'({11'd0, xp_slot});
    wire               xp_row_inb = (xp_row_idx >= 13'sd0) &&
                                    (xp_row_idx < 13'(xp_src_h));

    // row-cache write port. Kept in its own block so Quartus infers three
    // simple dual-port M20Ks (one write, one read each); folding these
    // writes into the big FSM case tends to push them into registers,
    // which at ~10k FFs would not fit.
    wire        xp_wr_en   = (state == X_LOAD_UNP);
    // Still a concatenation, only wider: the write address must stay in this
    // form or Quartus stops inferring M20Ks and drops the arrays into
    // registers, which do not fit.
    wire [9:0]  xp_wr_idx  = {xp_beat[6:0], xp_unp};      // beat*8 + unp
    wire [31:0] xp_wr_data = xp_beat_data[{26'd0, xp_unp} * 32 +: 32];
    always_ff @(posedge clk) begin
        if (xp_wr_en && xp_slot == 2'd0) rowpix0[xp_wr_idx] <= xp_wr_data;
        if (xp_wr_en && xp_slot == 2'd1) rowpix1[xp_wr_idx] <= xp_wr_data;
        if (xp_wr_en && xp_slot == 2'd2) rowpix2[xp_wr_idx] <= xp_wr_data;
    end

    // assembled 32B word for the pixel emitted in X_SWEEP_D. kx=-1 and
    // kx=0 were captured in B and C; kx=+1 is the registered read landing
    // in D itself.
    wire [23:0] xp_qb [3];
    assign xp_qb[0] = xp_q0[23:0];
    assign xp_qb[1] = xp_q1[23:0];
    assign xp_qb[2] = xp_q2[23:0];

    logic [255:0] xp_word;
    always_comb begin
        xp_word = '0;
        for (int ky = 0; ky < 3; ky++) begin
            for (int kx = 0; kx < 3; kx++) begin
                if (xp_rowok[ky]) begin
                    if (kx == 0)
                        xp_word[(ky*3 + kx)*24 +: 24] = xp_p[ky][0];
                    else if (kx == 1)
                        xp_word[(ky*3 + kx)*24 +: 24] = xp_p[ky][1];
                    else if (11'(xp_sx) + 11'd1 < xp_src_w)
                        xp_word[(ky*3 + kx)*24 +: 24] = xp_qb[ky];
                end
            end
        end
    end

    logic [31:0] cnt;            // generic loop counter
    logic [31:0] dv_ihw, dv_npx, dv_icp, dv_np;  // S_DERIVE staged products
    logic [31:0] dv_icp_lo;       // S_DERIVE1B partial product (see below)
    logic [31:0] dv_icp_hi;       // S_DERIVE1C partial product, pre-shifted
    // incremental PW read addressing (avoids per-block/pixel address mults
    // on the timing-critical rd_addr path)
    logic [31:0] in_cpad8;       // block stride in bytes = in_cpad << 3
    logic [31:0] blk_src_base;   // byte addr of current pixel block's row 0
    logic [31:0] pix_src_base;   // byte addr of current pixel's tile 0
    // pixel counts (not byte addresses) -- narrowed from 32 to 24 bits
    // (comfortably covers any realistic image/feature-map size, up to
    // 16M pixels) since feed_pix+1>=dw_npix's comparison, gating
    // feed_addr's own update in the same cycle, was a real (if small,
    // -0.296ns) violator at full 32-bit width once the DSP-cascade
    // pathology was eliminated (DSP_BLOCK_BALANCING_IMPLEMENTATION LE).
    logic [23:0] dw_npix;        // d_in_h*d_in_w (dw feed pixel count)
    logic [31:0] feed_addr;      // byte addr of current dw feed pixel
    // Buffered DW feed. D_FEED_RD issues one read per pixel and waits for it,
    // measured at 23-28 cycles per read across every DW layer -- the memory
    // round trip, not the work. The core's a_ready is NOT held high (it drops
    // between rows), so the stream engine cannot write into it directly: the
    // sink has to accept every beat unconditionally. Hence a buffer, filled by
    // one stream and drained at the core's own pace.
    //
    // Only for in_tiles == 1, where feed_addr advances by in_cpad = 32 and the
    // pixels are therefore consecutive. That is 16.66ms of DW's 26.08ms (64%),
    // in 16 of its 26 layers. The strided in_tiles > 1 case keeps D_FEED_RD.
    localparam int DwChunk = 32;
    logic [255:0] dwbuf [DwChunk];
    logic [5:0]   dwb_i;         // plain register index -- 6 bits, see xpb_i
    logic [5:0]   dwb_n;         // words in this chunk
    // narrowed for the same reason as feed_pix/dw_npix above -- block
    // count, not a byte address, comfortably bounded well under 24 bits
    logic [23:0] blk, n_blocks;
    // The whole pixel block's activations in ONE stream.
    //
    // P_ACT_STR used to issue in_tiles words per pixel and come back for the
    // next -- np separate streams per block, each paying a full memory round
    // trip and an of_empty wait. At in_tiles=1 that is a stream of ONE word,
    // which pipelines nothing at all. Measured consequence: PW ran at 27.4
    // MAC/cycle against the array's 256, i.e. 10.7%, and the array was idle
    // waiting to be fed rather than short of multipliers.
    //
    // Consecutive pixels are in_cpad = in_tiles*32 bytes apart, so a block's
    // np*in_tiles words are contiguous in memory AND land at consecutive
    // act_mem addresses -- the write address collapses to a plain counter.
    logic [31:0] act_i;              // word index within the block's stream
    logic [31:0] act_words;          // np * in_tiles
    logic [31:0] woff, wbytes;
    logic [23:0] feed_pix;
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
            rd_stream_start <= 1'b0;
            rd_stream_stride <= 11'd1;
            xp_push <= 1'b0;
            layer <= '0;
            dw_tile_tog <= 1'b0;
        end else begin
            done <= 1'b0;
            pw_start <= 1'b0;
            dw_start <= 1'b0;
            pw_act_we <= 1'b0;
            pw_par_we <= 1'b0;
            dw_par_we <= 1'b0;
            collect_reset <= 1'b0;
            rd_stream_start <= 1'b0;
            // consecutive unless the launching state says otherwise, so
            // every caller that predates the stride keeps its behaviour
            rd_stream_stride <= 11'd1;
            xp_push <= 1'b0;      // 1-cycle push pulse into the output FIFO
            // stream-fed w ports are 1-cycle pulses now (the *_STR states
            // only launch a stream when the sink is guaranteed ready for
            // every beat, so no held-until-ready handshake is needed) --
            // dw_a_valid keeps its held handshake (feed path unchanged)
            pw_w_valid <= 1'b0;
            dw_w_valid <= 1'b0;

            unique case (state)
                S_IDLE: begin
                    if (start) begin
                        busy <= 1'b1;
                        layer <= '0;
                        collect_reset <= 1'b1;
                        // Header first, always. The expansion needs the
                        // source geometry (header) and the output grid
                        // (descriptor 0) to know its stride, and neither is
                        // available before they are read -- which is why the
                        // pre-pass used to be locked to SFace's 112x112.
                        xp_done <= 1'b0;
                        rd_req <= 1'b1;
                        rd_addr <= cfg_blob_base;
                        state <= S_HDR;
                    end
                end

                // ---------------- im2col expansion ----------------
                // Reload all three source rows for every output row rather
                // than rotating slots. It costs 3x the row reads (~0.5ms
                // total, hidden behind the write drain) and removes the
                // slot-rotation and boundary bookkeeping entirely.
                X_LOAD_RD: begin
                    if (!xp_row_inb) begin
                        xp_rowok[xp_slot] <= 1'b0;
                        xp_beat <= '0;
                        if (xp_slot == 2'd2) begin
                            xp_slot <= '0;
                            xp_x    <= '0;
                            state   <= X_SWEEP_A;
                        end else begin
                            xp_slot <= xp_slot + 2'd1;
                        end
                    end else if (of_empty && !str_active && !rd_stream_start
                                 && !rd_req && !rd_inflight) begin
                        automatic logic [31:0] n =
                            (32'(xp_beat) + XpChunk <= 32'(xp_rowbeats))
                                ? 32'(XpChunk) : (32'(xp_rowbeats) - 32'(xp_beat));
                        xp_rowok[xp_slot] <= 1'b1;
                        rd_stream_start <= 1'b1;
                        rd_stream_addr  <= (xp_slot == 2'd0 ? xp_row0_addr - xp_row_bytes :
                                            xp_slot == 2'd1 ? xp_row0_addr :
                                                              xp_row0_addr + xp_row_bytes)
                                           + {20'd0, xp_beat, 5'd0};
                        rd_stream_len   <= 12'(n);
                        xpb_n <= 6'(n);
                        xpb_i <= '0;
                        state <= X_LOAD_FILL;
                    end
                end
                X_LOAD_FILL: begin
                    if (rd_done) begin
                        xpbuf[xpb_i[4:0]] <= rd_data;
                        if (xpb_i + 6'd1 >= 6'(xpb_n)) begin
                            xpb_i <= '0;
                            state <= X_LOAD_UNP0;
                        end else begin
                            xpb_i <= xpb_i + 6'd1;
                        end
                    end
                end
                // present one buffered beat to the unpacker. Its own cycle
                // rather than folded into the unpack's last step, because
                // that would need xpbuf[xpb_i + 1] -- an array index as an
                // expression, which is what cost 2,095 ALMs and 15 MHz the
                // last time it appeared in this file.
                X_LOAD_UNP0: begin
                    xp_beat_data <= xpbuf[xpb_i[4:0]];
                    xp_unp       <= '0;
                    state        <= X_LOAD_UNP;
                end
                // one beat = 8 pixels; the row arrays are single-write-port
                // so they go in one per cycle
                X_LOAD_UNP: begin
                    xp_unp <= xp_unp + 3'd1;
                    if (xp_unp == 3'd7) begin
                        if (13'(xp_beat) == xp_rowbeats - 13'd1) begin
                            xp_beat <= '0;
                            if (xp_slot == 2'd2) begin
                                xp_slot <= '0;
                                xp_x    <= '0;
                                state   <= X_SWEEP_A;
                            end else begin
                                xp_slot <= xp_slot + 2'd1;
                                state   <= X_LOAD_RD;
                            end
                        end else begin
                            xp_beat <= xp_beat + 7'd1;
                            // next beat from the buffer if this chunk still
                            // holds one, otherwise fetch the next chunk
                            if (xpb_i + 6'd1 >= 6'(xpb_n)) begin
                                state <= X_LOAD_RD;
                            end else begin
                                xpb_i <= xpb_i + 6'd1;
                                state <= X_LOAD_UNP0;
                            end
                        end
                    end
                end
                // A/B/C/D walk the three cached rows at x-1, x, x+1. The
                // arrays are registered reads, so each index needs its own
                // cycle; the write drain is slower than this anyway.
                X_SWEEP_A: state <= X_SWEEP_B;
                X_SWEEP_B: begin
                    xp_p[0][0] <= (xp_sx == 11'd0) ? 24'd0 : xp_q0[23:0];
                    xp_p[1][0] <= (xp_sx == 11'd0) ? 24'd0 : xp_q1[23:0];
                    xp_p[2][0] <= (xp_sx == 11'd0) ? 24'd0 : xp_q2[23:0];
                    state <= X_SWEEP_C;
                end
                X_SWEEP_C: begin
                    xp_p[0][1] <= xp_q0[23:0];
                    xp_p[1][1] <= xp_q1[23:0];
                    xp_p[2][1] <= xp_q2[23:0];
                    state <= X_SWEEP_D;
                end
                X_SWEEP_D: begin
                    if (of_room) begin
                        xp_push      <= 1'b1;
                        xp_push_data <= xp_word;
                        // Running offset instead of (y*out_w + x)*32: the
                        // output is contiguous, so one add replaces a
                        // per-pixel product against a runtime width.
                        xp_push_addr <= xp_dst_base + xp_dst_off;
                        xp_dst_off   <= xp_dst_off + 32'd32;
                        if (11'(xp_x) + 11'd1 == xp_out_w) begin
                            xp_x  <= '0;
                            xp_sx <= '0;
                            if (11'(xp_y) + 11'd1 == xp_out_h) state <= X_DRAIN;
                            else begin
                                xp_y    <= xp_y + 11'd1;
                                xp_sy   <= xp_stride2 ? xp_sy + 11'd2 : xp_sy + 11'd1;
                                xp_row0_addr <= xp_stride2
                                              ? xp_row0_addr + {xp_row_bytes[30:0], 1'b0}
                                              : xp_row0_addr + xp_row_bytes;
                                xp_slot <= '0;
                                xp_beat <= '0;
                                state   <= X_LOAD_RD;
                            end
                        end else begin
                            xp_x  <= xp_x + 11'd1;
                            xp_sx <= xp_stride2 ? xp_sx + 11'd2 : xp_sx + 11'd1;
                            state <= X_SWEEP_A;
                        end
                    end
                end
                // L00 reads bufin, so every expanded write must have landed
                // (B responses included) before the blob starts
                X_DRAIN: begin
                    // !xp_push matters and is not redundant with of_empty.
                    // xp_push is a one-cycle pulse and of_wr only increments on
                    // the NEXT edge, so on the sweep's final pixel the FSM
                    // arrives here in the same cycle the last push is still in
                    // flight -- of_empty reads true, the drain declares itself
                    // finished, and that word never reaches memory. Measured
                    // against yunet_compile.py's reference: exactly 27 bytes
                    // wrong, the 9 taps x 3 channels of the very last output
                    // pixel, every other byte of 1,966,080 correct.
                    if (of_empty && !xp_push && !req_valid && mem_wr_idle) begin
                        xp_done <= 1'b1;
                        rd_req  <= 1'b1;
                        rd_addr <= cfg_blob_base;
                        state   <= S_HDR;
                    end
                end
                S_HDR: begin
                    if (rd_done) begin
                        n_layers <= rd_data[64 +: 32];
                        // header fields 4/5/6: in_c at 0x10, in_h at 0x14,
                        // in_w at 0x18 -- all inside this one 32B read.
                        xp_src_h     <= 11'(rd_data[160 +: 32]);
                        xp_src_w     <= 11'(rd_data[192 +: 32]);
                        xp_rowbeats  <= 13'(rd_data[192 +: 32] >> 3);   // w*4/32
                        xp_row_bytes <= rd_data[192 +: 32] << 2;
                        rd_addr <= cfg_blob_base + 32'd64;
                        state <= S_DESC_LO;
                    end
                end
                S_DESC_LO: begin
                    // rd_addr preset by S_HDR / S_NEXT
                    rd_req <= 1'b1;
                    if (rd_done) begin
                        d_kind   <= rd_data[0 +: 3];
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
                        // format v2 fields 13/14/15: byte offsets inside the
                        // selected buffer. v1 blobs carry 0 here, so this is
                        // backward compatible by construction.
                        d_src_off  <= rd_data[160 +: 32];
                        d_dst_off  <= rd_data[192 +: 32];
                        d_src2_off <= rd_data[224 +: 32];
                        rd_req <= 1'b0;
                        // Descriptor 0 of a lowered dense 3x3 carries the
                        // OUTPUT grid in d_in_h/d_in_w, so the stride is the
                        // ratio against the header's source height. Only 1
                        // and 2 exist in practice; anything else would be a
                        // network this pre-pass was never built for, so it
                        // runs unexpanded rather than guessing.
                        if (cfg_bufin[0] && !xp_done && layer == '0 &&
                            (11'(d_in_h) == xp_src_h ||
                             11'(d_in_h) == (xp_src_h >> 1))) begin
                            xp_out_h    <= 11'(d_in_h);
                            xp_out_w    <= 11'(d_in_w);
                            xp_stride2  <= (11'(d_in_h) != xp_src_h);
                            xp_dst_base <= cfg_bufin & ~32'd31;
                            xp_src_base  <= (cfg_bufin & ~32'd31) + XP_SRC_OFF;
                            xp_row0_addr <= (cfg_bufin & ~32'd31) + XP_SRC_OFF;
                            xp_dst_off   <= '0;
                            xp_y <= '0; xp_x <= '0;
                            xp_sy <= '0; xp_sx <= '0;
                            xp_slot <= '0; xp_beat <= '0; xp_unp <= '0;
                            state <= X_LOAD_RD;
                        end else begin
                            state <= S_DERIVE;
                        end
                    end
                end
                // per-layer derived values -- split across 5 cycles so the
                // chained multiplies (FC: d_in_c*d_in_h*d_in_w; conv:
                // d_out_h*d_out_w) don't form one ~6.6ns path. This runs once
                // per layer (28x/inference), so the extra cycles are free.
                S_DERIVE: begin        // stage 1: first-level products
                    dv_ihw <= d_in_h * d_in_w;      // FC inner (x d_in_c next)
                    dv_npx <= d_out_h * d_out_w;     // conv pixel count
                    state  <= S_DERIVE1B;
                end
                S_DERIVE1B: begin      // stage 1b: FC icp low partial product
                    // d_in_c/dv_ihw are declared 32-bit (raw blob descriptor
                    // fields) but any realistic layer's channel/pixel counts
                    // fit comfortably in 20 bits (up to ~1M). A single-cycle
                    // 20x20 multiply was still too slow at 250MHz -- both in
                    // fabric logic (DSP_BLOCK_BALANCING_IMPLEMENTATION LE,
                    // ~6.1ns) and as a bare unregistered DSP multiply
                    // (~3.7ns intrinsic DSP delay alone leaves no margin in
                    // a 4ns period). Split d_in_c[19:0] into hi[9:0]/lo[9:0]
                    // 10-bit halves and compute the two 10x20 partial
                    // products a cycle apart instead (dv_icp = lo*dv_ihw +
                    // (hi*dv_ihw << 10), standard base-1024 split -- exact,
                    // not an approximation).
                    if (d_kind == 3'd2)
                        dv_icp_lo <= 32'(d_in_c[9:0] * dv_ihw[19:0]);
                    state <= S_DERIVE1C;
                end
                S_DERIVE1C: begin      // stage 1c: FC icp high partial product
                    // Doing the hi multiply AND the final shift+add in the
                    // same cycle (S_DERIVE2's first version) was still
                    // ~5.4ns -- the multiply's own DSP delay (~3.5ns) plus
                    // the shift/add on top. Give the multiply its own cycle,
                    // pre-shifted, so S_DERIVE2 only has a plain add left.
                    if (d_kind == 3'd2)
                        dv_icp_hi <= 32'(40'(d_in_c[19:10]) * 40'(dv_ihw[19:0]) << 10);
                    state <= S_DERIVE2;
                end
                S_DERIVE2: begin       // stage 2: finish icp/npx
                    if (d_kind == 3'd2) begin
                        dv_icp <= dv_icp_lo + dv_icp_hi;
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
                    // New layer: whatever the cache holds belongs to the old
                    // one. Cleared HERE, per layer, not in P_GO which runs per
                    // pixel block -- that would refill it 1,920 times and
                    // defeat the whole point.
                    wcache_ok  <= 1'b0;
                    n_pix_total <= dv_np;
                    // Pixel block = PixBlock (see the parameter's comment).
                    // 32 was blocked until acc[] left flip-flops: the
                    // register array plus its per-lane 32:1 read muxes hit
                    // the fitter's LAB hard-stop (5398 vs 4680). As MLAB
                    // memory the depth is free -- 32 deep x 32 wide is still
                    // 2 MLABs per lane, the same as 16 deep.
                    n_blocks <= 24'((dv_np + PixBlock - 1) >> PixShift);
                    cur_src_base <= buf_base(d_src) + d_src_off;
                    cur_dst_base <= buf_base(d_dst) + d_dst_off;
                    in_cpad8 <= dv_icp << PixShift;       // block byte stride
                    blk_src_base <= buf_base(d_src) + d_src_off; // first block at row 0
                    cnt <= '0;
                    par_odd <= 1'b0;
                    if (d_kind == 3'd3) begin
                        // maxpool 2x2/2: no weights, no params, no core
                        mp_oy <= '0; mp_ox <= '0; mp_ct <= '0;
                        mp_step <= 2'd0;
                        mp_addr_r <= buf_base(d_dst) + d_dst_off;
                        mp_tile32     <= dv_icp;
                        mp_src_row    <= buf_base(d_src) + d_src_off;
                        mp_src_col    <= '0;
                        mp_src_base_r <= buf_base(d_src) + d_src_off;
                        state <= M_SETUP;
                    end else if (d_kind == 3'd4) begin
                        rs_iy <= '0; rs_ix <= '0; rs_ct <= '0;
                        rs_quad <= 2'd0;
                        // in_tiles<<5 == dv_icp: the padded channel count is
                        // already a multiple of 32, and in_tiles is only
                        // being assigned this cycle so it is not readable yet.
                        rs_tile32    <= dv_icp;
                        // Loop bounds, narrowed once here so the hot loop can
                        // compare at RS_W. Every layer has at least one of
                        // each, so the -1 cannot underflow.
                        rs_ix_last <= RS_W'(d_in_w   - 32'd1);
                        rs_iy_last <= RS_W'(d_in_h   - 32'd1);
                        rs_ct_last <= RS_W'((dv_icp >> 5) - 32'd1);
                        // synthesis translate_off
                        // A descriptor past RS_W would wrap the counters and
                        // spin forever rather than produce wrong numbers --
                        // a hung frame, which on the board only shows up as
                        // the driver's 300ms timeout and a fabric reset. Both
                        // benches must fail loudly instead.
                        if (d_in_w > (1 << RS_W) || d_in_h > (1 << RS_W)
                            || (dv_icp >> 5) > (1 << RS_W))
                            $fatal(1, "resize: wymiar przekracza RS_W=%0d (in_w=%0d in_h=%0d tiles=%0d)",
                                   RS_W, d_in_w, d_in_h, dv_icp >> 5);
                        // synthesis translate_on
                        rs_rd_addr_r <= buf_base(d_src) + d_src_off;
                        rs_row_base  <= buf_base(d_dst) + d_dst_off;
                        rs_col_off   <= '0;
                        rs_pix_base  <= buf_base(d_dst) + d_dst_off;
                        state <= R_SETUP;
                    end else if (d_kind == 3'd5) begin
                        ad_idx <= '0;
                        state <= A_SETUP;
                    end else if (d_kind == 3'd1) begin
                        dw_in_w <= 10'(d_in_w);
                        dw_in_h <= 10'(d_in_h);
                        dw_stride2 <= (d_stride == 32'd2);
                        dw_npix <= 24'(dv_ihw);   // d_in_h*d_in_w, precomputed
                        cur_tile <= '0;
                        dw_tile_tog <= ~dw_tile_tog;
                        state <= D_TILE;
                    end else begin
                        pw_in_tiles  <= 12'(dv_icp / 32);
                        pw_out_tiles <= 7'((d_out_c + 15) / 16);
                        pw_raw <= (d_kind == 3'd2);
                        rd_addr <= cfg_blob_base + d_paddr;
                        rd_req <= 1'b1;
                        state <= P_PAR_RD;
                    end
                end

                // ---------------- maxpool 2x2 / stride 2 ----------------
                // Four reads per output word (the 2x2 window), one push.
                // mp_step selects the corner: 0=(2y,2x) 1=(2y,2x+1)
                // 2=(2y+1,2x) 3=(2y+1,2x+1). Addresses are NHWC word
                // indices: ((row*in_w + col)*in_tiles + ct).
                M_SETUP: begin
                    mp_row_stride <= 32'(d_in_w[15:0] * dv_icp[15:0]);
                    mp_row <= 1'b0;
                    // Pixels per chunk = MpAccs / in_tiles, by priority encode
                    // rather than a divide: in_tiles is small and a runtime
                    // division on this path would be a new critical path for
                    // no benefit. in_tiles > 8 falls back to one pixel, i.e.
                    // exactly the unchunked behaviour.
                    mp_px <= (in_tiles <= 32'd1) ? 32'd16 :
                             (in_tiles <= 32'd2) ? 32'd8  :
                             (in_tiles <= 32'd4) ? 32'd4  :
                             (in_tiles <= 32'd8) ? 32'd2  : 32'd1;
                    state <= M_STR;
                end

                // One stream per input row of the 2x2 window: 2*in_tiles
                // consecutive words, issued back to back instead of one
                // blocking round trip each.
                M_STR: begin
                    if (of_empty && !str_active && !rd_stream_start) begin
                        // Short final chunk when the row does not divide.
                        automatic logic [31:0] px =
                            (mp_ox + mp_px <= d_out_w) ? mp_px : (d_out_w - mp_ox);
                        rd_stream_start <= 1'b1;
                        rd_stream_addr  <= mp_src_base_r
                                           + (mp_row ? mp_row_stride : 32'd0);
                        // Narrow on purpose: px <= 16 and in_tiles <= 8, so this
                        // is a 5x4 multiply, not the 32x32 the operands' declared
                        // widths would infer. A wide multiply here would be a new
                        // critical path for numbers that never exceed 128.
                        // 7 bits, not 4. Measured maxima across both blobs:
                        // in_tiles reaches 1568 (SFace's FC) and oc_tiles 64,
                        // so every slice here is sized from the data, not from
                        // an assumption about how big a tile count "should"
                        // get. Maxpool is YuNet-only and sits at in_tiles=2,
                        // so 7 bits is 60x its worst case and still narrow
                        // enough to keep the multiply cheap.
                        rd_stream_len   <= 12'((px[4:0] * in_tiles[6:0]) << 1);
                        mp_words        <= 12'((px[4:0] * in_tiles[6:0]) << 1);
                        mp_chunk <= px;
                        // Source advance for the WHOLE chunk, not one pixel: the
                        // push loop walks mp_ox across the chunk without touching
                        // the source, so the base has to jump the full width when
                        // the chunk ends. Narrow multiply again (px <= 16,
                        // tile32 <= 256).
                        mp_cstride <= 32'((px[4:0] * mp_tile32[8:0]) << 1);
                        mp_i <= '0;
                        mp_t <= '0;
                        mp_c <= 1'b0;
                        mp_base <= '0;
                        mp_idx  <= '0;
                        state <= M_ACC;
                    end
                end

                // Responses arrive in issue order, so word i belongs to tile
                // i mod in_tiles: the stream walks (col0,t0..tN-1) then
                // (col1,t0..tN-1). The first in_tiles words of the FIRST row
                // initialise their accumulator; everything after maxes into it.
                // Responses arrive in issue order, so the stream walks
                // (pixel 0, col 0, tiles), (pixel 0, col 1, tiles),
                // (pixel 1, col 0, tiles)... The accumulator index is
                // mp_base + mp_t, with mp_base carried by addition rather than
                // a multiply. The first column of the FIRST row initialises;
                // everything after maxes in.
                M_ACC: begin
                    if (rd_done) begin
                        if (!mp_row && !mp_c)
                            mp_accs[mp_idx[3:0]] <= rd_data;
                        else
                            mp_accs[mp_idx[3:0]] <=
                                max_i8x32(mp_accs[mp_idx[3:0]], rd_data);

                        if (mp_t + 32'd1 < in_tiles) begin
                            mp_t   <= mp_t + 32'd1;
                            mp_idx <= mp_idx + 32'd1;
                        end else begin
                            mp_t <= '0;
                            mp_c <= ~mp_c;
                            if (!mp_c) begin
                                // second column of the same pixel: same tiles
                                mp_idx <= mp_base;
                            end else begin
                                mp_base <= mp_base + in_tiles;
                                mp_idx  <= mp_base + in_tiles;
                            end
                        end

                        if (mp_i + 12'd1 == mp_words) begin
                            if (!mp_row) begin
                                mp_row <= 1'b1;
                                state  <= M_STR;
                            end else begin
                                mp_row   <= 1'b0;
                                mp_ct    <= '0;
                                mp_wr    <= '0;
                                mp_pdone <= '0;
                                state    <= M_PUSH;
                            end
                        end else begin
                            mp_i <= mp_i + 12'd1;
                        end
                    end
                end
                M_PUSH: begin
                    if (of_room) begin
                        mp_addr_r <= mp_addr_r + 32'd32;
                        // The source no longer advances per tile: one stream
                        // already covered every tile of both input columns, so
                        // this loop only drains the accumulators. The ox step
                        // is therefore the whole window width, 2*tile32, where
                        // the per-tile version reached the same place as
                        // (in_tiles-1)*32 + tile32 + 32.
                        // Push order is (pixel 0, tiles), (pixel 1, tiles)...
                        // which is exactly the accumulator layout, so the read
                        // index is a plain counter -- no multiply, no modulo.
                        mp_wr <= mp_wr + 32'd1;
                        if (mp_ct + 32'd1 < in_tiles) begin
                            mp_ct <= mp_ct + 32'd1;
                            state <= M_PUSH;
                        end else begin
                            mp_ct <= '0;
                            if (mp_pdone + 32'd1 < mp_chunk) begin
                                // still inside the chunk: next pixel's tiles
                                // are already in the array
                                mp_pdone <= mp_pdone + 32'd1;
                                mp_ox    <= mp_ox + 32'd1;
                                state    <= M_PUSH;
                            end else if (mp_ox + 32'd1 < d_out_w) begin
                                mp_ox <= mp_ox + 32'd1;
                                mp_src_col    <= mp_src_col + mp_cstride;
                                mp_src_base_r <= mp_src_base_r + mp_cstride;
                                state <= M_STR;
                            end else begin
                                mp_ox <= '0;
                                if (mp_oy + 32'd1 < d_out_h) begin
                                    mp_oy <= mp_oy + 32'd1;
                                    mp_src_row    <= mp_src_row + (mp_row_stride << 1);
                                    mp_src_col    <= '0;
                                    mp_src_base_r <= mp_src_row + (mp_row_stride << 1);
                                    state <= M_STR;
                                end else begin
                                    // S_NEXT already waits for the collect
                                    // pipeline, the FIFO and posted writes
                                    // before switching layers -- exactly the
                                    // gate this needs, so no M_DONE state.
                                    state <= S_NEXT;
                                end
                            end
                        end
                    end
                end

                // One registered 16x16 multiply, once per layer, for the
                // output row stride. Its own state so it never lands on the
                // push path: at 180MHz a bare DSP multiply (~3.7ns) fits in
                // the 5.555ns period with margin, but only end-to-end
                // registered.
                R_SETUP: begin
                    rs_row_stride <= 32'(d_out_w[15:0] * dv_icp[15:0]);
                    state <= R_RD;
                end

                // ---------------- resize nearest 2x ----------------
                R_RD: begin
                    if (!rd_req) begin
                        rd_req  <= 1'b1;
                        rd_addr <= rs_rd_addr_r;
                    end else if (rd_done) begin
                        rd_req  <= 1'b0;
                        rs_word <= rd_data;
                        rs_quad <= 2'd0;
                        state   <= R_PUSH;
                    end
                end
                R_PUSH: begin
                    if (of_room) begin
                        if (rs_quad != 2'd3) begin
                            rs_quad <= rs_quad + 2'd1;
                        end else begin
                            // rs_col_off tracks (2*rs_ix*in_tiles + rs_ct)<<5:
                            // +32 per channel tile, and on the ix step it
                            // jumps from tile in_tiles-1 of the even column to
                            // tile 0 two columns on, i.e. by rs_tile32 + 32.
                            rs_rd_addr_r <= rs_rd_addr_r + 32'd32;
                            // Equality against the registered bound, not
                            // `+1 < d_in_w` -- see RS_W's declaration.
                            if (rs_ct != rs_ct_last) begin
                                rs_ct <= rs_ct + 1'b1;
                                rs_col_off  <= rs_col_off + 32'd32;
                                rs_pix_base <= rs_pix_base + 32'd32;
                                state <= R_RD;
                            end else begin
                                rs_ct <= '0;
                                if (rs_ix != rs_ix_last) begin
                                    rs_ix <= rs_ix + 1'b1;
                                    rs_col_off  <= rs_col_off + rs_tile32 + 32'd32;
                                    rs_pix_base <= rs_pix_base + rs_tile32 + 32'd32;
                                    state <= R_RD;
                                end else begin
                                    rs_ix <= '0;
                                    if (rs_iy != rs_iy_last) begin
                                        rs_iy <= rs_iy + 1'b1;
                                        // two output rows per input row
                                        rs_row_base <= rs_row_base + (rs_row_stride << 1);
                                        rs_col_off  <= '0;
                                        rs_pix_base <= rs_row_base + (rs_row_stride << 1);
                                        state <= R_RD;
                                    end else begin
                                        state <= S_NEXT;
                                    end
                                end
                            end
                        end
                    end
                end

                // ---------------- element-wise add ----------------
                // dv_npx is d_out_h*d_out_w from S_DERIVE; in_tiles is being
                // assigned in the dispatch cycle so dv_icp>>5 stands in for it.
                A_SETUP: begin
                    ad_total <= 32'(dv_npx[15:0] * (dv_icp[20:5]));
                    state <= A_STR0;
                end

                // ad_idx walks the whole tensor in 32B words; both operands
                // live in the same buffer select, at src_off and src2_off.
                A_STR0: begin
                    if (of_empty && !str_active && !rd_stream_start) begin
                        automatic logic [31:0] n =
                            (ad_idx + AdChunk <= ad_total) ? 32'(AdChunk)
                                                           : (ad_total - ad_idx);
                        rd_stream_start <= 1'b1;
                        rd_stream_addr  <= cur_src_base + (ad_idx << 5);
                        rd_stream_len   <= 12'(n);
                        ad_n <= n;
                        ad_i <= '0;
                        state <= A_FILL0;
                    end
                end
                A_FILL0: begin
                    if (rd_done) begin
                        ad_bufa[ad_i[3:0]] <= rd_data;
                        if (ad_i + 32'd1 == ad_n) state <= A_STR1;
                        else                      ad_i <= ad_i + 32'd1;
                    end
                end
                A_STR1: begin
                    if (of_empty && !str_active && !rd_stream_start) begin
                        rd_stream_start <= 1'b1;
                        rd_stream_addr  <= buf_base(d_src) + d_src2_off
                                           + (ad_idx << 5);
                        rd_stream_len   <= 12'(ad_n);
                        ad_i <= '0;
                        state <= A_FILL1;
                    end
                end
                A_FILL1: begin
                    if (rd_done) begin
                        ad_bufb[ad_i[3:0]] <= rd_data;
                        if (ad_i + 32'd1 == ad_n) begin
                            ad_wr <= '0;
                            ad_i  <= '0;
                            state <= A_PUSH;
                        end else begin
                            ad_i <= ad_i + 32'd1;
                        end
                    end
                end
                A_PUSH: begin
                    if (of_room) begin
                        ad_wr <= ad_wr + 32'd1;
                        if (ad_i + 32'd1 < ad_n) begin
                            ad_i   <= ad_i + 32'd1;
                            ad_idx <= ad_idx + 32'd1;
                            state  <= A_PUSH;
                        end else if (ad_idx + 32'd1 < ad_total) begin
                            ad_idx <= ad_idx + 32'd1;
                            state  <= A_STR0;
                        end else begin
                            state <= S_NEXT;
                        end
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
                        // Load a WHOLE oc tile (16 entries), not just d_out_c:
                        // the PW core drains all 16 lanes regardless, so with
                        // out_c < 16 the unloaded entries kept the previous
                        // layer's params and the padding lanes emitted small
                        // nonzero values instead of 0. SFace's out_c is always
                        // a multiple of 16, so the tile always filled itself.
                        // The compiler pads the param block to match.
                        if (cnt + 32'd1 >= (oc_tiles << 4)) begin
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
                    np <= (blk == n_blocks - 1 && (n_pix_total & (PixBlock - 1)) != 0)
                          ? (n_pix_total & (PixBlock - 1)) : PixBlock;
                    blk_base_pix <= blk << PixShift;
                    pix_src_base <= blk_src_base;         // incremental, no mult
                    state <= P_ACT_STR;
                end
                // one pixel's activation run (in_tiles consecutive beats)
                // per stream; of_empty gate lets prior drains' writes
                // finish between streams (write-priority discipline)
                P_ACT_STR: begin
                    if (of_empty && !str_active && !rd_stream_start) begin
                        // Narrow multiply on purpose: np <= PixBlock (32) and
                        // in_tiles is the channel-tile count, so this is 6x7,
                        // not the 32x32 the declared widths would infer.
                        rd_stream_start <= 1'b1;
                        rd_stream_addr  <= pix_src_base;
                        // in_tiles is 12 bits, NOT 7. The first version of
                        // this sliced it to [6:0] with a comment asserting it
                        // was "the channel-tile count" and therefore small.
                        // True for YuNet, where it never exceeds 32 -- but
                        // SFace's FC flattens 7x7x1024 into ONE pixel of 1568
                        // tiles (pw_core's own port says so: "cfg_in_tiles //
                        // in_c_pad / 32 (FC: 1568)"). 1568 & 7'h7F == 32, so
                        // the engine loaded 32 activation words instead of
                        // 1568, left 1536 act_mem entries unwritten, and the
                        // FC output came out X in simulation and garbage on
                        // the board -- face recognition matched nobody for a
                        // day. np stays 6 bits: it is bounded by PixBlock.
                        rd_stream_len   <= 12'(np[5:0] * in_tiles[11:0]);
                        act_words       <= 32'(np[5:0] * in_tiles[11:0]);
                        act_i <= '0;
                        state <= P_ACT_FEED;
                    end
                end
                P_ACT_FEED: begin
                    if (rd_done) begin
                        pw_act_we    <= 1'b1;
                        pw_act_waddr <= 11'(act_i);   // plain counter, no stride math
                        pw_act_wdata <= rd_data;
                        if (act_i + 32'd1 >= act_words) state <= P_GO;
                        else                            act_i <= act_i + 32'd1;
                    end
                end
                P_GO: begin
                    pw_n_pix <= 6'(np);
                    pw_start <= 1'b1;
                    woff <= '0;
                    wc_i <= '0;
                    // From the REGISTERED tile counts, as wbytes below already
                    // is, and narrow: oc_tiles and in_tiles are small, so this
                    // is 8x8. The first version derived these from d_out_c and
                    // dv_icp in S_DERIVE3 -- two 32x32 multiplies on values
                    // computed in the same cycle -- and cost clk_cnn 205 -> 181
                    // MHz against a 180 target. The comment on wbytes warns
                    // about exactly that chain.
                    // in_tiles[7:0] truncated SFace's FC (1568 -> 32) and
                    // made wc_len 4096 instead of 200,704. wcache_fit came
                    // out right anyway -- both values exceed 128 -- so this
                    // never bit, but it was the same wrong assumption that
                    // did break the activation stream. Sized from the data:
                    // oc_tiles <= 64 (7 b), in_tiles <= 1568 (11 b).
                    wc_len     <= 32'((oc_tiles[6:0] * in_tiles[11:0]) << 4);
                    wcache_fit <= 32'((oc_tiles[6:0] * in_tiles[11:0]) << 4)
                                  <= 32'(WCacheWords);
                    // oc_tiles*in_tiles*512 from the REGISTERED tile counts
                    // (not the dv_icp mult output) so it isn't a mult->mult chain
                    wbytes <= (oc_tiles * in_tiles) << 9;
                    state <= P_W_STR;
                end
                // one 16-beat weight tile per stream, launched only when
                // the wbuf load slot is free (pw_w_ready is a level, high
                // through the whole 16-beat fill -- every beat lands).
                // !pw_w_valid: the previous stream's LAST beat is still in
                // flight for one cycle after P_W_FEED exits; sampling
                // w_ready in that cycle reads the pre-flip slot state
                // (15/16 filled looks "free") and can launch into a
                // both-slots-full buffer, silently dropping beats -- caught
                // by the synthetic TB's drop counters, drops at exactly
                // slot-multiple counts (32/48/64).
                P_W_STR: begin
                    // Same burst rhythm as the streaming path: enter on the
                    // same guard, then push 16 beats back to back. The first
                    // version gated every beat on !pw_w_valid, which -- since
                    // pw_w_valid is a 1-cycle pulse -- fed one word every OTHER
                    // cycle and made the cache SLOWER than the memory it was
                    // meant to replace (simulated cycles 7,858,168 ->
                    // 7,926,558).
                    if (wcache_ok && pw_w_ready && !pw_w_valid) begin
                        cnt <= '0;
                        state <= P_W_REPLAY;
                    end else if (!wcache_ok && pw_w_ready && !pw_w_valid && of_empty
                                 && !str_active && !rd_stream_start) begin
                        rd_stream_start <= 1'b1;
                        rd_stream_addr  <= cfg_blob_base + d_waddr + woff;
                        rd_stream_len   <= 12'd16;
                        cnt <= '0;
                        state <= P_W_FEED;
                    end
                end
                P_W_FEED: begin
                    if (rd_done) begin
                        pw_w_data  <= rd_data;
                        pw_w_valid <= 1'b1;   // 1-cycle pulse per beat
                        cnt <= cnt + 32'd1;
                        if (wcache_fit) begin
                            wcache[wc_i[6:0]] <= rd_data;
                            wc_i <= wc_i + 32'd1;
                        end
                        if (cnt + 32'd1 >= 32'd16) begin
                            if (woff + 512 >= wbytes) begin
                                // whole block seen: it is now cached
                                if (wcache_fit) wcache_ok <= 1'b1;
                                state <= P_WAIT;
                            end else begin
                                woff <= woff + 32'd512;
                                state <= P_W_STR;
                            end
                        end
                    end
                end
                // Same beats, same 1-cycle pulses, no memory involved.
                P_W_REPLAY: begin
                    pw_w_data  <= wcache[wc_i[6:0]];
                    pw_w_valid <= 1'b1;          // 1 beat per cycle, as the stream does
                    cnt <= cnt + 32'd1;
                    if (wc_i + 32'd1 >= wc_len) begin
                        state <= P_WAIT;
                    end else begin
                        wc_i <= wc_i + 32'd1;
                        if (cnt + 32'd1 >= 32'd16) state <= P_W_STR;  // next burst
                    end
                end
                P_WAIT: begin
                    if (pw_done) begin
                        if (blk + 24'd1 >= n_blocks) begin
                            state <= S_NEXT;
                        end else begin
                            blk <= blk + 24'd1;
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
                    state <= D_W_STR;
                end
                // DW weight tile: one 16-beat stream; dw_w_ready is a
                // level, high through the whole S_WEIGHTS fill -- wait for
                // it (dw_start pulsed one cycle ago, the core needs a
                // cycle to enter S_WEIGHTS) then every beat lands
                // !dw_w_valid: same in-flight-final-beat race as P_W_STR
                D_W_STR: begin
                    if (dw_w_ready && !dw_w_valid && of_empty && !str_active && !rd_stream_start) begin
                        rd_stream_start <= 1'b1;
                        rd_stream_addr  <= cfg_blob_base + d_waddr + cur_tile * 32 * 16;
                        rd_stream_len   <= 12'd16;
                        cnt <= '0;
                        state <= D_W_FEED;
                    end
                end
                D_W_FEED: begin
                    if (rd_done) begin
                        dw_w_data  <= rd_data;
                        dw_w_valid <= 1'b1;   // 1-cycle pulse per beat
                        cnt <= cnt + 32'd1;
                        if (cnt + 32'd1 >= 32'd16) begin
                            feed_pix <= '0;
                            feed_addr <= cur_src_base + cur_tile * 32; // cur_tile<<5
                            rd_addr <= cur_src_base + cur_tile * 32;
                            // Every DW layer streams now. The strided case
                            // used to fall back to one read per pixel, which
                            // measured 4% of the run against a 1-cycle
                            // memory model and 11.7ms on the board -- 60,943
                            // full round trips laid end to end. The stream
                            // engine carries the stride itself, so there is
                            // no over-fetch and no second code path.
                            state <= D_FEED_STR;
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
                        if (feed_pix + 24'd1 >= dw_npix) begin
                            state <= D_WAIT;
                        end else begin
                            feed_pix <= feed_pix + 24'd1;
                            feed_addr <= feed_addr + in_cpad;   // += stride
                            rd_addr <= feed_addr + in_cpad;
                            rd_req <= 1'b1;
                            state <= D_FEED_RD;
                        end
                    end
                end
                // ---- buffered feed: one stream fills, the core drains ----
                D_FEED_STR: begin
                    if (of_empty && !str_active && !rd_stream_start) begin
                        automatic logic [31:0] n =
                            (32'(feed_pix) + DwChunk <= 32'(dw_npix))
                                ? 32'(DwChunk) : (32'(dw_npix) - 32'(feed_pix));
                        rd_stream_start  <= 1'b1;
                        rd_stream_addr   <= feed_addr;
                        rd_stream_len    <= 12'(n);
                        // pixels sit in_cpad = in_tiles*32 bytes apart
                        rd_stream_stride <= in_tiles[10:0];
                        dwb_n <= 6'(n);
                        dwb_i <= '0;
                        state <= D_FEED_FILL;
                    end
                end
                D_FEED_FILL: begin
                    if (rd_done) begin
                        dwbuf[dwb_i[4:0]] <= rd_data;
                        if (dwb_i + 6'd1 >= 6'(dwb_n)) begin
                            dwb_i <= '0;
                            state <= D_FEED_DRAIN;
                        end else begin
                            dwb_i <= dwb_i + 6'd1;
                        end
                    end
                end
                D_FEED_DRAIN: begin
                    if (!dw_a_valid) begin
                        dw_a_data  <= dwbuf[dwb_i[4:0]];
                        dw_a_valid <= 1'b1;
                    end else if (dw_a_ready) begin
                        dw_a_valid <= 1'b0;
                        feed_addr  <= feed_addr + in_cpad;
                        if (feed_pix + 24'd1 >= dw_npix) begin
                            state <= D_WAIT;
                        end else begin
                            feed_pix <= feed_pix + 24'd1;
                            if (dwb_i + 6'd1 >= 6'(dwb_n)) state <= D_FEED_STR;
                            else                        dwb_i <= dwb_i + 6'd1;
                        end
                    end
                end
                D_WAIT: begin
                    if (dw_done) begin
                        if (cur_tile + 1 >= in_tiles) begin
                            state <= S_NEXT;
                        end else begin
                            cur_tile <= cur_tile + 32'd1;
                            dw_tile_tog <= ~dw_tile_tog;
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
