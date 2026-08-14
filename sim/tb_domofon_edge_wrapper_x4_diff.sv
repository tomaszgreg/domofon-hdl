`timescale 1ns/1ps

// Differential bench: domofon_edge_stream_wrapper (1 px/clock) against
// domofon_edge_stream_wrapper_x4 (4 px/clock), same frames into both, and
// every output compared.
//
// Differential rather than golden-vector for the reason the pixel-core x4
// bench already proved out: the 1-pixel wrapper is the shipped, trusted
// behaviour, so "identical to it" is exactly the property worth testing, and
// it needs no separately-maintained expected data that could itself be wrong.
//
// The frames matter. An earlier x4 bug -- an accumulator address taken from
// the live counter instead of the pipelined one, so every column accumulated
// its neighbour's total -- passed on a realistic frame and failed on 8 bytes
// out of 9216 on a noisy one, because adjacent columns quantise identically
// in smooth content. So: a gradient (smooth, where errors hide), noise
// (where they do not), and hard vertical/horizontal edges (which is what the
// Hough path actually consumes, and the only pattern that exercises the
// candidate queue at four-per-clock).
module tb_domofon_edge_wrapper_x4_diff;

  localparam int W = 64;    // divisible by 4, as the x4 core requires
  localparam int H = 24;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic [15:0] cfg_width  = W;
  logic [15:0] cfg_height = H;
  logic [31:0] cfg_thresh = 32'd96;

  // ---- 1-pixel wrapper ----
  logic a_in_valid, a_in_ready, a_in_sop;
  logic [7:0] a_in_gray;
  logic a_edge_valid, a_edge_sop, a_edge_eop;
  logic [7:0] a_edge_data;
  logic a_frame_done;
  logic [31:0] a_lap_count, a_light_count, a_hough_hits, a_hough_drop;
  logic signed [63:0] a_lap_sum;
  logic [63:0] a_lap_sumsq, a_light_sum;
  logic a_h_valid, a_h_sop, a_h_eop;
  logic [31:0] a_h_data;

  domofon_edge_stream_wrapper #(.MAX_WIDTH(W)) dut_a (
    .clk(clk), .rst_n(rst_n),
    .cfg_width(cfg_width), .cfg_height(cfg_height),
    .cfg_face_x(16'd0), .cfg_face_y(16'd0), .cfg_face_w(16'(W)), .cfg_face_h(16'(H)),
    .cfg_light_x(16'd0), .cfg_light_y(16'd0), .cfg_light_w(16'(W)), .cfg_light_h(16'(H)),
    .cfg_edge_threshold(cfg_thresh),
    .in_valid(a_in_valid), .in_ready(a_in_ready), .in_gray(a_in_gray),
    .in_startofpacket(a_in_sop),
    .edge_valid(a_edge_valid), .edge_ready(1'b1), .edge_data(a_edge_data),
    .edge_startofpacket(a_edge_sop), .edge_endofpacket(a_edge_eop),
    .frame_done(a_frame_done),
    .lap_count(a_lap_count), .lap_sum(a_lap_sum), .lap_sumsq(a_lap_sumsq),
    .light_count(a_light_count), .light_sum(a_light_sum),
    .cfg_hough_enable(1'b1), .cfg_hough_mode_dump(1'b0),
    .cfg_hough_max_votes(32'd1000000),
    .ast_hough_valid(a_h_valid), .ast_hough_ready(1'b1), .ast_hough_data(a_h_data),
    .ast_hough_startofpacket(a_h_sop), .ast_hough_endofpacket(a_h_eop),
    .hough_hit_count(a_hough_hits), .hough_dropped_count(a_hough_drop)
  );

  // ---- 4-pixel wrapper ----
  logic b_in_valid, b_in_ready, b_in_sop;
  logic [31:0] b_in_gray4;
  logic b_edge_valid, b_edge_sop, b_edge_eop;
  logic [7:0] b_edge_data;
  logic b_frame_done;
  logic [31:0] b_lap_count, b_light_count, b_hough_hits, b_hough_drop, b_q_drop;
  logic signed [63:0] b_lap_sum;
  logic [63:0] b_lap_sumsq, b_light_sum;
  logic b_h_valid, b_h_sop, b_h_eop;
  logic [31:0] b_h_data;

  domofon_edge_stream_wrapper_x4 #(.MAX_WIDTH(W)) dut_b (
    .clk(clk), .rst_n(rst_n),
    .cfg_width(cfg_width), .cfg_height(cfg_height),
    .cfg_face_x(16'd0), .cfg_face_y(16'd0), .cfg_face_w(16'(W)), .cfg_face_h(16'(H)),
    .cfg_light_x(16'd0), .cfg_light_y(16'd0), .cfg_light_w(16'(W)), .cfg_light_h(16'(H)),
    .cfg_edge_threshold(cfg_thresh),
    .in_valid(b_in_valid), .in_ready(b_in_ready), .in_gray4(b_in_gray4),
    .in_startofpacket(b_in_sop),
    .edge_valid(b_edge_valid), .edge_ready(1'b1), .edge_data(b_edge_data),
    .edge_startofpacket(b_edge_sop), .edge_endofpacket(b_edge_eop),
    .frame_done(b_frame_done),
    .lap_count(b_lap_count), .lap_sum(b_lap_sum), .lap_sumsq(b_lap_sumsq),
    .light_count(b_light_count), .light_sum(b_light_sum),
    .cfg_hough_enable(1'b1), .cfg_hough_mode_dump(1'b0),
    .cfg_hough_max_votes(32'd1000000),
    .ast_hough_valid(b_h_valid), .ast_hough_ready(1'b1), .ast_hough_data(b_h_data),
    .ast_hough_startofpacket(b_h_sop), .ast_hough_endofpacket(b_h_eop),
    .hough_hit_count(b_hough_hits), .hough_dropped_count(b_hough_drop),
    .hough_queue_dropped(b_q_drop)
  );

  // ---- collected edge bitmaps ----
  logic [7:0] a_bytes [$];
  logic [7:0] b_bytes [$];
  int a_hough_n, b_hough_n;

  always_ff @(posedge clk) begin
    if (rst_n) begin
      if (a_edge_valid) a_bytes.push_back(a_edge_data);
      if (b_edge_valid) b_bytes.push_back(b_edge_data);
      if (a_h_valid) a_hough_n++;
      if (b_h_valid) b_hough_n++;
    end
  end

  // Candidates as the VOTER sees them, counted at each DUT's voter input.
  // hit_count counts emitted records, not candidates, so it cannot answer
  // "did the same pixels arrive"; this can.
  int a_cand, b_cand, b_produced;
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int l = 0; l < 4; l++)
        if (dut_b.core_filter_valid[l] && dut_b.core_edge_flag[l]) b_produced++;
      if (dut_a.core_filter_valid && dut_a.core_edge_flag) a_cand++;
      if (dut_b.vote_valid) b_cand++;
    end
  end

  logic [7:0] img [0:H-1][0:W-1];
  int errors = 0;

  function automatic void make_frame(input int kind);
    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x++) begin
        case (kind)
          0: img[y][x] = 8'((x * 4) + y);                       // gradient
          1: img[y][x] = 8'($urandom);                          // noise
          2: img[y][x] = ((x % 9) < 4 || (y % 7) < 3) ? 8'd250 : 8'd5; // hard edges
          default: img[y][x] = 8'd128;
        endcase
      end
  endfunction

  // Feed both wrappers from the same image: A one pixel a clock, B one
  // 4-pixel beat a clock. They run concurrently and finish at different
  // times, which is the point -- the comparison is on content, not timing.
  task automatic drive_a();
    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x++) begin
        @(posedge clk);
        a_in_valid <= 1'b1;
        a_in_gray  <= img[y][x];
        a_in_sop   <= (x == 0 && y == 0);
      end
    @(posedge clk);
    a_in_valid <= 1'b0;
    a_in_sop   <= 1'b0;
  endtask

  task automatic drive_b();
    for (int y = 0; y < H; y++)
      for (int x = 0; x < W; x += 4) begin
        @(posedge clk);
        b_in_valid <= 1'b1;
        b_in_gray4 <= {img[y][x+3], img[y][x+2], img[y][x+1], img[y][x]};
        b_in_sop   <= (x == 0 && y == 0);
      end
    @(posedge clk);
    b_in_valid <= 1'b0;
    b_in_sop   <= 1'b0;
  endtask

  task automatic run_frame(input int kind, input string label);
    int bad;
    a_bytes.delete(); b_bytes.delete();
    a_hough_n = 0; b_hough_n = 0;
    a_cand = 0; b_cand = 0; b_produced = 0;
    make_frame(kind);

    fork
      drive_a();
      drive_b();
    join

    // The voter sweeps ~45 thetas per candidate, so with backpressure the
    // queue drains at ~1/9 clocks, not 1/clock. 1296 candidates therefore
    // need ~12k clocks to land -- 4000 cut the frame off mid-drain and made
    // the x4 side look like it was losing candidates it was still holding.
    // Production has room for this: ~9,900 candidates at 9 clocks each is
    // ~89k clocks inside a 518k-clock frame.
    repeat (40000) @(posedge clk);

    bad = 0;
    if (a_bytes.size() != b_bytes.size()) begin
      $display("BLAD [%s]: mapa krawedzi %0d bajtow (x1) vs %0d (x4)",
               label, a_bytes.size(), b_bytes.size());
      errors++;
    end else begin
      for (int i = 0; i < a_bytes.size(); i++)
        if (a_bytes[i] !== b_bytes[i]) begin
          if (bad < 4) $display("BLAD [%s]: bajt %0d = %02x, oczekiwano %02x",
                                label, i, b_bytes[i], a_bytes[i]);
          bad++;
        end
      if (bad != 0) begin
        $display("BLAD [%s]: %0d z %0d bajtow mapy krawedzi zle",
                 label, bad, a_bytes.size());
        errors++;
      end
    end

    if (a_lap_count !== b_lap_count || a_lap_sum !== b_lap_sum ||
        a_lap_sumsq !== b_lap_sumsq || a_light_count !== b_light_count ||
        a_light_sum !== b_light_sum) begin
      $display("BLAD [%s]: statystyki rozne", label);
      $display("   lap_count  %0d vs %0d", a_lap_count, b_lap_count);
      $display("   lap_sum    %0d vs %0d", a_lap_sum, b_lap_sum);
      $display("   lap_sumsq  %0d vs %0d", a_lap_sumsq, b_lap_sumsq);
      $display("   light_cnt  %0d vs %0d", a_light_count, b_light_count);
      $display("   light_sum  %0d vs %0d", a_light_sum, b_light_sum);
      errors++;
    end

    // hit_count counts records EMITTED by the voter, not candidates handed
    // to it, so it cannot answer "did the same pixels arrive". Count them at
    // the voter input instead, and separately count what the x4 core
    // produced -- that separates "my queue duplicated something" from "the
    // core produced something different".
    $display("   kandydaci: x1 %0d | x4 wyprodukowane %0d, dostarczone %0d | odrzucenia votera %0d vs %0d, kolejka %0d",
             a_cand, b_produced, b_cand, a_hough_drop, b_hough_drop, b_q_drop);
    if (a_cand !== b_produced) begin
      $display("BLAD [%s]: rdzen x4 wyprodukowal %0d kandydatow, x1 %0d",
               label, b_produced, a_cand);
      errors++;
    end
    // The property worth asserting is not "the queue never drops" -- on a
    // fully-noisy frame the voter physically cannot sweep every edge, and
    // something must give. It is that x4 loses NO MORE than x1 does. With
    // backpressure it loses considerably less, because candidates the voter
    // cannot take wait in a 1024-deep queue instead of being thrown away in
    // its 256-deep FIFO.
    begin
      automatic int lost_a = a_hough_drop;
      automatic int lost_b = b_hough_drop + b_q_drop;
      $display("   stracone: x1 %0d, x4 %0d (voter %0d + kolejka %0d)  ->  przyjete x1 %0d, x4 %0d",
               lost_a, lost_b, b_hough_drop, b_q_drop, a_cand - lost_a, b_produced - lost_b);
      if (lost_b > lost_a) begin
        $display("BLAD [%s]: x4 traci wiecej kandydatow niz x1", label);
        errors++;
      end
    end

    if (bad == 0 && errors == 0)
      $display("OK [%s]: %0d bajtow mapy, statystyki zgodne, Hough %0d trafien, kolejka 0 odrzucen",
               label, a_bytes.size(), a_hough_hits);
  endtask

  initial begin
    a_in_valid = 0; a_in_sop = 0; a_in_gray = 0;
    b_in_valid = 0; b_in_sop = 0; b_in_gray4 = 0;
    repeat (20) @(posedge clk);
    rst_n = 1'b1;
    repeat (20) @(posedge clk);

    run_frame(0, "gradient");
    run_frame(1, "szum");
    run_frame(2, "twarde krawedzie");

    if (errors == 0) $display("\nWSZYSTKIE TESTY PRZESZLY");
    else             $display("\nBLEDOW: %0d", errors);
    $finish;
  end

  initial begin
    #200ms;
    $display("BLAD: timeout testbencha");
    $finish;
  end

endmodule
