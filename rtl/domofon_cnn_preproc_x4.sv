// domofon_cnn_preproc_x4 -- domofon_cnn_preproc taking a whole beat per clock.
//
// The 1-pixel version consumes luma one pixel per clock, so a 32-bit beat is
// held four clocks and 1920x1080 costs 20.7ms of the 29.5ms fabric pass at
// 100MHz. Its own comment says why it was built that way -- "the pixel core
// beside us consumes it at that rate off the same stream" -- and that is the
// whole reason: both blocks on that stream run at one pixel per clock, so
// widening either one alone changes nothing. This is the pre-processor half.
//
// Same ports as domofon_cnn_preproc, deliberately: it is a drop-in
// replacement and tb_domofon_cnn_preproc drives it unchanged, against the
// same scripts/preproc_model.py vectors. The arithmetic below is lifted
// expression for expression from the 1-pixel version -- same tables, same
// saturating shifts, same folded quantisation table -- because the output is
// the detector's input and is only allowed to be faster, never different.
//
// GEOMETRY OF FOUR AT A TIME
//
// The horizontal reduction is 3:1 and 3 does not divide 4, so the group of
// four straddles output columns. Writing p for the first pixel index of the
// group and xm3 = p mod 3, the four pixels land as:
//
//   xm3=0   phases 0,1,2,0   ->  column c completes, c+1 opens with 1 pixel
//   xm3=1   phases 1,2,0,1   ->  column c completes, c+1 opens with 2 pixels
//   xm3=2   phases 2,0,1,2   ->  column c completes AND c+1 completes
//
// So at most TWO columns complete per clock, they are always consecutive, and
// the pattern repeats every three clocks (twelve pixels, four columns). p
// advances by 4 and 4 = 1 (mod 3), so xm3 is a mod-3 counter, not a divider.
//
// Two consequences the rest of the block is built around:
//
//   The column accumulators split into even and odd banks. Two completing
//   columns are consecutive, so one is even and one is odd and each bank sees
//   at most one access per clock -- no dual-port memory anywhere.
//
//   Output is bursty but thin. A column completes 4 times per 3 clocks, but
//   only the last luma row of each vertical triple emits, so over a group of
//   6 luma rows (720 clocks at four per clock) 640 words come out: 0.44 words
//   per clock averaged, 2 at the peak. A 512-word FIFO absorbs the burst
//   (worst backlog is 640 produced against 480 drained = 160) and the output
//   interface stays 32 bits at one word per clock -- so
//   domofon_cnn_preproc_writer and the CDC behind it are untouched.
//
// Requires InW divisible by 12, so the (1,1,2) column pattern closes exactly
// on the row boundary. 1920 and the bench's 192 both are; the module asserts
// it rather than trusting it.
module domofon_cnn_preproc_x4 #(
    parameter int InW    = 1920,
    parameter int InH    = 1080,
    parameter int OutW   = InW / 3,   // 640
    parameter int OutH   = InH / 3    // 360
) (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        frame_start,
    input  logic        cfg_enable,

    input  logic        lut_we,
    input  logic [11:0] lut_addr,
    input  logic signed [7:0] lut_data,

    input  logic [31:0] s_data,
    input  logic        s_valid,
    output logic        s_ready,

    output logic [31:0] m_data,
    output logic        m_valid,
    input  logic        m_ready,
    output logic        m_sop,
    output logic        m_eop,

    // High while the beat on the wire carries luma. Unlike the 1-pixel
    // version a luma beat is now consumed in a single clock, but the meaning
    // of the signal to the block beside us is the same.
    output logic        luma_beat,

    output logic        busy
);

  localparam int CW        = InW / 2;          // 960 chroma samples per row
  localparam int CWords    = CW / 4;           // 240 beats per chroma row
  localparam int YBeats    = InW / 4;          // 480 beats per luma row
  localparam int Groups    = InH / 6;          // 180

  // ------------------------------------------------------------------
  // Tables, character for character from domofon_cnn_preproc. The only
  // difference is how many copies exist: four luma reads and two chroma
  // reads happen per clock, and a memory has one read port.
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

  // Four luma copies, two of each chroma pair. Four pixels need four
  // independent rom_y reads; they need only two chroma samples between them,
  // because 4:2:0 puts pixels 2k and 2k+1 on the same sample and the group of
  // four starts on an even pixel.
  (* ramstyle = "M20K" *) logic [31:0] rom_y0 [0:255];
  (* ramstyle = "M20K" *) logic [31:0] rom_y1 [0:255];
  (* ramstyle = "M20K" *) logic [31:0] rom_y2 [0:255];
  (* ramstyle = "M20K" *) logic [31:0] rom_y3 [0:255];
  (* ramstyle = "M20K" *) logic [63:0] rom_v0 [0:255];   // {gv, rv}
  (* ramstyle = "M20K" *) logic [63:0] rom_v1 [0:255];
  (* ramstyle = "M20K" *) logic [63:0] rom_u0 [0:255];   // {gu, bu}
  (* ramstyle = "M20K" *) logic [63:0] rom_u1 [0:255];
  initial begin
    for (int i = 0; i < 256; i++) begin
      rom_y0[i] = lut_y(i);  rom_y1[i] = lut_y(i);
      rom_y2[i] = lut_y(i);  rom_y3[i] = lut_y(i);
      rom_v0[i] = {lut_gv(i), lut_rv(i)};
      rom_v1[i] = {lut_gv(i), lut_rv(i)};
      rom_u0[i] = {lut_gu(i), lut_bu(i)};
      rom_u1[i] = {lut_gu(i), lut_bu(i)};
    end
  end

  function automatic logic [7:0] sat8(input logic signed [31:0] v);
    logic signed [31:0] s;
    s = v >>> SH;
    sat8 = (s < 0) ? 8'd0 : (s > 255) ? 8'd255 : 8'(s);
  endfunction

  // ------------------------------------------------------------------
  // Chroma line buffers. Unchanged from the 1-pixel version: three rows of
  // each plane as 32-bit words, one dimension addressed by concatenation
  // because a multiply in an array index is how this repository has twice
  // lost memory inference.
  // ------------------------------------------------------------------
  localparam int CAW = $clog2(CWords);
  (* ramstyle = "M20K" *) logic [31:0] u_buf [0:(4*(1<<CAW))-1];
  (* ramstyle = "M20K" *) logic [31:0] v_buf [0:(4*(1<<CAW))-1];

  // Column accumulators, split even/odd so two consecutive completing columns
  // never contend. Address is the column index halved.
  localparam int HalfW = (OutW + 1) / 2;
  logic [11:0] acc_b_e [0:HalfW-1];
  logic [11:0] acc_g_e [0:HalfW-1];
  logic [11:0] acc_r_e [0:HalfW-1];
  logic [11:0] acc_b_o [0:HalfW-1];
  logic [11:0] acc_g_o [0:HalfW-1];
  logic [11:0] acc_r_o [0:HalfW-1];
  logic [11:0] rd_b_e, rd_g_e, rd_r_e, rd_b_o, rd_g_o, rd_r_o;

  // Folded quantisation table. Six copies: two columns can complete in one
  // clock and each needs three channels. The 1-pixel version already made
  // this trade for three, with the reasoning that copies of a 2296x8 table
  // are M20K and cheap against the read muxes the alternative builds.
  logic signed [7:0] sum_lut_a_b [0:9*255];
  logic signed [7:0] sum_lut_a_g [0:9*255];
  logic signed [7:0] sum_lut_a_r [0:9*255];
  logic signed [7:0] sum_lut_b_b [0:9*255];
  logic signed [7:0] sum_lut_b_g [0:9*255];
  logic signed [7:0] sum_lut_b_r [0:9*255];
  always_ff @(posedge clk) begin
    if (lut_we) begin
      sum_lut_a_b[lut_addr] <= lut_data;
      sum_lut_a_g[lut_addr] <= lut_data;
      sum_lut_a_r[lut_addr] <= lut_data;
      sum_lut_b_b[lut_addr] <= lut_data;
      sum_lut_b_g[lut_addr] <= lut_data;
      sum_lut_b_r[lut_addr] <= lut_data;
    end
  end

  typedef enum logic [2:0] { ST_IDLE, ST_U, ST_V, ST_Y } state_t;
  state_t state;

  localparam int CWordsM1   = CWords - 1;
  localparam int YBeatsM1   = YBeats - 1;
  localparam int GroupsM1   = Groups - 1;
  localparam int OutWords   = OutW * OutH;
  localparam int OutWordsM1 = OutWords - 1;

  logic [$clog2(Groups)-1:0]   grp;
  logic [1:0]                  crow;
  logic [CAW-1:0]              cword;
  logic [2:0]                  yrow;
  logic [$clog2(YBeats)-1:0]   ybeat;      // beat within the luma row
  logic [1:0]                  xm3;        // (4*ybeat) mod 3
  logic [$clog2(OutW):0]       ocol;       // first column touched this clock
  logic [11:0]                 carry_b, carry_g, carry_r;

  // ------------------------------------------------------------------
  // Output FIFO. Two banks selected by the low bit of the write pointer, so
  // the two words a clock can produce land in different memories and each
  // bank keeps a single write port. Reads take one word per clock from the
  // bank the read pointer selects.
  // ------------------------------------------------------------------
  localparam int FDepth = 256;                  // per bank, 512 words total
  localparam int FAW    = $clog2(FDepth);
  (* ramstyle = "M20K" *) logic [33:0] fifo_e [0:FDepth-1];   // {eop, sop, data}
  (* ramstyle = "M20K" *) logic [33:0] fifo_o [0:FDepth-1];
  logic [FAW:0]   f_wp, f_rp;
  logic [FAW+1:0] f_count;
  wire            f_empty = (f_count == '0);
  // Two words can arrive in one clock, so the guard leaves room for two.
  wire            f_afull = (f_count >= (2*FDepth - 4));

  wire out_stall = f_afull;

  wire [1:0] ytrip = 2'(yrow % 3);
  wire [1:0] crow_sel = 2'(yrow[2:1]);
  wire [CAW-1:0] cidx = CAW'(ybeat >> 1);   // one chroma word covers 8 pixels

  wire take_beat = (state == ST_Y) && s_valid && !out_stall;

  // Avalon-ST carries its first symbol in the high-order bits, so pixel 4k
  // sits in [31:24]. domofon_edge_accel_mm's unpacker does the same and its
  // comment records that getting this backwards produced ~30% spurious edges.
  wire [7:0] ypix0 = s_data[31:24];
  wire [7:0] ypix1 = s_data[23:16];
  wire [7:0] ypix2 = s_data[15:8];
  wire [7:0] ypix3 = s_data[7:0];

  // ------------------------------------------------------------------
  // Three pipeline stages, as in the 1-pixel version and for the same reason:
  // the memory reads are registered. P0 issues the chroma word, the four luma
  // table reads and the accumulator reads; P1 has the chroma word and issues
  // the two chroma table reads; P2 has everything and does the adds.
  // ------------------------------------------------------------------
  logic        p1_v, p2_v;
  logic [1:0]  p1_xm3, p2_xm3;
  logic [1:0]  p1_ytrip, p2_ytrip;
  logic [$clog2(OutW):0] p1_ocol, p2_ocol;
  logic        p1_xbit;                      // ybeat[0]: which half of the chroma word
  logic signed [31:0] p1_y0, p1_y1, p1_y2, p1_y3;
  logic signed [31:0] p2_y0, p2_y1, p2_y2, p2_y3;
  logic [63:0] p2_u0, p2_u1, p2_v0, p2_v1;
  logic [31:0] uw, vw;

  // Sample j of a chroma word sits at bits 8*(3-j). The group of four pixels
  // starting at 4*ybeat uses samples 2*ybeat and 2*ybeat+1, both inside the
  // word at ybeat>>1; ybeat[0] says which half.
  wire [1:0] jsel0 = {p1_xbit, 1'b0};
  wire [1:0] jsel1 = {p1_xbit, 1'b1};
  wire [7:0] p1_usam0 = uw[8*(3 - jsel0) +: 8];
  wire [7:0] p1_usam1 = uw[8*(3 - jsel1) +: 8];
  wire [7:0] p1_vsam0 = vw[8*(3 - jsel0) +: 8];
  wire [7:0] p1_vsam1 = vw[8*(3 - jsel1) +: 8];

  // Accumulator read addresses. Issued from p1_ocol, NOT from ocol: the read
  // is one register deep and is consumed at P2, so an address taken from the
  // live counter would arrive a beat early and every column would accumulate
  // its neighbour's total. p1_ocol is the address of the beat whose P2 the
  // read lands in.
  //
  // Of the two possibly-completing columns ocol and ocol+1, one is even and
  // one is odd; the odd bank always wants ocol>>1 and the even bank wants
  // that or one more.
  wire [$clog2(OutW)-1:0] acc_a_e = ($clog2(OutW))'(p1_ocol[0] ? (p1_ocol >> 1) + 1 : (p1_ocol >> 1));
  wire [$clog2(OutW)-1:0] acc_a_o = ($clog2(OutW))'(p1_ocol >> 1);

  always_ff @(posedge clk) begin
    // P0 -> P1
    uw       <= u_buf[{crow_sel, cidx}];
    vw       <= v_buf[{crow_sel, cidx}];
    p1_y0    <= rom_y0[ypix0];
    p1_y1    <= rom_y1[ypix1];
    p1_y2    <= rom_y2[ypix2];
    p1_y3    <= rom_y3[ypix3];
    p1_xbit  <= ybeat[0];
    p1_v     <= take_beat;
    p1_xm3   <= xm3;
    p1_ytrip <= ytrip;
    p1_ocol  <= ocol;
    rd_b_e   <= acc_b_e[acc_a_e];
    rd_g_e   <= acc_g_e[acc_a_e];
    rd_r_e   <= acc_r_e[acc_a_e];
    rd_b_o   <= acc_b_o[acc_a_o];
    rd_g_o   <= acc_g_o[acc_a_o];
    rd_r_o   <= acc_r_o[acc_a_o];
    // P1 -> P2
    p2_u0    <= rom_u0[p1_usam0];
    p2_u1    <= rom_u1[p1_usam1];
    p2_v0    <= rom_v0[p1_vsam0];
    p2_v1    <= rom_v1[p1_vsam1];
    p2_y0    <= p1_y0;
    p2_y1    <= p1_y1;
    p2_y2    <= p1_y2;
    p2_y3    <= p1_y3;
    p2_v     <= p1_v;
    p2_xm3   <= p1_xm3;
    p2_ytrip <= p1_ytrip;
    p2_ocol  <= p1_ocol;
  end

  // The colour conversion, four times. Pixels 0 and 1 share chroma sample 0,
  // pixels 2 and 3 share sample 1.
  wire [7:0] e0_b = sat8(p2_y0 + $signed(p2_u0[31:0]));
  wire [7:0] e0_g = sat8(p2_y0 + $signed(p2_v0[63:32]) + $signed(p2_u0[63:32]));
  wire [7:0] e0_r = sat8(p2_y0 + $signed(p2_v0[31:0]));
  wire [7:0] e1_b = sat8(p2_y1 + $signed(p2_u0[31:0]));
  wire [7:0] e1_g = sat8(p2_y1 + $signed(p2_v0[63:32]) + $signed(p2_u0[63:32]));
  wire [7:0] e1_r = sat8(p2_y1 + $signed(p2_v0[31:0]));
  wire [7:0] e2_b = sat8(p2_y2 + $signed(p2_u1[31:0]));
  wire [7:0] e2_g = sat8(p2_y2 + $signed(p2_v1[63:32]) + $signed(p2_u1[63:32]));
  wire [7:0] e2_r = sat8(p2_y2 + $signed(p2_v1[31:0]));
  wire [7:0] e3_b = sat8(p2_y3 + $signed(p2_u1[31:0]));
  wire [7:0] e3_g = sat8(p2_y3 + $signed(p2_v1[63:32]) + $signed(p2_u1[63:32]));
  wire [7:0] e3_r = sat8(p2_y3 + $signed(p2_v1[31:0]));

  // Horizontal split, straight from the table in the header comment.
  //   xm3=0: colA = e0+e1+e2 (carry is 0 here by construction), carry = e3
  //   xm3=1: colA = carry + e0+e1,                              carry = e2+e3
  //   xm3=2: colA = carry + e0, colB = e1+e2+e3,                carry = 0
  logic [11:0] sumA_b, sumA_g, sumA_r;
  logic [11:0] sumB_b, sumB_g, sumB_r;
  logic [11:0] nxt_carry_b, nxt_carry_g, nxt_carry_r;
  logic        closeB;

  always_comb begin
    closeB = (p2_xm3 == 2'd2);
    unique case (p2_xm3)
      2'd0: begin
        sumA_b = 12'(e0_b) + 12'(e1_b) + 12'(e2_b);
        sumA_g = 12'(e0_g) + 12'(e1_g) + 12'(e2_g);
        sumA_r = 12'(e0_r) + 12'(e1_r) + 12'(e2_r);
        sumB_b = '0; sumB_g = '0; sumB_r = '0;
        nxt_carry_b = 12'(e3_b);
        nxt_carry_g = 12'(e3_g);
        nxt_carry_r = 12'(e3_r);
      end
      2'd1: begin
        sumA_b = carry_b + 12'(e0_b) + 12'(e1_b);
        sumA_g = carry_g + 12'(e0_g) + 12'(e1_g);
        sumA_r = carry_r + 12'(e0_r) + 12'(e1_r);
        sumB_b = '0; sumB_g = '0; sumB_r = '0;
        nxt_carry_b = 12'(e2_b) + 12'(e3_b);
        nxt_carry_g = 12'(e2_g) + 12'(e3_g);
        nxt_carry_r = 12'(e2_r) + 12'(e3_r);
      end
      default: begin
        sumA_b = carry_b + 12'(e0_b);
        sumA_g = carry_g + 12'(e0_g);
        sumA_r = carry_r + 12'(e0_r);
        sumB_b = 12'(e1_b) + 12'(e2_b) + 12'(e3_b);
        sumB_g = 12'(e1_g) + 12'(e2_g) + 12'(e3_g);
        sumB_r = 12'(e1_r) + 12'(e2_r) + 12'(e3_r);
        nxt_carry_b = '0; nxt_carry_g = '0; nxt_carry_r = '0;
      end
    endcase
  end

  // Which bank each completing column lives in, and the running totals for
  // the vertical triple. colA is p2_ocol, colB is p2_ocol+1.
  wire        a_odd = p2_ocol[0];
  wire [11:0] a_rd_b = a_odd ? rd_b_o : rd_b_e;
  wire [11:0] a_rd_g = a_odd ? rd_g_o : rd_g_e;
  wire [11:0] a_rd_r = a_odd ? rd_r_o : rd_r_e;
  wire [11:0] b_rd_b = a_odd ? rd_b_e : rd_b_o;
  wire [11:0] b_rd_g = a_odd ? rd_g_e : rd_g_o;
  wire [11:0] b_rd_r = a_odd ? rd_r_e : rd_r_o;

  wire [11:0] totA_b = (p2_ytrip == 2'd0) ? sumA_b : a_rd_b + sumA_b;
  wire [11:0] totA_g = (p2_ytrip == 2'd0) ? sumA_g : a_rd_g + sumA_g;
  wire [11:0] totA_r = (p2_ytrip == 2'd0) ? sumA_r : a_rd_r + sumA_r;
  wire [11:0] totB_b = (p2_ytrip == 2'd0) ? sumB_b : b_rd_b + sumB_b;
  wire [11:0] totB_g = (p2_ytrip == 2'd0) ? sumB_g : b_rd_g + sumB_g;
  wire [11:0] totB_r = (p2_ytrip == 2'd0) ? sumB_r : b_rd_r + sumB_r;

  wire emitA = p2_v && (p2_ytrip == 2'd2);
  wire emitB = p2_v && (p2_ytrip == 2'd2) && closeB;
  wire storeA = p2_v && (p2_ytrip != 2'd2);
  wire storeB = p2_v && (p2_ytrip != 2'd2) && closeB;

  wire [$clog2(OutW)-1:0] wr_a = ($clog2(OutW))'(p2_ocol >> 1);
  wire [$clog2(OutW)-1:0] wr_b = ($clog2(OutW))'((p2_ocol + 1) >> 1);

  always_ff @(posedge clk) begin
    if (storeA) begin
      if (a_odd) begin
        acc_b_o[wr_a] <= totA_b; acc_g_o[wr_a] <= totA_g; acc_r_o[wr_a] <= totA_r;
      end else begin
        acc_b_e[wr_a] <= totA_b; acc_g_e[wr_a] <= totA_g; acc_r_e[wr_a] <= totA_r;
      end
    end
    if (storeB) begin
      if (a_odd) begin
        acc_b_e[wr_b] <= totB_b; acc_g_e[wr_b] <= totB_g; acc_r_e[wr_b] <= totB_r;
      end else begin
        acc_b_o[wr_b] <= totB_b; acc_g_o[wr_b] <= totB_g; acc_r_o[wr_b] <= totB_r;
      end
    end
  end

  // P3: the quantisation reads, unconditional and registered, for the same
  // reason the 1-pixel version gives -- buried in a conditional they are not
  // inferred as memory at all.
  logic signed [7:0] qA_b, qA_g, qA_r, qB_b, qB_g, qB_r;
  logic              p3_emitA, p3_emitB;

  always_ff @(posedge clk) begin
    qA_b <= sum_lut_a_b[totA_b];
    qA_g <= sum_lut_a_g[totA_g];
    qA_r <= sum_lut_a_r[totA_r];
    qB_b <= sum_lut_b_b[totB_b];
    qB_g <= sum_lut_b_g[totB_g];
    qB_r <= sum_lut_b_r[totB_r];
    p3_emitA <= emitA;
    p3_emitB <= emitB;
  end

  // ------------------------------------------------------------------
  // FIFO write side. Word A goes to the bank the write pointer selects, word
  // B to the other one; the pointer then advances by however many were
  // written.
  // ------------------------------------------------------------------
  // sop and eop come from the word's index in the frame, exactly as the
  // 1-pixel version derives them, rather than from where the row ends: two
  // words can be produced in one clock, so the second one's index is one past
  // the first's and only the index makes that unambiguous.
  logic [$clog2(OutWords)-1:0] owords;
  wire [31:0] wdA = {8'h00, qA_r, qA_g, qA_b};
  wire [31:0] wdB = {8'h00, qB_r, qB_g, qB_b};
  wire [$clog2(OutWords)-1:0] idxA = owords;
  wire [$clog2(OutWords)-1:0] idxB = p3_emitA ? owords + 1'b1 : owords;
  wire        sopA = (idxA == '0);
  wire        eopA = (idxA == OutWordsM1[$clog2(OutWords)-1:0]);
  wire        sopB = (idxB == '0);
  wire        eopB = (idxB == OutWordsM1[$clog2(OutWords)-1:0]);
  wire [1:0]  n_wr = {1'b0, p3_emitA} + {1'b0, p3_emitB};
  wire        wp_odd = f_wp[0];
  wire [FAW-1:0] wa_first  = f_wp[FAW:1];
  wire [FAW-1:0] wa_second = FAW'((f_wp + 1'b1) >> 1);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      f_wp <= '0; owords <= '0;
    end else begin
      if (p3_emitA && p3_emitB) begin
        // A first, then B: the writer downstream lays words out in raster
        // order, so the pair must not be swapped.
        if (wp_odd) begin
          fifo_o[wa_first]  <= {eopA, sopA, wdA};
          fifo_e[wa_second] <= {eopB, sopB, wdB};
        end else begin
          fifo_e[wa_first]  <= {eopA, sopA, wdA};
          fifo_o[wa_second] <= {eopB, sopB, wdB};
        end
      end else if (p3_emitA) begin
        if (wp_odd) fifo_o[wa_first] <= {eopA, sopA, wdA};
        else        fifo_e[wa_first] <= {eopA, sopA, wdA};
      end else if (p3_emitB) begin
        if (wp_odd) fifo_o[wa_first] <= {eopB, sopB, wdB};
        else        fifo_e[wa_first] <= {eopB, sopB, wdB};
      end
      f_wp <= f_wp + {{FAW{1'b0}}, n_wr};
      // frame_start resets the frame's word index but must NOT touch the
      // write pointer: f_count is maintained beside it and the two would
      // desynchronise, which is a FIFO that silently reports the wrong depth.
      if (frame_start) owords <= '0;
      else             owords <= owords + ($clog2(OutWords))'(n_wr);
    end
  end

  // ---- FIFO read side --------------------------------------------------
  wire f_rd_en = !f_empty && (!m_valid || m_ready);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      f_rp <= '0; f_count <= '0;
      m_valid <= 1'b0; m_data <= '0; m_sop <= 1'b0; m_eop <= 1'b0;
    end else begin
      if (f_rd_en) begin
        m_valid <= 1'b1;
        {m_eop, m_sop, m_data} <= f_rp[0] ? fifo_o[f_rp[FAW:1]] : fifo_e[f_rp[FAW:1]];
        f_rp <= f_rp + 1'b1;
      end else if (m_valid && m_ready) begin
        m_valid <= 1'b0; m_sop <= 1'b0; m_eop <= 1'b0;
      end
      f_count <= f_count + {{(FAW){1'b0}}, n_wr} - {{(FAW+1){1'b0}}, f_rd_en};
    end
  end

  assign s_ready = cfg_enable && !out_stall &&
                   ((state == ST_U) || (state == ST_V) || (state == ST_Y));

  assign busy = (state != ST_IDLE) || p1_v || p2_v || p3_emitA || p3_emitB ||
                !f_empty || m_valid;
  assign luma_beat = !cfg_enable || (state == ST_Y);

  // ------------------------------------------------------------------
  // Sequencer. One beat per clock in every state now, so the four-phase byte
  // walk of the 1-pixel version is gone entirely.
  // ------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= ST_IDLE;
      grp <= '0; crow <= '0; cword <= '0;
      yrow <= '0; ybeat <= '0; xm3 <= '0; ocol <= '0;
      carry_b <= '0; carry_g <= '0; carry_r <= '0;
    end else begin
      if (frame_start) begin
        state <= cfg_enable ? ST_U : ST_IDLE;
        grp <= '0; crow <= '0; cword <= '0;
        yrow <= '0; ybeat <= '0; xm3 <= '0; ocol <= '0;
        carry_b <= '0; carry_g <= '0; carry_r <= '0;
      end else begin
        if (p2_v) begin
          carry_b <= nxt_carry_b;
          carry_g <= nxt_carry_g;
          carry_r <= nxt_carry_r;
        end

        unique case (state)
          ST_IDLE: ;

          ST_U, ST_V: if (s_valid && s_ready) begin
            if (state == ST_U) u_buf[{crow, cword}] <= s_data;
            else               v_buf[{crow, cword}] <= s_data;
            if (cword == CWordsM1[CAW-1:0]) begin
              cword <= '0;
              if (crow == 2'd2) begin
                crow  <= '0;
                state <= (state == ST_U) ? ST_V : ST_Y;
              end else crow <= crow + 2'd1;
            end else cword <= cword + 1'b1;
          end

          ST_Y: if (take_beat) begin
            // xm3 is a mod-3 counter because the group advances by 4 and
            // 4 = 1 (mod 3); ocol advances by the number of columns that
            // completed, which is 2 only on the xm3=2 beat.
            xm3  <= (xm3 == 2'd2) ? 2'd0 : xm3 + 2'd1;
            ocol <= ocol + ((xm3 == 2'd2) ? 2'd2 : 2'd1);

            if (ybeat == YBeatsM1[$clog2(YBeats)-1:0]) begin
              ybeat <= '0; xm3 <= '0; ocol <= '0;
              if (yrow == 3'd5) begin
                yrow <= '0;
                if (grp == GroupsM1[$clog2(Groups)-1:0]) state <= ST_IDLE;
                else begin grp <= grp + 1'b1; state <= ST_U; end
              end else yrow <= yrow + 3'd1;
            end else ybeat <= ybeat + 1'b1;
          end

          default: state <= ST_IDLE;
        endcase
      end
    end
  end

  // The (1,1,2) column pattern has to close exactly on the row boundary, and
  // the chroma half-word select assumes a whole number of 8-pixel words.
  initial begin
    if (InW % 12 != 0)
      $fatal(1, "domofon_cnn_preproc_x4: InW=%0d nie jest wielokrotnoscia 12", InW);
  end

endmodule
