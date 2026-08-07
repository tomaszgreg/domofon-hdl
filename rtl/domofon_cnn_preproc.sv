// Detector input pre-processor: I420 in, the CNN's quantised int8 input out.
//
// Replaces, in fabric, what the host does per frame today -- cvtColor to BGR,
// resize INTER_AREA to 640x360, quantise to int8 -- which measured 28+5ms of
// A55 time plus a 21ms upload it also makes unnecessary, since the result is
// written straight to where the engine reads it.
//
// It is only allowed to be faster, never different: this output is the
// detector's input, and authorisation and the phone check are computed from
// what the detector says. scripts/preproc_model.py is the contract, checked
// against OpenCV bit for bit at 1920x1080 and 192x108 on plausible frames,
// uniform noise and saturated data.
//
// There is no multiplier in here, which was not the plan but is what the
// arithmetic turned out to be. Every term of the colour conversion depends on
// a single byte -- y00 on Y, the chroma terms separately on U and on V -- so
// it is four 256-entry tables, three adds and three saturating shifts. And an
// exact 3:1 area reduction sums nine bytes into 0..2295, so the average and
// the quantisation fold into one 2296-entry table. Tables and adders.
//
// Transport. Flat I420 cannot be streamed: U arrives two megabytes of Y
// later, and a Y plane in fabric is ~1000 M20K. The host sends groups of
// 3 U rows, 3 V rows, then 6 Y rows -- chroma first so luma needs no line
// buffer of its own, and six Y rows are exactly two output rows. Host-side
// that is still only copies (measured 1.5ms against 1.3ms flat).
//
// Rates differ by plane and that is deliberate. Luma is consumed one pixel
// per clock because the pixel core beside us consumes it at that rate off the
// same stream; chroma is four samples per clock because nothing else wants
// it. 20.7ms for Y plus 2.6ms for chroma against 20.7ms for the luma-only
// stream it replaces.
module domofon_cnn_preproc #(
    parameter int InW    = 1920,
    parameter int InH    = 1080,
    parameter int OutW   = InW / 3,   // 640
    parameter int OutH   = InH / 3    // 360
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        frame_start,
    input  logic        cfg_enable,

    // Quantisation table, written by the host once at startup: nine summed
    // bytes straight to the detector's int8 input. It is 2296 entries and the
    // host already computes exactly this table for its own path, so uploading
    // it removes the reciprocal of the blob's input scale from the fabric
    // entirely -- no fixed-point division here, and no second definition of
    // the arithmetic to drift from the first.
    input  logic        lut_we,
    input  logic [11:0] lut_addr,
    input  logic signed [7:0] lut_data,

    // Beat stream, 32 bits. During luma one pixel of it is taken per clock
    // (bytes low to high); during chroma the whole beat is taken at once.
    input  logic [31:0] s_data,
    input  logic        s_valid,
    output logic        s_ready,

    // 32-bit words, one per output pixel: {8'h0, R, G, B} little-endian, the
    // 4-bytes-per-pixel compact form the engine's im2col expander reads.
    output logic [31:0] m_data,
    output logic        m_valid,
    input  logic        m_ready,
    output logic        m_sop,
    output logic        m_eop,

    // High while the beat on the wire carries luma. The pixel core beside
    // this block consumes only those; the chroma rows of a group are not
    // pixels and must not advance it. Low when disabled means every beat is
    // luma, which is the stream as it is today.
    output logic        luma_beat,

    output logic        busy
);

  localparam int CW        = InW / 2;          // 960 chroma samples per row
  localparam int CWords    = CW / 4;           // 240 beats per chroma row
  localparam int YPixWords = InW / 4;          // 480 beats per luma row
  localparam int Groups    = InH / 6;          // 180

  // ------------------------------------------------------------------
  // Tables. Generated here from the same constants scripts/preproc_model.py
  // uses, so there is one definition of the arithmetic and it is the one
  // OpenCV's color_yuv.simd.hpp uses -- limited-range BT.601. An earlier
  // model of this used full-range coefficients and was out by 31 levels.
  // ------------------------------------------------------------------
  localparam longint CY  =  1220542;
  localparam longint CUB =  2116026;
  localparam longint CUG =  -409993;
  localparam longint CVG =  -852492;
  localparam longint CVR =  1673527;
  localparam int     SH  = 20;
  localparam longint HALF = longint'(1) << (SH - 1);

  function automatic logic signed [31:0] lut_y(input int b);
    lut_y = 32'(( b > 16 ? longint'(b - 16) : longint'(0)) * CY);
  endfunction
  function automatic logic signed [31:0] lut_rv(input int b);
    lut_rv = 32'(HALF + CVR * longint'(b - 128));
  endfunction
  function automatic logic signed [31:0] lut_gv(input int b);
    lut_gv = 32'(HALF + CVG * longint'(b - 128));
  endfunction
  function automatic logic signed [31:0] lut_gu(input int b);
    lut_gu = 32'(CUG * longint'(b - 128));
  endfunction
  function automatic logic signed [31:0] lut_bu(input int b);
    lut_bu = 32'(HALF + CUB * longint'(b - 128));
  endfunction

  // Tables as ROM with a registered read, and paired by what indexes them:
  // both V terms in one word, both U terms in another. Read combinationally
  // they are not memory at all -- Quartus turns 40960 bits of constant into
  // multiplexers, which measured 20608 ALMs against 8336 free on the device.
  // The register is what makes them ROM; the pipeline below is what pays for
  // it.
  (* ramstyle = "M20K" *) logic [31:0] rom_y [0:255];
  (* ramstyle = "M20K" *) logic [63:0] rom_v [0:255];   // {gv, rv}
  (* ramstyle = "M20K" *) logic [63:0] rom_u [0:255];   // {gu, bu}
  initial begin
    for (int i = 0; i < 256; i++) begin
      rom_y[i] = lut_y(i);
      rom_v[i] = {lut_gv(i), lut_rv(i)};
      rom_u[i] = {lut_gu(i), lut_bu(i)};
    end
  end

  // Saturating shift, i.e. OpenCV's saturate_cast<uchar>(x >> SH).
  function automatic logic [7:0] sat8(input logic signed [31:0] v);
    logic signed [31:0] s;
    s = v >>> SH;
    sat8 = (s < 0) ? 8'd0 : (s > 255) ? 8'd255 : 8'(s);
  endfunction

  // ------------------------------------------------------------------
  // Chroma line buffers: three rows of each plane, held as 32-bit words so a
  // beat is one write.
  // ------------------------------------------------------------------
  // One dimension, addressed by concatenation. As [0:2][0:CWords-1] with a
  // runtime row select Quartus does not infer RAM at all -- it built 46080
  // bits of flip-flop, which is where 21126 ALMs went on a device with 8336
  // free. Concatenation rather than crow*CWords+cidx: a multiply in an array
  // index is the other way this repository has lost memory inference.
  localparam int CAW = $clog2(CWords);
  (* ramstyle = "M20K" *) logic [31:0] u_buf [0:(4*(1<<CAW))-1];
  (* ramstyle = "M20K" *) logic [31:0] v_buf [0:(4*(1<<CAW))-1];

  // Column accumulators, one entry per output pixel and channel. Nine bytes
  // at most, so 12 bits.
  logic [11:0] acc_b [0:OutW-1];
  logic [11:0] acc_g [0:OutW-1];
  logic [11:0] acc_r [0:OutW-1];
  logic [11:0] acc_rd_b, acc_rd_g, acc_rd_r;

  // Folded table: nine summed bytes straight to the quantised int8.
  logic signed [7:0] sum_lut [0:9*255];
  always_ff @(posedge clk) begin
    if (lut_we) sum_lut[lut_addr] <= lut_data;
  end

  typedef enum logic [2:0] { ST_IDLE, ST_U, ST_V, ST_Y } state_t;
  state_t state;

  localparam int CWordsM1   = CWords - 1;
  localparam int InWM1      = InW - 1;
  localparam int GroupsM1   = Groups - 1;
  // Counted over the whole frame, not the row: m_sop and m_eop mark the
  // frame for the writer downstream, which restarts its address on sop. Per
  // row they would restart it 360 times and every row would land on the
  // first eight lines -- which is what they did, and what the datapath
  // testbench could not see because the pixels themselves were right.
  localparam int OutWords   = OutW * OutH;
  localparam int OutWordsM1 = OutWords - 1;

  logic [$clog2(Groups)-1:0] grp;
  logic [1:0]                crow;
  logic [CAW-1:0]            cword;
  logic [2:0]                yrow;
  logic [$clog2(InW)-1:0]    xpix;
  logic [1:0]                xphase;
  logic [1:0]                ybyte;
  logic [$clog2(OutW)-1:0]   ocol;
  logic [$clog2(OutH)-1:0]   orow;
  logic [$clog2(OutWords)-1:0] owords;
  logic [11:0]               tb, tg, tr;
  logic signed [7:0]         q_b, q_g, q_r;   // P3: wyjscia tablicy kwantyzacji
  logic                      p3_emit;
  logic [31:0]               uw, vw;

  wire out_stall = m_valid && !m_ready;
  // Chroma row for a luma row is yrow>>1, not yrow%3: 4:2:0 puts two luma
  // rows on one chroma row, so the six rows of a group map to 0,0,1,1,2,2.
  // The vertical triple index (yrow%3) is a different quantity that happens
  // to share the range, which is exactly why mixing them up survived a first
  // reading.
  wire [1:0] crow_sel = 2'(yrow[2:1]);
  wire [CAW-1:0] cidx  = CAW'(xpix[$clog2(InW)-1:3]);


  // ------------------------------------------------------------------
  // Three pipeline stages, forced by the registered memory reads and not by
  // the arithmetic. P0 issues the chroma-word and rom_y reads from the pixel
  // index; P1 has the chroma word, picks the sample and issues the rom_u and
  // rom_v reads with it; P2 has every table output and does the adds.
  // Control travels alongside so the accumulate sees the pixel its data came
  // from.
  // ------------------------------------------------------------------
  wire        y_last_byte = (ybyte == 2'd3);
  wire        take_pixel  = (state == ST_Y) && s_valid && !out_stall;
  wire [1:0]  ytrip       = 2'(yrow % 3);

  // Byte order comes from the stream, not from convenience. Avalon-ST carries
  // its first symbol in the high-order bits, so the first pixel of a beat sits
  // in [31:24] -- domofon_edge_accel_mm's unpacker does the same, and its
  // comment records that getting this backwards produced ~30% spurious edges
  // and that a testbench packing the beat the way it unpacks it checks one
  // assumption against itself. This bench now packs the way the DMA does.
  wire [7:0] ypix = s_data[8*(3 - ybyte) +: 8];

  logic        p1_v, p2_v;
  logic [1:0]  p1_xphase, p2_xphase;
  logic [1:0]  p1_ytrip,  p2_ytrip;
  logic [$clog2(OutW)-1:0] p1_ocol, p2_ocol;
  logic [2:0]  p1_xlow;                 // xpix[2:1] carried for the sample pick
  logic signed [31:0] p1_y00, p2_y00;
  logic [63:0] p2_u, p2_v_;

  // Same order for chroma: beat k holds samples 4k..4k+3 with 4k in [31:24].
  wire [7:0] p1_usam = uw[8*(3 - p1_xlow[2:1]) +: 8];
  wire [7:0] p1_vsam = vw[8*(3 - p1_xlow[2:1]) +: 8];

  always_ff @(posedge clk) begin
    // P0 -> P1
    uw       <= u_buf[{crow_sel, cidx}];
    vw       <= v_buf[{crow_sel, cidx}];
    p1_y00   <= rom_y[ypix];
    p1_xlow  <= 3'(xpix[2:0]);
    p1_v     <= take_pixel;
    p1_xphase <= xphase;
    p1_ytrip  <= ytrip;
    p1_ocol   <= ocol;
    // P1 -> P2
    p2_u     <= rom_u[p1_usam];
    p2_v_    <= rom_v[p1_vsam];
    p2_y00   <= p1_y00;
    p2_v     <= p1_v;
    p2_xphase <= p1_xphase;
    p2_ytrip  <= p1_ytrip;
    p2_ocol   <= p1_ocol;
  end

  wire [7:0] cb_sat = sat8(p2_y00 + $signed(p2_u[31:0]));
  wire [7:0] cg_sat = sat8(p2_y00 + $signed(p2_v_[63:32]) + $signed(p2_u[63:32]));
  wire [7:0] cr_sat = sat8(p2_y00 + $signed(p2_v_[31:0]));

  wire [11:0] tb_next = (p2_xphase == 2'd0) ? 12'(cb_sat) : tb + 12'(cb_sat);
  wire [11:0] tg_next = (p2_xphase == 2'd0) ? 12'(cg_sat) : tg + 12'(cg_sat);
  wire [11:0] tr_next = (p2_xphase == 2'd0) ? 12'(cr_sat) : tr + 12'(cr_sat);

  wire        closing     = p2_v && (p2_xphase == 2'd2);
  wire        emitting    = closing && (p2_ytrip == 2'd2);

  assign s_ready = cfg_enable && !out_stall &&
                   ((state == ST_U) || (state == ST_V) ||
                    ((state == ST_Y) && y_last_byte));

  assign busy = (state != ST_IDLE) || p1_v || p2_v || p3_emit;
  assign luma_beat = !cfg_enable || (state == ST_Y);

  // ------------------------------------------------------------------
  // Accumulator access. The address is known three clocks ahead, so the read
  // is issued when the triple opens and consumed when it closes.
  // ------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (p2_v && (p2_xphase == 2'd0)) begin
      acc_rd_b <= acc_b[p2_ocol];
      acc_rd_g <= acc_g[p2_ocol];
      acc_rd_r <= acc_r[p2_ocol];
    end
    if (closing && (p2_ytrip != 2'd2)) begin
      acc_b[p2_ocol] <= (p2_ytrip == 2'd0) ? tb_next : acc_rd_b + tb_next;
      acc_g[p2_ocol] <= (p2_ytrip == 2'd0) ? tg_next : acc_rd_g + tg_next;
      acc_r[p2_ocol] <= (p2_ytrip == 2'd0) ? tr_next : acc_rd_r + tr_next;
    end
  end

  // Nine bytes at most, so the sum indexes the folded table directly.
  wire [11:0] sum_b = acc_rd_b + tb_next;
  wire [11:0] sum_g = acc_rd_g + tg_next;
  wire [11:0] sum_r = acc_rd_r + tr_next;

  // P3: the quantisation table read, unconditional and registered. Buried in
  // the nested if that produced m_data it is not inferred as memory at all --
  // 2296x8 became 18368 flip-flops and three wide read muxes, which is where
  // 16034 ALMs went. Three reads means three copies of the table, which is
  // 6 M20K and cheaper than the logic by any measure.
  always_ff @(posedge clk) begin
    q_b     <= sum_lut[sum_b];
    q_g     <= sum_lut[sum_g];
    q_r     <= sum_lut[sum_r];
    p3_emit <= emitting;
  end

  // ------------------------------------------------------------------
  // Chroma fetch. x rises monotonically and 4:2:0 puts two luma pixels on one
  // chroma sample, so a 32-bit word covers eight pixels and is refetched when
  // xpix crosses a multiple of eight. Issued a clock early, which the pixel
  // rate leaves room for.
  // ------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= ST_IDLE;
      grp <= '0; crow <= '0; cword <= '0;
      yrow <= '0; xpix <= '0; xphase <= '0; ybyte <= '0;
      ocol <= '0; orow <= '0;
    end else begin
      if (frame_start) begin
        state <= cfg_enable ? ST_U : ST_IDLE;
        grp <= '0; crow <= '0; cword <= '0;
        yrow <= '0; xpix <= '0; xphase <= '0; ybyte <= '0;
        ocol <= '0; orow <= '0;
      end else begin
        unique case (state)
          ST_IDLE: ;

          ST_U, ST_V: if (s_valid && s_ready) begin
            if (state == ST_U) u_buf[{crow, cword}] <= s_data;
            else               v_buf[{crow, cword}] <= s_data;
            if (cword == CWordsM1) begin
              cword <= '0;
              if (crow == 2'd2) begin
                crow  <= '0;
                state <= (state == ST_U) ? ST_V : ST_Y;
              end else crow <= crow + 2'd1;
            end else cword <= cword + 1'b1;
          end

          ST_Y: if (take_pixel) begin
            ybyte  <= ybyte + 2'd1;
              // {8'h0, R, G, B}: the 4-bytes-per-pixel compact form, byte 3
              // unused, which is what the engine's im2col expander reads.
            if (xphase == 2'd2) begin xphase <= 2'd0; ocol <= ocol + 1'b1; end
            else                      xphase <= xphase + 2'd1;

            if (xpix == InWM1) begin
              xpix <= '0; xphase <= 2'd0; ocol <= '0; ybyte <= '0;
              if (ytrip == 2'd2) orow <= orow + 1'b1;
              if (yrow == 3'd5) begin
                yrow <= '0;
                if (grp == GroupsM1) state <= ST_IDLE;
                else begin grp <= grp + 1'b1; state <= ST_U; end
              end else yrow <= yrow + 3'd1;
            end else xpix <= xpix + 1'b1;
          end

          default: state <= ST_IDLE;
        endcase
      end
    end
  end


  // ------------------------------------------------------------------
  // Data path, at P2. The state machine above runs at P0; these are the same
  // pixels three clocks later, which is why the control it needs travels down
  // the pipeline rather than being read live.
  //
  // Every pixel adds into the triple. Every third closes an output column,
  // and on the last row of the vertical triple that column is emitted instead
  // of stored -- nine bytes summed, straight through the host-written table
  // to the detector's int8.
  // ------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tb <= '0; tg <= '0; tr <= '0; owords <= '0;
      m_valid <= 1'b0; m_sop <= 1'b0; m_eop <= 1'b0; m_data <= '0;
    end else begin
      if (m_valid && m_ready) begin
        m_valid <= 1'b0;
        m_sop   <= 1'b0;
        m_eop   <= 1'b0;
      end
      if (frame_start) begin
        tb <= '0; tg <= '0; tr <= '0; owords <= '0;
      end else begin
        if (p2_v) begin
          tb <= tb_next; tg <= tg_next; tr <= tr_next;
        end
        if (p3_emit) begin
          // {8'h0, R, G, B}: the compact 4-bytes-per-pixel form the engine's
          // im2col expander reads, byte 3 unused.
          m_data  <= {8'h00, q_r, q_g, q_b};
          m_valid <= 1'b1;
          m_sop   <= (owords == '0);
          m_eop   <= (owords == OutWordsM1);
          owords  <= (owords == OutWordsM1) ? '0 : owords + 1'b1;
        end
      end
    end
  end

endmodule
