// domofon_edge_stream_wrapper_x4 -- the edge stream wrapper around
// domofon_pixel_core_x4, taking a whole 32-bit beat (four pixels) per clock.
//
// Everything downstream of the core is unchanged in shape and mostly
// unchanged in code: the same byte packer feeding the same BRAM edge FIFO
// feeding the same Avalon-ST output. Three things had to change, and only
// the third is interesting.
//
//   1. in_gray4 is a beat, not a pixel.
//   2. The packer takes 0..4 edge bits per clock instead of exactly one.
//   3. The Hough voter still takes ONE pixel per clock, so the four lanes
//      need a queue in front of it.
//
// THE PACKER
//
// filter_valid is a mask, not a flag: the x4 core gates lanes 0 and 1 on the
// first quad of each row (centres -1 and 0 do not exist), so the mask is
// 4'b1100 once per row and 4'b1111 after. The code below does not rely on
// that -- it compacts whatever mask arrives -- because relying on it would
// make the packer silently wrong the day the core's gating changes.
//
// At most ONE byte can complete per clock, and that is what keeps the FIFO
// write side single-ported: the accumulator holds 0..7 bits and gains at
// most 4, so 11 bits is the worst case and only one 8-bit group can fall out
// of it. The leftover (up to 3 bits) becomes the new accumulator.
//
// THE HOUGH QUEUE
//
// The voter consumes one candidate per clock. Four lanes can produce four.
// Sustained, that is unservable -- but it is also not what happens: measured
// on the board, a 1920x1080 frame admits ~10k edge pixels out of ~2M, i.e.
// ~0.5% density, or 0.02 edges per clock at four pixels a clock. The queue
// is not there for the average, it is there for the runs: edges cluster
// along lines, and a horizontal line 200px long delivers 200 candidates in
// 50 clocks while the voter drains 50. 1024 entries covers a run four times
// longer than the frame is wide.
//
// Overflow drops and counts, which is not a new behaviour being introduced:
// the voter already drops (hough_dropped_count) and cfg_max_votes already
// caps admissions well below the edge count. A dropped candidate here is
// indistinguishable, downstream, from one the voter itself refused.
//
// The queue is banked four ways because up to four entries land per clock.
// Entry n lives in bank n[1:0] at address n>>2, so k<=4 consecutive entries
// starting anywhere touch k DIFFERENT banks -- one write port each, which is
// what makes them inferrable as memory instead of registers.
module domofon_edge_stream_wrapper_x4 #(
  parameter int MAX_WIDTH = 1920
) (
  input  logic        clk,
  input  logic        rst_n,

  input  logic [15:0] cfg_width,
  input  logic [15:0] cfg_height,
  input  logic [15:0] cfg_face_x,
  input  logic [15:0] cfg_face_y,
  input  logic [15:0] cfg_face_w,
  input  logic [15:0] cfg_face_h,
  input  logic [15:0] cfg_light_x,
  input  logic [15:0] cfg_light_y,
  input  logic [15:0] cfg_light_w,
  input  logic [15:0] cfg_light_h,
  input  logic [31:0] cfg_edge_threshold,

  input  logic        in_valid,
  output logic        in_ready,
  input  logic [31:0] in_gray4,
  input  logic        in_startofpacket,

  output logic        edge_valid,
  input  logic        edge_ready,
  output logic [7:0]  edge_data,
  output logic        edge_startofpacket,
  output logic        edge_endofpacket,

  output logic        frame_done,
  output logic [31:0] lap_count,
  output logic signed [63:0] lap_sum,
  output logic [63:0] lap_sumsq,
  output logic [31:0] light_count,
  output logic [63:0] light_sum,

  input  logic         cfg_hough_enable,
  input  logic         cfg_hough_mode_dump,
  input  logic [31:0]  cfg_hough_max_votes,
  output logic         ast_hough_valid,
  input  logic         ast_hough_ready,
  output logic [31:0]  ast_hough_data,
  output logic         ast_hough_startofpacket,
  output logic         ast_hough_endofpacket,
  output logic [31:0]  hough_hit_count,
  output logic [31:0]  hough_dropped_count,
  // Candidates the queue below refused because it was full. Separate from
  // the voter's own dropped_count so a full queue cannot be mistaken for the
  // voter refusing votes -- they have different cures.
  output logic [31:0]  hough_queue_dropped
);

  logic accept_beat;
  logic core_ready;
  logic core_gray_valid;
  logic [31:0] core_gray_value4;
  logic [3:0]  core_filter_valid;
  logic [15:0] core_filter_x [4];
  logic [15:0] core_filter_y [4];
  logic [15:0] core_sobel_magnitude [4];
  logic [3:0]  core_edge_flag;
  logic signed [15:0] core_laplacian_value [4];
  logic core_frame_done;

  logic [7:0] pack_data;
  logic [2:0] pack_count;
  logic       pack_sop_pending;

  // Same depth and same reasoning as the 1-pixel wrapper: the producer emits
  // at most one byte per two clocks now (four edge bits a clock) against a
  // measured ~380MB/s drain, so occupancy is still ~0 and the depth only has
  // to cover the gap between DMA descriptors.
  localparam int EDGE_FIFO_DEPTH = 32768;
  localparam int EDGE_FIFO_AW    = $clog2(EDGE_FIFO_DEPTH);

  logic [9:0] efifo_mem [0:EDGE_FIFO_DEPTH-1];
  logic [EDGE_FIFO_AW-1:0] efifo_wr_ptr, efifo_rd_ptr;
  logic [EDGE_FIFO_AW:0]   efifo_count;
  logic efifo_full, efifo_empty;
  logic efifo_push, efifo_rd_en;
  logic [9:0] efifo_din;

  logic byte_complete;
  logic [7:0] byte_data;
  logic byte_eop;

  // Declared here because the packer below uses pipeline_done; it is driven
  // further down, beside the queue whose drain it waits for.
  logic pending_done, pipeline_done;

  assign efifo_full  = (efifo_count >= EDGE_FIFO_DEPTH);
  assign efifo_empty = (efifo_count == 0);

  assign in_ready = core_ready;
  assign accept_beat = in_valid && in_ready;

  domofon_pixel_core_x4 #(
    .MAX_WIDTH(MAX_WIDTH)
  ) core (
    .clk(clk),
    .rst_n(rst_n),
    .cfg_width(cfg_width),
    .cfg_height(cfg_height),
    .cfg_face_x(cfg_face_x),
    .cfg_face_y(cfg_face_y),
    .cfg_face_w(cfg_face_w),
    .cfg_face_h(cfg_face_h),
    .cfg_light_x(cfg_light_x),
    .cfg_light_y(cfg_light_y),
    .cfg_light_w(cfg_light_w),
    .cfg_light_h(cfg_light_h),
    .cfg_edge_threshold(cfg_edge_threshold),
    .frame_start(accept_beat && in_startofpacket),
    .pixel_valid(accept_beat),
    .pixel_gray4(in_gray4),
    .pixel_ready(core_ready),
    .gray_valid(core_gray_valid),
    .gray_value4(core_gray_value4),
    .filter_valid(core_filter_valid),
    .filter_x(core_filter_x),
    .filter_y(core_filter_y),
    .sobel_magnitude(core_sobel_magnitude),
    .edge_flag(core_edge_flag),
    .laplacian_value(core_laplacian_value),
    .frame_done(core_frame_done),
    .lap_count(lap_count),
    .lap_sum(lap_sum),
    .lap_sumsq(lap_sumsq),
    .light_count(light_count),
    .light_sum(light_sum)
  );

  // ------------------------------------------------------------------
  // Lane compaction, shared by the packer and the Hough queue
  // ------------------------------------------------------------------
  // ebits holds the edge flags of the valid lanes, packed down to the low
  // end in lane order; en is how many there are.
  logic [3:0] ebits;
  logic [2:0] en;
  always_comb begin
    ebits = 4'd0;
    en    = 3'd0;
    for (int l = 0; l < 4; l++) begin
      if (core_filter_valid[l]) begin
        ebits[en[1:0]] = core_edge_flag[l];
        en = en + 3'd1;
      end
    end
  end

  // ------------------------------------------------------------------
  // Producer: 0..4 edge bits per clock into the byte accumulator
  // ------------------------------------------------------------------
  logic [11:0] pack_wide;
  logic [3:0]  pack_total;
  always_comb begin
    pack_wide  = {4'd0, pack_data} | ({8'd0, ebits} << pack_count);
    pack_total = {1'b0, pack_count} + {1'b0, en};
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      frame_done <= 1'b0;
      pack_data <= '0;
      pack_count <= '0;
      pack_sop_pending <= 1'b1;
      byte_complete <= 1'b0;
      byte_data <= '0;
      byte_eop <= 1'b0;
    end else begin
      frame_done <= 1'b0;
      byte_complete <= 1'b0;

      if (accept_beat && in_startofpacket) begin
        pack_data <= '0;
        pack_count <= '0;
        pack_sop_pending <= 1'b1;
      end

      if (en != 3'd0) begin
        if (pack_total >= 4'd8) begin
          byte_complete <= 1'b1;
          byte_data <= pack_wide[7:0];
          byte_eop <= core_frame_done;
          pack_sop_pending <= 1'b0;
          // Only the bits past the byte boundary survive.
          pack_data <= {5'd0, pack_wide[10:8]};
          pack_count <= pack_total[2:0];   // == pack_total - 8
        end else if (core_frame_done) begin
          // Frame ends mid-byte: flush what there is.
          byte_complete <= 1'b1;
          byte_data <= pack_wide[7:0];
          byte_eop <= 1'b1;
          pack_sop_pending <= 1'b0;
          pack_data <= '0;
          pack_count <= '0;
        end else begin
          pack_data <= pack_wide[7:0];
          pack_count <= pack_total[2:0];
        end
      end else if (core_frame_done && pack_count != 3'd0) begin
        byte_complete <= 1'b1;
        byte_data <= pack_data;
        byte_eop <= 1'b1;
        pack_sop_pending <= 1'b0;
        pack_data <= '0;
        pack_count <= '0;
      end

      // Not core_frame_done: see pending_done/pipeline_done above. Software
      // reads hough_hit_count after this, so it has to mean "everything has
      // landed", not "the pixels stopped arriving".
      if (pipeline_done) begin
        frame_done <= 1'b1;
      end
    end
  end

  logic byte_sop;
  always_ff @(posedge clk) begin
    if (!rst_n) byte_sop <= 1'b0;
    else        byte_sop <= pack_sop_pending;
  end

  assign efifo_push = byte_complete && !efifo_full;
  assign efifo_din  = {byte_eop, byte_sop, byte_data};

  // ------------------------------------------------------------------
  // Hough candidate queue: up to 4 writes a clock, 1 read
  // ------------------------------------------------------------------
  // Four banks, one write port each, because up to four candidates land per
  // clock. Entry n lives in bank n[1:0] at that bank's own address.
  //
  // EVERY detail below is about getting M20K inference, and the first version
  // got none of it: a combinational read (`always_comb ... hq_dout = bank[ptr]`)
  // and an address computed as `(wr_ptr + j) >> 2` inside the index. Quartus
  // built the whole 1024x32 out of LUTRAM and registers and the fitter asked
  // for 135,087 LUTs on a 93,600-LUT device. The 1-pixel wrapper carries a
  // comment warning about exactly the combinational-read half of this, twelve
  // lines above where I wrote it.
  //
  // So: synchronous read, and each bank keeps its OWN pointers, which are
  // plain up-counters. No arithmetic ever appears inside an array index.
  localparam int HQ_BANK_DEPTH = 256;        // 1024 candidates total
  localparam int HQ_BAW        = $clog2(HQ_BANK_DEPTH);

  // 1024, which is generous on purpose and costs 4 M20K now that the banks
  // actually infer as memory. Production density is ~0.5% -- ~9,900
  // candidates over 518,400 clocks, no contest -- but this intercom runs at
  // night, and a dark high-gain frame is mostly sensor noise, which is mostly
  // edges. The differential bench's noise frame is that case deliberately:
  // 1296 candidates arriving over 384 clocks against a 1/clock drain, so the
  // backlog peaks near 912. Sizing for the pathological frame rather than the
  // typical one is the difference between "drops are impossible" and "drops
  // happen on exactly the nights nobody is watching the logs".
  logic [31:0] hq_m0 [0:HQ_BANK_DEPTH-1];
  logic [31:0] hq_m1 [0:HQ_BANK_DEPTH-1];
  logic [31:0] hq_m2 [0:HQ_BANK_DEPTH-1];
  logic [31:0] hq_m3 [0:HQ_BANK_DEPTH-1];
  logic [HQ_BAW-1:0] wp0, wp1, wp2, wp3;
  logic [HQ_BAW-1:0] rp0, rp1, rp2, rp3;
  logic [31:0] hd0, hd1, hd2, hd3;           // registered head of each bank

  localparam int HQ_DEPTH = 4 * HQ_BANK_DEPTH;
  localparam int HQ_AW    = $clog2(HQ_DEPTH);

  logic [1:0]     hq_wr_sel, hq_rd_sel;      // round-robin position
  logic [HQ_AW:0] hq_count;

  // Candidates from this beat: valid lanes whose edge flag is set, compacted.
  logic [15:0] cand_x [4];
  logic [15:0] cand_y [4];
  logic [2:0]  cand_n;
  always_comb begin
    cand_n = 3'd0;
    for (int l = 0; l < 4; l++) begin
      cand_x[l] = 16'd0;
      cand_y[l] = 16'd0;
    end
    for (int l = 0; l < 4; l++) begin
      if (core_filter_valid[l] && core_edge_flag[l]) begin
        cand_x[cand_n[1:0]] = core_filter_x[l];
        cand_y[cand_n[1:0]] = core_filter_y[l];
        cand_n = cand_n + 3'd1;
      end
    end
  end

  logic [2:0] hq_room;
  always_comb begin
    if (({1'b0, hq_count} + {6'd0, cand_n}) <= (HQ_AW+2)'(HQ_DEPTH))
      hq_room = cand_n;
    else
      hq_room = 3'((HQ_AW+2)'(HQ_DEPTH) - {1'b0, hq_count});
  end

  // Bank b takes the candidate at round-robin position j = (b - wr_sel) mod 4,
  // and only if that position is within this beat's room.
  logic [3:0]  bwr;
  logic [31:0] bdat [4];
  always_comb begin
    for (int b = 0; b < 4; b++) begin
      automatic logic [1:0] j = 2'(b) - hq_wr_sel;
      bwr[b]  = ({1'b0, j} < hq_room);
      bdat[b] = {cand_y[j], cand_x[j]};
    end
  end

  // Pop only when the voter can actually take it. Without this the queue
  // feeds one per clock into a block that consumes one per ~9, and the
  // surplus is dropped INSIDE the voter where this queue's depth cannot help.
  logic hq_pop;
  logic hough_cand_ready;
  assign hq_pop = (hq_count != 0) && hough_cand_ready;

  // Synchronous read of every bank's head, with a write-first bypass: a bank
  // written at the address it is being read from would otherwise hand out the
  // previous frame's word for one clock.
  always_ff @(posedge clk) begin
    if (bwr[0]) hq_m0[wp0] <= bdat[0];
    if (bwr[1]) hq_m1[wp1] <= bdat[1];
    if (bwr[2]) hq_m2[wp2] <= bdat[2];
    if (bwr[3]) hq_m3[wp3] <= bdat[3];
    hd0 <= (bwr[0] && wp0 == rp0) ? bdat[0] : hq_m0[rp0];
    hd1 <= (bwr[1] && wp1 == rp1) ? bdat[1] : hq_m1[rp1];
    hd2 <= (bwr[2] && wp2 == rp2) ? bdat[2] : hq_m2[rp2];
    hd3 <= (bwr[3] && wp3 == rp3) ? bdat[3] : hq_m3[rp3];
  end

  logic [31:0] hq_dout;
  always_comb begin
    unique case (hq_rd_sel)
      2'd0:    hq_dout = hd0;
      2'd1:    hq_dout = hd1;
      2'd2:    hq_dout = hd2;
      default: hq_dout = hd3;
    endcase
  end

  logic        vote_valid;
  logic [15:0] vote_x, vote_y;

  // The frame is not over for the Hough path when the CORE says it is.
  //
  // At one pixel a clock the voter consumed candidates as fast as they were
  // produced, so frame_done and the last candidate coincided. At four a
  // clock the frame arrives 4x faster than the queue drains, so core_frame_
  // done fires with hundreds still queued -- the voter closed the frame and
  // threw the rest away. Measured by the differential bench before this
  // existed: 3411 hits against 45 on a noise frame.
  //
  // So hold frame_done until the queue is empty AND the last candidate has
  // left the output register. The wrapper's own frame_done output is held
  // the same way: hough_hit_count is read by software after frame_done, and
  // reporting done while votes are still in flight would just move the race
  // into the host.
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pending_done  <= 1'b0;
      pipeline_done <= 1'b0;
    end else begin
      pipeline_done <= 1'b0;
      if (core_frame_done) pending_done <= 1'b1;
      if ((core_frame_done || pending_done) && (hq_count == 0) && !hq_pop && !vote_valid) begin
        pending_done  <= 1'b0;
        pipeline_done <= 1'b1;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      wp0 <= '0; wp1 <= '0; wp2 <= '0; wp3 <= '0;
      rp0 <= '0; rp1 <= '0; rp2 <= '0; rp3 <= '0;
      hq_wr_sel <= 2'd0;
      hq_rd_sel <= 2'd0;
      hq_count  <= '0;
      hough_queue_dropped <= 32'd0;
      vote_valid <= 1'b0;
      vote_x <= 16'd0;
      vote_y <= 16'd0;
    end else if (accept_beat && in_startofpacket) begin
      // A new frame abandons whatever the last one left queued; the voter is
      // resetting its own state on the same edge, so carrying candidates
      // across would attribute them to the wrong frame.
      wp0 <= '0; wp1 <= '0; wp2 <= '0; wp3 <= '0;
      rp0 <= '0; rp1 <= '0; rp2 <= '0; rp3 <= '0;
      hq_wr_sel <= 2'd0;
      hq_rd_sel <= 2'd0;
      hq_count  <= '0;
      // NOT zero: whatever the previous frame left queued is being thrown
      // away right here, and counting it is the difference between a
      // measurable loss and an invisible one. ~26k votes a frame went
      // missing this way and showed up in no counter at all -- admitted fell
      // from 28,770 to 2,829 while dropped went DOWN, which is exactly the
      // signature of loss that nothing is counting.
      hough_queue_dropped <= 32'(hq_count);
      vote_valid <= 1'b0;
    end else begin
      // Each pointer is a plain up-counter -- that is the whole reason the
      // banks infer as M20K.
      if (bwr[0]) wp0 <= wp0 + 1'b1;
      if (bwr[1]) wp1 <= wp1 + 1'b1;
      if (bwr[2]) wp2 <= wp2 + 1'b1;
      if (bwr[3]) wp3 <= wp3 + 1'b1;
      hq_wr_sel <= hq_wr_sel + 2'(hq_room);

      if (hq_pop) begin
        unique case (hq_rd_sel)
          2'd0:    rp0 <= rp0 + 1'b1;
          2'd1:    rp1 <= rp1 + 1'b1;
          2'd2:    rp2 <= rp2 + 1'b1;
          default: rp3 <= rp3 + 1'b1;
        endcase
        hq_rd_sel <= hq_rd_sel + 2'd1;
      end

      hq_count <= hq_count + (HQ_AW+1)'(hq_room) - (HQ_AW+1)'(hq_pop ? 1 : 0);
      if (cand_n != hq_room)
        hough_queue_dropped <= hough_queue_dropped + 32'(cand_n - hq_room);

      vote_valid <= hq_pop;
      vote_x <= hq_dout[15:0];
      vote_y <= hq_dout[31:16];
    end
  end

  // The voter sees a stream of pure edge candidates: everything it is handed
  // already passed the threshold, so edge_flag is tied high and filter_valid
  // is the queue's own valid.
  domofon_hough_voter hough_voter (
    .clk(clk),
    .rst_n(rst_n),
    .frame_start(accept_beat && in_startofpacket),
    .frame_done(pipeline_done),
    .cfg_enable(cfg_hough_enable),
    .cfg_mode_dump(cfg_hough_mode_dump),
    .cfg_max_votes(cfg_hough_max_votes),
    .filter_x(vote_x),
    .filter_y(vote_y),
    .edge_flag(1'b1),
    .filter_valid(vote_valid),
    .ast_hough_valid(ast_hough_valid),
    .ast_hough_ready(ast_hough_ready),
    .ast_hough_data(ast_hough_data),
    .ast_hough_startofpacket(ast_hough_startofpacket),
    .ast_hough_endofpacket(ast_hough_endofpacket),
    .hit_count(hough_hit_count),
    .dropped_count(hough_dropped_count),
    .cand_ready(hough_cand_ready)
  );

  // ------------------------------------------------------------------
  // Consumer: unchanged from the 1-pixel wrapper
  // ------------------------------------------------------------------
  assign efifo_rd_en = !efifo_empty && (!edge_valid || edge_ready);

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      efifo_wr_ptr <= '0;
      efifo_rd_ptr <= '0;
      efifo_count  <= '0;
      edge_valid <= 1'b0;
      edge_data <= '0;
      edge_startofpacket <= 1'b0;
      edge_endofpacket <= 1'b0;
    end else begin
      if (efifo_push) begin
        efifo_mem[efifo_wr_ptr] <= efifo_din;
        efifo_wr_ptr <= efifo_wr_ptr + 1'b1;
      end

      if (efifo_rd_en) begin
        edge_valid <= 1'b1;
        {edge_endofpacket, edge_startofpacket, edge_data} <= efifo_mem[efifo_rd_ptr];
        efifo_rd_ptr <= efifo_rd_ptr + 1'b1;
      end else if (edge_valid && edge_ready) begin
        edge_valid <= 1'b0;
        edge_startofpacket <= 1'b0;
        edge_endofpacket <= 1'b0;
      end

      case ({efifo_push, efifo_rd_en})
        2'b10:   efifo_count <= efifo_count + 1'b1;
        2'b01:   efifo_count <= efifo_count - 1'b1;
        default: efifo_count <= efifo_count;
      endcase
    end
  end
endmodule
