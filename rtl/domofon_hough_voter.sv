// Hough transform voting core, generation 2: parallel theta lanes with
// on-chip M20K accumulation ("third path" of the Hough plan).
//
// Architecture (see plan "Binowanie Hougha w BRAM + rownolegle tory theta"
// and docs/register_map.md):
//   - NTheta = 45 (4-degree steps; phone-edge pairing tolerates +-14deg,
//     so 4deg quantization is comfortably inside spec). Down from gen-1's
//     90 to fit the M20K budget (only 61 blocks were free device-wide).
//   - 5 lanes x 9 thetas each, lockstep sweep: one edge pixel costs 9
//     cycles instead of gen-1's ~181 (2 cycles x 90 thetas serial), so
//     ~200K pixels/frame fit the frame window -- full coverage of any
//     real scene (max observed 116K edge pixels) instead of the first
//     ~11.5K in raster order (the top-of-image bias that motivated this
//     rework).
//   - Votes accumulate into per-lane M20K banks (9x1102 bins x 16 bit,
//     rho binned at 4px: rho_bin = rho_biased>>2). Lane L owns thetas
//     9L..9L+8, so reading banks lane-major IS theta-major order.
//   - RMW hazard solved structurally, no forwarding: within a lane,
//     consecutive pipeline slots carry consecutive theta indices (always
//     different bank regions), and the same (theta,rho) can recur at
//     soonest 9 cycles later (next pixel) while the read->write-back
//     latency is 2 cycles.
//
// Two output modes, selected by cfg_mode_dump (HOUGH_CONTROL bit1),
// latched at frame_start:
//   - 0 = legacy hit-record stream: one 32-bit record per (pixel,theta)
//     ({11'h0, theta[6:0], rho_biased[13:0]}, rho at FULL 1px resolution),
//     serialized from a per-pixel capture buffer. Kept as the validation
//     reference ("wzorzec") -- banks still accumulate and are silently
//     cleared after the frame. Throughput in this mode is limited by the
//     45-record serialization per pixel, comparable to gen 1.
//   - 1 = accumulator dump: after frame_done the whole 45x1102 accumulator
//     streams out theta-major, two 16-bit bins per 32-bit word
//     (decoded word = {bin[2k+1], bin[2k]} -- even bin in the LOW half),
//     24795 words, SOP on the first and EOP on the last. Each bin is
//     zeroed right after it is read (clear-on-read), so the next frame
//     starts clean for free. A frame with zero edge pixels still dumps
//     (all zeros): EOP is unconditional in this mode, removing gen-1's
//     documented zero-edge waitDone-timeout degenerate case.
//
// Wire-format warning (hard-won, see memory hough-stream-byteorder-dma-cap):
// this stream reaches HPS memory byte-swapped per 32-bit word relative to
// the bit-packing here (Avalon-ST first-symbol-in-high-order-bits vs the
// little-endian mSGDMA write). The Go side therefore decodes each aligned
// 32-bit word with binary.BigEndian; "even bin in the low half" above is
// defined in terms of THAT decoded word. Verified end-to-end by the
// per-frame sum invariant (sum of all bins == hit_count) and the Questa
// testbench.
//
// Best-effort admission is unchanged from gen 1: a 256-deep input FIFO
// absorbs bursts, pixels beyond cfg_max_votes or a full FIFO are dropped
// (counted in dropped_count), and nothing here backpressures the
// Sobel/Laplacian/light pipeline it taps read-only. Pixels arriving while
// banks are being initialized/dumped/cleared are likewise dropped.
module domofon_hough_voter (
    input  logic         clk,
    input  logic         rst_n,

    input  logic         frame_start,
    input  logic         frame_done,    // pulses once pixel_core has fed its last pixel
    input  logic         cfg_enable,
    input  logic         cfg_mode_dump, // 0=hit-record stream (legacy), 1=accumulator dump; latched at frame_start
    input  logic [31:0]  cfg_max_votes,

    input  logic [15:0]  filter_x,
    input  logic [15:0]  filter_y,
    input  logic         edge_flag,
    input  logic         filter_valid,

    output logic         ast_hough_valid,
    input  logic         ast_hough_ready,
    output logic [31:0]  ast_hough_data,
    output logic         ast_hough_startofpacket,
    output logic         ast_hough_endofpacket,

    // hit_count semantics per mode: hits mode = records emitted (as gen 1);
    // dump mode = total votes accumulated (45 x admitted pixels), which the
    // HPS checks against the sum of all dumped bins every frame.
    output logic [31:0]  hit_count,
    output logic [31:0]  dropped_count,

    // Backpressure toward whatever feeds filter_x/y. Exactly the condition
    // under which a candidate would be accepted, so a producer that holds
    // when this is low loses nothing to dropped_count.
    //
    // Nothing needed it while the pixel core walked one pixel per clock: the
    // input FIFO had the whole frame to drain into. At four pixels a clock
    // the frame arrives 4x faster, this block's sweep rate is unchanged (~45
    // thetas per candidate), and the FIFO overruns on busy frames -- measured
    // on the board, dropped went from 0 to 127 in a frame. The candidate
    // queue in domofon_edge_stream_wrapper_x4 is 1024 deep against this
    // FIFO's 256, so holding there instead of pushing into a full FIFO is
    // strictly better.
    output wire          cand_ready
);

  localparam int NTheta       = 45;
  // 9 lanes, not 5, since 2026-08-15. The sweep costs NTheta/NLanes clocks
  // per candidate, so 5 lanes meant 9 -- fine while the pixel core walked one
  // pixel per clock and the frame lasted 21ms, unworkable once it walks four
  // and the frame lasts 5.2ms. Measured with 5 lanes against the 4 px/clock
  // fabric: the median line segments found per frame fell from 19 to 13 and
  // admitted votes from 17,512 to 5,599, purely because the voter ran out of
  // frame to sweep in.
  //
  // 9 lanes (5 clocks) recovered half of it -- median segments 13 -> 16
  // against a 19 baseline, measured over two whole source loops -- and 15
  // lanes takes the sweep to 3 clocks, which is where the arithmetic says the
  // gap closes: admitted votes were still 2x below baseline at 5 clocks.
  //
  // 15 divides 45; it also lands the sub-bank back on the depth this code was
  // originally tuned for. 3 thetas a lane is 3*1102 = 3306 words, which
  // rounds to 4096 exactly as the old 3-way split did, so the accumulator
  // costs the same block RAM at 15 lanes as it did at 5.
  localparam int NLanes       = 15;
  localparam int ThetaPerLane = 3;
  localparam int RhoBias      = 2203;   // ceil(hypot(1920,1080)), keeps rho_biased >= 0
  localparam int RhoBins      = 1102;   // 4px bins: rho_bin = rho_biased>>2 in [0,1101]
  localparam int BankDepth    = ThetaPerLane * RhoBins; // 9918
  localparam int BankAW       = $clog2(BankDepth);      // 14
  // Each lane's bank is split into SubBanks arrays rather than held as one,
  // purely to stop the inferred RAM rounding up to its address space.
  // Quartus creates the RAM at 2**ceil(log2(depth)): one 9918-word array
  // becomes 16384 x 16, so five lanes cost 80 M20K against 158688 useful
  // bits per lane out of 327680 physical -- 48% of the block RAM the design
  // is charged for is never addressed, on a device sitting at 97% M20K.
  // Three arrays of 3306 words round to 4096 each, 12288 a lane, 60 M20K in
  // total. Confirmed in synthesis, not assumed: the RAM summary reports the
  // depth it actually built.
  //
  // The split is invisible above this module. A flat address t*RhoBins+rho
  // and the pair (t/3, (t%3)*RhoBins+rho) enumerate in the same order, so
  // the dump still emits bins theta-major and the host's decode is
  // unchanged.
  // One sub-bank: a lane holds 3 thetas, so 3*1102 = 3306 words rounds to
  // 4096 -- the same shape the original 3-way split produced at 9 thetas a
  // lane, reached now by having fewer thetas rather than by splitting them.
  localparam int SubBanks     = 1;
  localparam int ThetaPerSub  = ThetaPerLane / SubBanks; // 3
  localparam int SubDepth     = ThetaPerSub * RhoBins;   // 3306
  localparam int SubAW        = $clog2(SubDepth);        // 12
  localparam int SubW         = (SubBanks > 1) ? $clog2(SubBanks) : 1;
  localparam int RemW         = $clog2(ThetaPerSub);
  localparam int DumpWords    = (NTheta * RhoBins) / 2; // 24795 (49590 bins, even)

  // Q1.14 cos/sin, 45 entries at 4-degree steps (0..176), Python-generated.
  localparam logic signed [15:0] COS_LUT [0:NTheta-1] = '{
    16'sd16384, 16'sd16344, 16'sd16225, 16'sd16026, 16'sd15749,
    16'sd15396, 16'sd14968, 16'sd14466, 16'sd13894, 16'sd13255,
    16'sd12551, 16'sd11786, 16'sd10963, 16'sd10087, 16'sd9162,
    16'sd8192, 16'sd7182, 16'sd6138, 16'sd5063, 16'sd3964,
    16'sd2845, 16'sd1713, 16'sd572, -16'sd572, -16'sd1713,
    -16'sd2845, -16'sd3964, -16'sd5063, -16'sd6138, -16'sd7182,
    -16'sd8192, -16'sd9162, -16'sd10087, -16'sd10963, -16'sd11786,
    -16'sd12551, -16'sd13255, -16'sd13894, -16'sd14466, -16'sd14968,
    -16'sd15396, -16'sd15749, -16'sd16026, -16'sd16225, -16'sd16344
  };

  localparam logic signed [15:0] SIN_LUT [0:NTheta-1] = '{
    16'sd0, 16'sd1143, 16'sd2280, 16'sd3406, 16'sd4516,
    16'sd5604, 16'sd6664, 16'sd7692, 16'sd8682, 16'sd9630,
    16'sd10531, 16'sd11381, 16'sd12176, 16'sd12911, 16'sd13583,
    16'sd14189, 16'sd14726, 16'sd15191, 16'sd15582, 16'sd15897,
    16'sd16135, 16'sd16294, 16'sd16374, 16'sd16374, 16'sd16294,
    16'sd16135, 16'sd15897, 16'sd15582, 16'sd15191, 16'sd14726,
    16'sd14189, 16'sd13583, 16'sd12911, 16'sd12176, 16'sd11381,
    16'sd10531, 16'sd9630, 16'sd8682, 16'sd7692, 16'sd6664,
    16'sd5604, 16'sd4516, 16'sd3406, 16'sd2280, 16'sd1143
  };

  // --- Input FIFO: absorbs local edge-pixel bursts ---
  localparam int FifoDepth = 256;
  localparam int FifoAddrW = $clog2(FifoDepth);

  logic [15:0] fifo_x [0:FifoDepth-1];
  logic [15:0] fifo_y [0:FifoDepth-1];
  logic [FifoAddrW-1:0] fifo_wr_ptr, fifo_rd_ptr;
  logic [FifoAddrW:0]   fifo_count;
  wire fifo_full  = (fifo_count == FifoDepth[FifoAddrW:0]);
  wire fifo_empty = (fifo_count == '0);

  logic [31:0] votes_issued;
  logic        fifo_pop;
  logic        accepting_pixels;
  wire budget_ok = (votes_issued < cfg_max_votes);
  wire push_edge = cfg_enable && filter_valid && edge_flag;
  wire push_ok   = push_edge && accepting_pixels && !fifo_full && budget_ok;
  // cand_ready NIE patrzy na budzet -- i to jest istota poprawki.
  //
  // fifo_full to prawdziwe wstrzymanie: FIFO samo sie oprozznia, wiec sygnal
  // wraca. Budzet nie wraca nigdy w obrebie klatki, wiec wpiety tutaj zamykal
  // odbior kandydatow do jej konca. A kolejka w domofon_edge_stream_wrapper_x4
  // oprozznia sie WYLACZNIE przez cand_ready i dopiero jej oproznienie zapala
  // pipeline_done, ktore jest jedynym sygnalem konca klatki dla votera. Bez
  // niego voter nie wchodzi w ST_DRAIN, nie robi zrzutu akumulatora, a host
  // czeka na strumien, ktory nie nadejdzie -- "dma_hough_write dispatcher
  // timed out", klatka 1000 ms zamiast 80, kontrola telefonu zamknieta na
  // glucho i autoryzacja niemozliwa.
  //
  // Zmierzone na plytce 16 sierpnia 2026, klawiatura przed kamera:
  // hits=4185000 przy progu 93000 (4185000/45 = dokladnie 93000 kandydatow),
  // 9-15 tysiecy kandydatow zostawalo w kolejce, accel_status=0x1 przez caly
  // czas. Kazda klatka, bez wyjatku.
  //
  // Po zmianie kandydaci ponad budzet sa nadal ODBIERANI z kolejki, tylko nie
  // trafiaja do FIFO -- push_ok wyzej dalej pilnuje budzetu, a dropped_count
  // je liczy. Budzet chroni akumulator przed przesyceniem i to sie nie zmienia;
  // przestaje jedynie blokowac przeplyw.
  assign cand_ready = accepting_pixels && !fifo_full;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fifo_wr_ptr   <= '0;
      fifo_count    <= '0;
      votes_issued  <= 32'h0;
      dropped_count <= 32'h0;
    end else if (frame_start) begin
      // Both pointers reset to zero here and in the control block below --
      // gen 1 snapped rd_ptr to the OLD wr_ptr while wr_ptr itself reset
      // to zero, desynchronizing the ring by the previous frame's pixel
      // count (mod 256): every frame after the first popped coordinates
      // from the wrong slots. Fixed in gen 2.
      fifo_wr_ptr   <= '0;
      fifo_count    <= '0;
      votes_issued  <= 32'h0;
      dropped_count <= 32'h0;
    end else begin
      if (push_ok) begin
        fifo_x[fifo_wr_ptr] <= filter_x;
        fifo_y[fifo_wr_ptr] <= filter_y;
        fifo_wr_ptr  <= fifo_wr_ptr + 1'b1;
        votes_issued <= votes_issued + 1'b1;
      end else if (push_edge) begin
        dropped_count <= dropped_count + 1'b1;
      end

      if (push_ok && fifo_pop) begin
        fifo_count <= fifo_count;
      end else if (push_ok) begin
        fifo_count <= fifo_count + 1'b1;
      end else if (fifo_pop) begin
        fifo_count <= fifo_count - 1'b1;
      end
    end
  end

  // --- Global engine FSM ---
  typedef enum logic [2:0] {
    ST_INIT_CLEAR, // after reset: zero all banks (power-up contents are undefined)
    ST_RUN,        // normal operation: sweeps + (hits mode) serialization
    ST_DRAIN,      // frame ended: let lane pipelines retire the last writes
    ST_DUMP,       // accumulator readout with clear-on-read (dump mode)
    ST_CLEAR       // silent bank clear (hits-mode frame end)
  } state_t;

  state_t state;

  logic mode_dump;           // cfg_mode_dump latched at frame_start
  logic frame_ended_pending;
  logic frame_active;        // gates SOP in hits mode

  // --- Sweep control: one pixel per 9-cycle theta sweep, lanes in lockstep ---
  logic        sweep_active;
  logic [3:0]  sweep_t;      // 0..4 (was 0..8 at 5 lanes)
  logic [15:0] cur_x, cur_y;

  // Hits-mode capture + serializer
  logic        ser_active;
  logic [5:0]  ser_idx;      // counts presented records, 0..45
  logic [20:0] cap [0:NTheta-1]; // {theta_global[6:0], rho_biased[13:0]}
  logic        cap_ready;

  wire sweep_last_issue = sweep_active && (sweep_t == 4'(ThetaPerLane - 1));
  wire can_pop = (state == ST_RUN) && !fifo_empty && !frame_start &&
                 (mode_dump ? (!sweep_active || sweep_last_issue)
                            : (!sweep_active && !ser_active && !cap_ready));
  assign fifo_pop = can_pop;

  // --- Per-lane vote pipeline ---
  // issue (sweep_active): products registered            -> s1
  // s1: rho, bin address registered; bank read issued    -> s2
  // s2: bank q lands; saturating increment written back  (write at s2 edge)
  logic       v_s1, v_s2, v_s3;
  logic [3:0] t_s1;

  logic signed [31:0] px_s1 [0:NLanes-1];
  logic signed [31:0] py_s1 [0:NLanes-1];
  logic [13:0]        rho_biased_s2 [0:NLanes-1];
  logic [SubAW-1:0]   addr_s2 [0:NLanes-1];
  logic [SubW-1:0]    sub_s2  [0:NLanes-1];
  logic [15:0]        bank_q [0:NLanes-1];

  // t_s1 split into (which sub-bank, which theta inside it). Written out as
  // a case rather than /3 and %3: a divider here would put runtime index
  // arithmetic straight into the address path, which is the shape this
  // codebase has already lost timing to elsewhere.
  // Was a hand-written case table for theta 0..8 with SubBanks=3 baked into
  // every entry -- theta 3 mapped to sub-bank 1, and with one sub-bank that
  // bank does not exist, so those votes landed nowhere. tb_domofon_hough_voter
  // caught it as a single missing bin (3861: theta=3 rho_bin=555), which is
  // the whole reason that bench dumps every bin instead of spot-checking.
  //
  // Generated from the parameters now. Still a table, not a divide: the
  // comment above is right that arithmetic in the address path is what this
  // codebase has lost timing to, and a constant-folded lookup keeps that
  // property while surviving a change of lane count.
  logic [SubW-1:0] t_sub_s1;
  logic [RemW-1:0] t_rem_s1;
  always_comb begin
    t_sub_s1 = '0;
    t_rem_s1 = '0;
    for (int tt = 0; tt < ThetaPerLane; tt++) begin
      if (int'(t_s1) == tt) begin
        t_sub_s1 = SubW'(tt / ThetaPerSub);
        t_rem_s1 = RemW'(tt % ThetaPerSub);
      end
    end
  end

  // INIT/CLEAR sweep and DUMP readout controls. Clearing now walks one
  // sub-bank's depth and zeroes all three at once, so it is 3x shorter.
  logic [SubAW-1:0] clr_addr;
  logic             clr_en;

  typedef enum logic [1:0] { DP_ISSUE, DP_CAPTURE, DP_FINISH } dphase_t;
  dphase_t           dphase;
  // LaneW, not a literal 3: at 5 lanes three bits fitted by luck, and at 9
  // dump_lane wrapped at 8 so dump_at_last_bin never fired and the dump hung
  // forever. Caught by tb_domofon_hough_voter timing out.
  localparam int LaneW = $clog2(NLanes);
  logic [LaneW-1:0]  dump_lane;   // 0..NLanes-1
  logic [1:0]       dump_sub;    // always 0 now that SubBanks is 1
  logic [SubAW-1:0] dump_off;    // 0..3305 within the sub-bank
  logic [LaneW-1:0] dcl_lane;    // lane/address of the bin being captured/cleared
  logic [1:0]       dcl_sub;
  logic [SubAW-1:0] dcl_off;
  logic             dump_clear;  // pulse: zero (dcl_sub, dcl_off) in dcl_lane this cycle
  logic [15:0]       dump_lo;
  logic              dump_have_lo;
  logic [14:0]       dump_word_idx;

  genvar gl;
  generate
    for (gl = 0; gl < NLanes; gl++) begin : lanes
      // Products (DSP): global theta index = gl*ThetaPerLane + sweep_t.
      always_ff @(posedge clk) begin
        if (sweep_active) begin
          px_s1[gl] <= $signed({1'b0, cur_x}) * COS_LUT[gl*ThetaPerLane + sweep_t];
          py_s1[gl] <= $signed({1'b0, cur_y}) * SIN_LUT[gl*ThetaPerLane + sweep_t];
        end
      end

      // rho + bank address.
      always_ff @(posedge clk) begin
        if (v_s1) begin
          automatic logic signed [31:0] sum;
          automatic logic signed [15:0] rho_b;
          sum   = px_s1[gl] + py_s1[gl];
          rho_b = 16'(sum >>> 14) + 16'(RhoBias);
          // Defensive clamp: valid 1920x1080 pixels land in [288,4403]
          // (checked against the LUTs at generation time), but garbage
          // (x,y) must never write outside the bank.
          if (rho_b < 0)
            rho_b = '0;
          else if (rho_b > 16'sd4407)
            rho_b = 16'sd4407;
          rho_biased_s2[gl] <= rho_b[13:0];
          sub_s2[gl]  <= t_sub_s1;
          addr_s2[gl] <= SubAW'(int'(t_rem_s1) * RhoBins + int'(rho_b[13:2]));
        end
      end

      // Bank: simple dual port M20K, synchronous read (same inference
      // pattern as the wrapper's efifo). Reads: vote RMW or dump readout.
      // Writes: vote write-back, or zeroing (init/clear/dump-clear-on-read).
      //
      // Vote pipeline timing: addr_s2 valid in cycle s2 (read issued);
      // bank_q and addr_s3 valid in cycle s3 (write-back executes).
      // Read-during-write to the same address cannot happen: the s2 read
      // carries theta t while the s3 write carries theta t-1 (consecutive
      // theta indices, never equal), and same-theta accesses of
      // consecutive pixels are >= 9 cycles apart while read->write-back
      // spans only 1 cycle.
      logic [SubAW-1:0] addr_s3;
      logic [1:0]       sub_s3;
      logic [SubAW-1:0] raddr;
      logic [SubAW-1:0] waddr;
      logic [1:0]       rsub;
      logic [1:0]       wsub;
      logic [1:0]       rsub_q;
      logic [15:0]      wdata;
      logic             wen;
      logic             clearing;
      logic [15:0]      sub_q [0:SubBanks-1];

      always_ff @(posedge clk) begin
        addr_s3 <= addr_s2[gl];
        sub_s3  <= sub_s2[gl];
        rsub_q  <= rsub;
      end

      assign clearing = (state == ST_INIT_CLEAR) || (state == ST_CLEAR);

      always_comb begin
        raddr = (state == ST_DUMP) ? dump_off  : addr_s2[gl];
        rsub  = (state == ST_DUMP) ? dump_sub  : sub_s2[gl];

        if (clearing) begin
          wen   = clr_en;
          waddr = clr_addr;
          wsub  = 2'd0;      // ignored: clearing writes every sub-bank
          wdata = 16'h0;
        end else if (state == ST_DUMP) begin
          wen   = dump_clear && (LaneW'(gl) == dcl_lane);
          waddr = dcl_off;
          wsub  = dcl_sub;
          wdata = 16'h0;
        end else begin
          wen   = v_s3;
          waddr = addr_s3;
          wsub  = sub_s3;
          wdata = (bank_q[gl] == 16'hffff) ? bank_q[gl] : bank_q[gl] + 16'd1;
        end
      end

      // All three sub-banks are read at the same offset and the right one
      // is picked a cycle later, rather than muxing the address before the
      // RAM. Same latency as the single bank it replaces, and it keeps the
      // select off the address path.
      for (genvar gs = 0; gs < SubBanks; gs++) begin : subs
        logic [15:0] mem [0:SubDepth-1];
        always_ff @(posedge clk) begin
          sub_q[gs] <= mem[raddr];
          if (wen && (clearing || (wsub == 2'(gs))))
            mem[waddr] <= wdata;
        end
      end

      assign bank_q[gl] = sub_q[rsub_q];
    end
  endgenerate

  // Shared pipeline validity/theta tracking.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      v_s1 <= 1'b0;
      v_s2 <= 1'b0;
      v_s3 <= 1'b0;
      t_s1 <= 4'h0;
    end else begin
      v_s1 <= sweep_active && (state == ST_RUN);
      t_s1 <= sweep_t;
      v_s2 <= v_s1;
      v_s3 <= v_s2;
    end
  end

  // Hits-mode capture: rho_biased_s2 for theta t_s2 lands one cycle after
  // s1, so latch alongside v_s2.
  logic [3:0] t_s2;
  logic       cap_wen;
  always_ff @(posedge clk) begin
    t_s2    <= t_s1;
    cap_wen <= v_s1 && !mode_dump;
    if (cap_wen) begin
      for (int l = 0; l < NLanes; l++) begin
        cap[l*ThetaPerLane + int'(t_s2)] <= {7'(l*ThetaPerLane + int'(t_s2)), rho_biased_s2[l]};
      end
    end
  end

  // --- Main sequential control ---
  logic [1:0] drain_cnt;
  wire out_free = !ast_hough_valid || ast_hough_ready;
  wire dump_at_last_bin = (dump_lane == LaneW'(NLanes - 1)) &&
                          (dump_sub == 2'(SubBanks - 1)) &&
                          (dump_off == SubAW'(SubDepth - 1));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state        <= ST_INIT_CLEAR;
      clr_addr     <= '0;
      clr_en       <= 1'b1;
      sweep_active <= 1'b0;
      sweep_t      <= 4'h0;
      cur_x        <= 16'h0;
      cur_y        <= 16'h0;
      fifo_rd_ptr  <= '0;
      mode_dump    <= 1'b0;
      frame_ended_pending <= 1'b0;
      frame_active <= 1'b0;
      ser_active   <= 1'b0;
      ser_idx      <= 6'h0;
      cap_ready    <= 1'b0;
      hit_count    <= 32'h0;
      drain_cnt    <= 2'h0;
      dphase       <= DP_ISSUE;
      dump_lane    <= '0;
      dump_sub     <= 2'h0;
      dump_off     <= '0;
      dcl_lane     <= '0;
      dcl_sub      <= 2'h0;
      dcl_off      <= '0;
      dump_clear   <= 1'b0;
      dump_lo      <= 16'h0;
      dump_have_lo <= 1'b0;
      dump_word_idx <= 15'h0;
      ast_hough_valid <= 1'b0;
      ast_hough_data  <= 32'h0;
      ast_hough_startofpacket <= 1'b0;
      ast_hough_endofpacket   <= 1'b0;
      accepting_pixels <= 1'b0;
    end else begin
      if (frame_done)
        frame_ended_pending <= 1'b1;
      dump_clear <= 1'b0;

      unique case (state)
        // ------------------------------------------------------------
        ST_INIT_CLEAR: begin
          if (clr_addr == SubAW'(SubDepth - 1)) begin
            clr_en <= 1'b0;
            state  <= ST_RUN;
            accepting_pixels <= 1'b1;
          end else begin
            clr_addr <= clr_addr + 1'b1;
          end
        end

        // ------------------------------------------------------------
        ST_RUN: begin
          if (frame_start) begin
            // New frame. Banks are clean here by construction (every frame
            // ends in DUMP or CLEAR before returning to ST_RUN).
            sweep_active <= 1'b0;
            sweep_t      <= 4'h0;
            ser_active   <= 1'b0;
            cap_ready    <= 1'b0;
            hit_count    <= 32'h0;
            mode_dump    <= cfg_mode_dump;
            frame_ended_pending <= frame_done;
            frame_active <= 1'b0;
            ast_hough_valid <= 1'b0;
            ast_hough_startofpacket <= 1'b0;
            ast_hough_endofpacket <= 1'b0;
          end else begin
            if (fifo_pop) begin
              cur_x <= fifo_x[fifo_rd_ptr];
              cur_y <= fifo_y[fifo_rd_ptr];
              fifo_rd_ptr <= fifo_rd_ptr + 1'b1;
              sweep_active <= 1'b1;
              sweep_t <= 4'h0;
            end else if (sweep_active) begin
              if (sweep_t == 4'(ThetaPerLane - 1)) begin
                sweep_active <= 1'b0;
                if (!mode_dump)
                  cap_ready <= 1'b1;
              end else begin
                sweep_t <= sweep_t + 4'd1;
              end
            end

            // Dump-mode vote accounting: all lanes vote on every issued
            // sweep cycle, so a full sweep adds exactly 45.
            if (mode_dump && sweep_active)
              hit_count <= hit_count + 32'(NLanes);

            if (!mode_dump) begin
              // Serializer starts once the last capture write has landed
              // (two pipeline stages after the last issue: v_s1 then cap_wen).
              if (cap_ready && !ser_active && !v_s1 && !cap_wen) begin
                ser_active <= 1'b1;
                ser_idx    <= 6'h0;
              end

              if (ser_active && out_free) begin
                // NOTE: unlike gen 1, EOP acceptance must NOT clear
                // frame_ended_pending here -- the end-of-frame transition
                // below still needs it to reach ST_CLEAR, or the banks
                // would stay dirty after a hits-mode frame.
                if (ast_hough_valid && ast_hough_ready) begin
                  hit_count <= hit_count + 32'd1;
                end

                if (ser_idx == 6'(NTheta)) begin
                  // Final record was just accepted (out_free with valid
                  // implies ready). Pixel finished.
                  ast_hough_valid <= 1'b0;
                  ast_hough_startofpacket <= 1'b0;
                  ast_hough_endofpacket <= 1'b0;
                  ser_active <= 1'b0;
                  cap_ready  <= 1'b0;
                end else begin
                  ast_hough_data <= {11'h0, cap[ser_idx]};
                  ast_hough_valid <= 1'b1;
                  ast_hough_startofpacket <= !frame_active;
                  frame_active <= 1'b1;
                  // Gen-1 semantics: EOP rides the last record only when
                  // the producer already finished and nothing is queued.
                  // (If frame_done arrives later than that, no EOP is ever
                  // emitted -- acceptable for this validation-only mode,
                  // and unchanged from gen 1.)
                  ast_hough_endofpacket <=
                      (ser_idx == 6'(NTheta - 1)) && fifo_empty && frame_ended_pending;
                  ser_idx <= ser_idx + 6'd1;
                end
              end
            end

            // End of frame: everything drained.
            if (frame_ended_pending && fifo_empty && !sweep_active &&
                !ser_active && !cap_ready && !fifo_pop) begin
              state <= ST_DRAIN;
              drain_cnt <= 2'd3;
              accepting_pixels <= 1'b0;
            end
          end
        end

        // ------------------------------------------------------------
        ST_DRAIN: begin
          if (drain_cnt == 2'd0) begin
            frame_ended_pending <= 1'b0;
            if (mode_dump) begin
              state <= ST_DUMP;
              dphase <= DP_ISSUE;
              dump_lane <= '0;
              dump_sub  <= 2'h0;
              dump_off  <= '0;
              dump_have_lo <= 1'b0;
              dump_word_idx <= 15'h0;
            end else begin
              state <= ST_CLEAR;
              clr_addr <= '0;
              clr_en <= 1'b1;
            end
          end else begin
            drain_cnt <= drain_cnt - 2'd1;
          end
        end

        // ------------------------------------------------------------
        // Dump: two cycles per bin. DP_ISSUE presents (dump_sub, dump_off) on the
        // read port (all lanes read it; only dump_lane's data is used);
        // DP_CAPTURE consumes bank_q, zeroes the bin, and either stores
        // the low half or presents a completed word. A capture that would
        // complete a word only proceeds once the output register is free,
        // so no data is ever lost to backpressure.
        ST_DUMP: begin
          if (ast_hough_valid && ast_hough_ready) begin
            ast_hough_valid <= 1'b0;
            ast_hough_startofpacket <= 1'b0;
            if (ast_hough_endofpacket) begin
              ast_hough_endofpacket <= 1'b0;
              state <= ST_RUN;
              accepting_pixels <= 1'b1;
            end
          end

          unique case (dphase)
            DP_ISSUE: begin
              // Stall here if this bin would complete a word while the
              // previous word is still waiting on the consumer.
              if (!(dump_have_lo && !out_free)) begin
                dcl_lane <= dump_lane;
                dcl_sub  <= dump_sub;
                dcl_off  <= dump_off;
                dphase   <= DP_CAPTURE;
              end
            end

            DP_CAPTURE: begin
              dump_clear <= 1'b1; // zero (dcl_sub, dcl_off) in dcl_lane next cycle
              if (!dump_have_lo) begin
                dump_lo <= bank_q[dcl_lane];
                dump_have_lo <= 1'b1;
              end else begin
                ast_hough_data <= {bank_q[dcl_lane], dump_lo};
                ast_hough_valid <= 1'b1;
                ast_hough_startofpacket <= (dump_word_idx == 15'h0);
                ast_hough_endofpacket   <= (dump_word_idx == 15'(DumpWords - 1));
                dump_word_idx <= dump_word_idx + 15'd1;
                dump_have_lo <= 1'b0;
              end

              if (dump_at_last_bin) begin
                dphase <= DP_FINISH;
              end else begin
                if (dump_off == SubAW'(SubDepth - 1)) begin
                  dump_off <= '0;
                  if (dump_sub == 2'(SubBanks - 1)) begin
                    dump_sub  <= 2'd0;
                    dump_lane <= dump_lane + 1'b1;
                  end else begin
                    dump_sub <= dump_sub + 2'd1;
                  end
                end else begin
                  dump_off <= dump_off + 1'b1;
                end
                dphase <= DP_ISSUE;
              end
            end

            DP_FINISH: begin
              // Waiting for the final word's acceptance (handled by the
              // shared acceptance branch above, which also leaves ST_DUMP).
            end

            default: dphase <= DP_ISSUE;
          endcase
        end

        // ------------------------------------------------------------
        ST_CLEAR: begin
          if (clr_addr == SubAW'(SubDepth - 1)) begin
            clr_en <= 1'b0;
            state  <= ST_RUN;
            accepting_pixels <= 1'b1;
          end else begin
            clr_addr <= clr_addr + 1'b1;
          end
        end

        default: state <= ST_INIT_CLEAR;
      endcase

      // frame_start resets the read pointer in ANY state (the write side
      // resets in the FIFO block above); doing it after the case statement
      // lets it override a same-cycle pop.
      if (frame_start)
        fifo_rd_ptr <= '0;
    end
  end

endmodule
