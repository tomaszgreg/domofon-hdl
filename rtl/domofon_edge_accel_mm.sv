`timescale 1ns/1ps

module domofon_edge_accel_mm #(
  parameter int MAX_WIDTH = 2048,
  // Geometry the input pre-processor is compiled for. Buffer depths and the
  // address split come out of it, so a FRAME_SIZE that disagrees stops the
  // block rather than having it compute something plausible at the wrong
  // size. Parameters rather than literals so a testbench can drive a whole
  // frame through this module in a few thousand cycles instead of three
  // million -- the gating between the pre-processor and the pixel core is the
  // one seam neither block's own bench can see.
  parameter int PREPROC_W = 1920,
  parameter int PREPROC_H = 1080
) (
  input  logic        clk,
  input  logic        rst_n,

  input  logic [5:0]  avs_address,
  input  logic        avs_read,
  input  logic        avs_write,
  input  logic [31:0] avs_writedata,
  output logic [31:0] avs_readdata,
  output logic        avs_waitrequest,

  input  logic        ast_in_valid,
  output logic        ast_in_ready,
  input  logic [31:0] ast_in_data,
  input  logic        ast_in_startofpacket,
  input  logic        ast_in_endofpacket,
  // Required only so Platform Designer's width adapter can convert a wider
  // dma_read.st_source (which has "empty" once its DATA_WIDTH exceeds
  // symbolsPerBeat*8 here) down to this interface's fixed 32-bit/1-pixel
  // beats -- see create_dma_subsystem.tcl. Every frame width/height this
  // driver is configured for makes width*height*4 a multiple of the widest
  // dma_read beat in bytes, so the last beat is never partial in practice;
  // deliberately unused below.
  input  logic [1:0]  ast_in_empty,

  output logic        ast_edge_valid,
  input  logic        ast_edge_ready,
  output logic [7:0]  ast_edge_data,
  output logic        ast_edge_startofpacket,
  output logic        ast_edge_endofpacket,

  output logic        ast_hough_valid,
  input  logic        ast_hough_ready,
  output logic [31:0] ast_hough_data,
  output logic        ast_hough_startofpacket,
  output logic        ast_hough_endofpacket,
  output logic [1:0]  ast_hough_empty, // always 0: hit words are always full 32-bit, never partial

  // CNN engine control conduit (to golden_top; the engine + its AXI
  // adapter live there on the LPDDR4B axi4 clock). Everything here is
  // either quasi-static (bases, levels: written before use) or a
  // toggle-sequence handshake (seq bits flip once per command; the
  // golden_top side 2FF-synchronizes and edge-detects). Never pulse-based
  // -- this conduit crosses clk_100 -> axi4_clk.
  output logic        cnn_mem_owner,     // 0=lpddr4b bringup master, 1=cnn
  output logic        cnn_start_seq,
  output logic [31:0] cnn_blob_base,
  output logic [31:0] cnn_bufa,
  output logic [31:0] cnn_bufb,
  output logic [31:0] cnn_bufin,
  output logic [31:0] cnn_bufout,
  output logic [31:0] cnn_mem_addr,
  output logic [31:0] cnn_mem_wdata,
  output logic        cnn_mem_wseq,
  output logic        cnn_mem_rseq,
  output logic        cnn_mem_flush_seq,
  // Soft reset toward domofon_cnn_top, a level this module pulses. CONTROL
  // bit 8, and the low bits are all poisoned: bit 2 meant bgr_order, bit 3
  // meant "gray input", and both are retired. It was on bit 3 for exactly
  // one commit, until tb_domofon_edge_accel_gray hung -- its configure()
  // still sets bit 3 for gray mode, so every configuration was silently
  // resetting the accelerator. Images and bootloaders are archived
  // separately and paired freely (GHRD/scripts/fpgaimg.sh), so a binary that
  // predates the v2 pixel pipeline is a combination that will happen; bit 8
  // was never assigned anything.
  output logic        cnn_soft_rst,
  input  logic        cnn_busy,
  input  logic        cnn_done,
  input  logic [5:0]  cnn_layer,
  input  logic [31:0] cnn_mem_rdata,
  input  logic        cnn_mem_rack_seq,
  input  logic [31:0] cnn_words_count,

  // Detector input pre-processor conduit. The block itself lives here because
  // it taps the pixel stream, which is clk_100; its output crosses to the
  // LPDDR4B clock in golden_top, where domofon_cnn_preproc_writer and its CDC
  // sit -- the same split every other axi4-side thing in this module uses,
  // because there is no clk_axi in here to cross on.
  // Only what golden_top actually consumes leaves this module: the enable and
  // the quantisation-table writes are used solely in here, so they stay
  // internal rather than becoming conduit ports nothing drives or reads.
  output logic [31:0] preproc_base,
  output logic [31:0] preproc_m_data,
  output logic        preproc_m_valid,
  input  logic        preproc_m_ready,
  output logic        preproc_m_sop,
  input  logic        preproc_wr_drained,

  output logic        irq
);
  assign ast_hough_empty = 2'b00;

  // Result-burst FSM state. Lives in this module's clock domain (the accel
  // clock), so cnn_mem_rack_seq -- which is produced on the LPDDR4B axi4
  // clock -- must be synchronized before an FSM may look at it. The CSR
  // path gets away with reading it raw because software polls it; hardware
  // does not.
  // cnn_mem_addr and cnn_mem_rseq have two writers now -- the CSR path and
  // the burst FSM -- so each keeps its own register and the port is the
  // combination. The rseq case is why this is an XOR rather than a mux: the
  // conduit's protocol is "the far side edge-detects a toggle", so two
  // independent togglers compose exactly, with no arbitration and no risk of
  // one side's flip being swallowed by the other's.
  // The cnn_ prefix on these four is load-bearing, not decorative: the
  // GHRD's ghrd_timing.sdc cuts this module's crossing into u_cnn_top with
  // a name pattern, and a register that misses the pattern gets timed as a
  // real 100MHz -> 310MHz path. Naming them csr_/dma_ cost one build and
  // 726 failing endpoints at -7.46ns.
  logic [31:0] cnn_csr_mem_addr;
  logic        cnn_csr_mem_rseq;
  logic [31:0] cnn_dma_mem_addr;
  logic        cnn_dma_mem_rseq;

  logic [31:0] cnn_up_count;
  logic [31:0] cnn_up_addr;
  logic [31:0] cnn_up_left;
  logic [31:0] cnn_up_wdata;
  logic        cnn_up_busy;
  logic        cnn_up_wseq;
  logic [1:0]  cnn_up_state;
  logic [2:0]  wcnt_sync;
  logic        wcnt_ref;
  logic [31:0] cnn_csr_mem_wdata;
  logic        cnn_csr_mem_wseq;

  localparam logic [1:0] UP_IDLE  = 2'd0;
  localparam logic [1:0] UP_FETCH = 2'd1;
  localparam logic [1:0] UP_SEND  = 2'd2;
  localparam logic [1:0] UP_WAIT  = 2'd3;

  logic [31:0] cnn_dma_group;
  logic [31:0] cnn_dma_stride;
  logic [31:0] cnn_dma_in_group;

  logic [31:0] cnn_dma_count;
  logic [31:0] cnn_dma_left;
  logic [31:0] cnn_dma_word;
  logic        cnn_dma_busy;
  logic [1:0]  cnn_dma_state;
  logic [2:0]  rack_sync;
  logic        rack_seen;
  logic        dma_valid_r;
  logic        dma_sop_r;

  localparam logic [1:0] DMA_IDLE = 2'd0;
  localparam logic [1:0] DMA_REQ  = 2'd1;
  localparam logic [1:0] DMA_WAIT = 2'd2;
  localparam logic [1:0] DMA_PUSH = 2'd3;


  localparam logic [5:0] ADDR_CONTROL        = 6'h00;
  localparam logic [5:0] ADDR_STATUS         = 6'h01;
  localparam logic [5:0] ADDR_FRAME_SIZE     = 6'h02;
  localparam logic [5:0] ADDR_FACE_ROI_XY    = 6'h03;
  localparam logic [5:0] ADDR_FACE_ROI_WH    = 6'h04;
  localparam logic [5:0] ADDR_LIGHT_ROI_XY   = 6'h05;
  localparam logic [5:0] ADDR_LIGHT_ROI_WH   = 6'h06;
  localparam logic [5:0] ADDR_EDGE_THRESHOLD = 6'h07;
  localparam logic [5:0] ADDR_SRC_ADDR_LO    = 6'h08;
  localparam logic [5:0] ADDR_SRC_ADDR_HI    = 6'h09;
  localparam logic [5:0] ADDR_EDGE_ADDR_LO   = 6'h0a;
  localparam logic [5:0] ADDR_EDGE_ADDR_HI   = 6'h0b;
  localparam logic [5:0] ADDR_GRAY_ADDR_LO   = 6'h0c;
  localparam logic [5:0] ADDR_GRAY_ADDR_HI   = 6'h0d;
  localparam logic [5:0] ADDR_SRC_STRIDE     = 6'h0e;
  localparam logic [5:0] ADDR_EDGE_STRIDE    = 6'h0f;
  localparam logic [5:0] ADDR_LAP_COUNT      = 6'h10;
  localparam logic [5:0] ADDR_LAP_SUM_LO     = 6'h12;
  localparam logic [5:0] ADDR_LAP_SUM_HI     = 6'h13;
  localparam logic [5:0] ADDR_LAP_SUMSQ_LO   = 6'h14;
  localparam logic [5:0] ADDR_LAP_SUMSQ_HI   = 6'h15;
  localparam logic [5:0] ADDR_LIGHT_COUNT    = 6'h16;
  localparam logic [5:0] ADDR_LIGHT_SUM_LO   = 6'h18;
  localparam logic [5:0] ADDR_LIGHT_SUM_HI   = 6'h19;
  // Diagnostic only: free-running counter of clk cycles since reset,
  // completely independent of control_enable/frame state. Two HPS-side
  // reads separated by a known wall-clock delay give the true clk
  // frequency directly (delta_counter / delta_seconds), without trusting
  // TimeQuest (which only proves the netlist WOULD meet timing if the
  // clock really is what Quartus was told to assume) or the Terasic
  // documentation's claimed default oscillator frequency.
  localparam logic [5:0] ADDR_CYCLE_COUNTER  = 6'h1a;
  // Diagnostic only: isolate pure pixel-intake duration (dma_read feeding
  // ast_in_*) from everything downstream (accel processing, edge_out,
  // dma_write). FRAME_START_CYCLE latches cycle_counter on the first
  // accepted pixel of a frame; LAST_PIXEL_CYCLE latches it on every
  // accepted pixel, so its final value after the frame is the cycle the
  // *last* pixel was accepted. (last-start)/clk_freq is how long dma_read
  // alone took to deliver the frame, with zero accel/edge_out/dma_write
  // involvement in that number.
  localparam logic [5:0] ADDR_FRAME_START_CYCLE = 6'h1b;
  localparam logic [5:0] ADDR_LAST_PIXEL_CYCLE  = 6'h1c;
  // Hough voting (domofon_hough_voter): HOUGH_CONTROL bit0 gates voting
  // live (domofon_hough_voter samples cfg_enable continuously, not just
  // at frame_start -- set it before frame_start for well-defined
  // whole-frame coverage). HOUGH_MAX_VOTES caps edge-pixels-processed per
  // frame (worst-case latency bound, see domofon_hough_voter.sv).
  // HIT_COUNT/DROPPED_COUNT are read-only snapshots of the voter's own
  // free-running counters, valid once frame_done has fired.
  localparam logic [5:0] ADDR_HOUGH_CONTROL       = 6'h1d;
  localparam logic [5:0] ADDR_HOUGH_MAX_VOTES     = 6'h1e;
  localparam logic [5:0] ADDR_HOUGH_HIT_COUNT     = 6'h1f;
  localparam logic [5:0] ADDR_HOUGH_DROPPED_COUNT = 6'h20;
  // CNN engine (domofon_cnn_engine in golden_top, docs/cnn_engine_format.md).
  // CNN_CTRL: bit0 W1P start (flips cnn_start_seq), bit1 mem_owner level.
  // CNN_STATUS (RO): [0] busy, [1] done, [7:2] layer, [8] mem_rack_seq.
  // Trickle memory access (HPS <-> LPDDR4B through the engine's port):
  // write: set MEM_ADDR once, then repeat { write MEM_WDATA } -- each
  //   WDATA write flips cnn_mem_wseq and auto-increments MEM_ADDR by 4;
  //   the golden_top loader stages 8 words and issues a 32B strobed write
  //   on the 8th (or on CMD.flush for a partial tail).
  // read: set MEM_ADDR, write CMD.bit0 (flips rseq), poll STATUS.rack_seq
  //   toggle, read MEM_RDATA. CNN_WORDS counts accepted trickle words for
  //   end-of-transfer verification (CDC pacing is safe by construction --
  //   LW-bridge write spacing >> 2FF sync -- but verify, don't trust).
  localparam logic [5:0] ADDR_CNN_CTRL     = 6'h21;
  localparam logic [5:0] ADDR_CNN_STATUS   = 6'h22;
  localparam logic [5:0] ADDR_CNN_BLOB     = 6'h23;
  localparam logic [5:0] ADDR_CNN_BUFA     = 6'h24;
  localparam logic [5:0] ADDR_CNN_BUFB     = 6'h25;
  localparam logic [5:0] ADDR_CNN_BUFIN    = 6'h26;
  localparam logic [5:0] ADDR_CNN_BUFOUT   = 6'h27;
  localparam logic [5:0] ADDR_CNN_MEM_ADDR = 6'h28;
  localparam logic [5:0] ADDR_CNN_MEM_WDATA= 6'h29;
  localparam logic [5:0] ADDR_CNN_MEM_CMD  = 6'h2a;
  localparam logic [5:0] ADDR_CNN_MEM_RDATA= 6'h2b;
  localparam logic [5:0] ADDR_CNN_WORDS    = 6'h2c;

  // Result burst: stream a block of CNN memory out through hough_out into
  // dma_hough_write, instead of the host fetching it a word at a time.
  //
  // The trickle path costs one full host CSR round trip per 32-bit word
  // (measured 2950 ns), which puts YuNet's 12 detection heads at ~30ms --
  // more than the 49ms inference itself, and the reason the engine has not
  // been worth using for detection. The same words fetched by an FSM on
  // this side cost one cnn_mem read round trip each and leave through a
  // path that already exists: this module owns both cnn_mem_* and the
  // hough_out source feeding dma_hough_write, so no new master, no new
  // stream, and no Platform Designer regeneration is involved.
  //
  // MEM_ADDR is reused as the source pointer (the FSM advances it exactly
  // as the trickle path's own auto-increment does), so a burst is: set
  // MEM_ADDR, set DMA_COUNT, arm dma_hough_write, write DMA_CTRL[0].
  localparam logic [5:0] ADDR_CNN_DMA_COUNT = 6'h2f;
  localparam logic [5:0] ADDR_CNN_DMA_CTRL  = 6'h30;

  // Upload burst: the mirror of the result burst, in the other direction.
  // The host arms dma_read with the payload exactly as it does for a frame;
  // the words arrive on this module's existing pixel stream and go straight
  // into the CNN memory port instead of the pixel core.
  //
  // Measured, this is the bigger of the two halves by an order of magnitude:
  // the CSR trickle writes at 412 ns/word, which for YuNet's 0.94MB compact
  // input is ~97ms -- against ~7ms for reading its results back. Optimising
  // the readback first was the wrong end, and only measuring said so.
  // Strided readback: fetch GROUP consecutive words, then skip STRIDE bytes.
  //
  // The detector's heads are stored NHWC with each pixel padded to a 32-byte
  // tile, and they use 1, 4 or 10 of those channels. A classification head
  // is therefore 31/32 padding, and reading it contiguously spends 7.5ms
  // fetching 122KB to use 3.8KB of it. With GROUP/STRIDE the same head costs
  // 960 reads instead of 30720.
  //
  // GROUP=0 or STRIDE=0 means "contiguous", so an existing caller that sets
  // neither behaves exactly as before.
  localparam logic [5:0] ADDR_CNN_DMA_GROUP  = 6'h33;
  localparam logic [5:0] ADDR_CNN_DMA_STRIDE = 6'h34;

  localparam logic [5:0] ADDR_CNN_UP_COUNT = 6'h31;
  localparam logic [5:0] ADDR_CNN_UP_CTRL  = 6'h32;

  // ------------------------------------------------------------------
  // Build identity / capability advertisement (read-only)
  // ------------------------------------------------------------------
  // Added 2026-07-26 after a power-cycle silently reverted the board to a
  // QSPI bitstream predating the FPGA-side im2col expander while the
  // software kept calling CNNInferCompact. The engine has no way to say
  // "I cannot do that", so it happily produced 128 garbage values with
  // err == nil, the software fallback to CPU SFace never fired, and face
  // recognition degraded to noise instead of degrading cleanly. There was
  // also no way to ask the running fabric what it was -- identifying the
  // loaded bitstream had to be inferred from uptime and timing numbers.
  //
  // ADDR_FPGA_ID reads {magic, iface_version}: the magic proves a real
  // domofon bitstream answered (rather than a floating bus or a foreign
  // design), the version covers BREAKING CSR-layout changes only.
  //
  // ADDR_FPGA_CAPS advertises optional engine features. Adding a feature
  // sets a new bit and does NOT bump IFACE_VERSION -- old software keeps
  // working, new software tests the bit it needs. Bump IFACE_VERSION only
  // when an existing register's meaning or address changes.
  //
  // MAINTENANCE RULE: these are hand-maintained constants. Set a CAP bit
  // in the SAME commit that adds the feature it describes, or the register
  // becomes a lie that is worse than having no register at all.
  // Pre-processor, first free words past the CNN block (see
  // docs/register_map.md). avs_address is 6 bits, so 0x35..0x38 fits.
  localparam logic [5:0] ADDR_PREPROC_CTRL   = 6'h35;  // 0xd4
  localparam logic [5:0] ADDR_PREPROC_BASE   = 6'h36;  // 0xd8
  localparam logic [5:0] ADDR_PREPROC_LUT    = 6'h37;  // 0xdc
  localparam logic [5:0] ADDR_PREPROC_STATUS = 6'h38;  // 0xe0
  // Candidates the x4 wrapper's Hough queue refused. Kept separate from
  // HOUGH_DROPPED_COUNT because the two have different cures: the voter's
  // own drops mean its FIFO or the vote budget, this one means four lanes
  // outran a one-per-clock drain.
  localparam logic [5:0] ADDR_HOUGH_QUEUE_DROPPED = 6'h39;  // 0xe4

  localparam logic [5:0]  ADDR_FPGA_ID   = 6'h2d;
  localparam logic [5:0]  ADDR_FPGA_CAPS = 6'h2e;

  localparam logic [15:0] FPGA_ID_MAGIC     = 16'hD0F0;  // "domofon FPGA"
  // v2 (2026-08-04): the pixel stream is one Y byte per pixel, four pixels
  // per 32-bit beat. v1 took 4 bytes per pixel (BGRx). A v1 host against a
  // v2 fabric would send four times the beats and get a garbled frame, so
  // this is exactly the "existing register's meaning changed" case the rule
  // above reserves a version bump for.
  localparam logic [15:0] FPGA_IFACE_VERSION = 16'd2;

  // capability bits (ADDR_FPGA_CAPS)
  localparam int CAP_BIT_CNN_ENGINE   = 0;  // CNN engine + its CSRs present
  localparam int CAP_BIT_CNN_IM2COL   = 1;  // cfg_bufin[0] triggers FPGA-side
                                            // 3x3 im2col expansion of a compact
                                            // 4B/pixel upload (CNNInferCompact)
  localparam int CAP_BIT_CNN_RAW_FC   = 2;  // raw i32 FC drain path
  localparam int CAP_BIT_HOUGH_GEN2   = 3;  // BRAM-accumulator Hough voter
  localparam int CAP_BIT_CNN_RESULT_DMA = 4;  // ADDR_CNN_DMA_* burst readback
  localparam int CAP_BIT_CNN_UPLOAD_DMA = 5;  // ADDR_CNN_UP_* burst upload
  localparam int CAP_BIT_CNN_DMA_STRIDE = 6;  // ADDR_CNN_DMA_GROUP/STRIDE
  localparam int CAP_BIT_CNN_EXPAND_ANY = 7;  // im2col pre-pass reads its
                                              // geometry from the blob
  localparam int CAP_BIT_PREPROC        = 8;  // ADDR_PREPROC_*: I420 -> BGR,
                                              // 3:1 area reduction and int8
                                              // quantisation in fabric
  // Both added 2026-08-15 and both are CAP bits rather than an IFACE_VERSION
  // bump, per the rule above: neither changes an existing register's meaning
  // or address, so an old host runs against this fabric unchanged. The bump
  // would only make every existing host refuse a bitstream it is compatible
  // with.
  //
  // The direction that DOES need guarding is the other one -- a new driver
  // against an old fabric writes CONTROL bit 8 and reads 0xe4, and both are
  // silently nothing there. That is exactly what testing the bit prevents.
  localparam int CAP_BIT_SOFT_RESET     = 9;  // CONTROL bit8 quiesces the CNN
                                              // engine (drain, then reset both
                                              // its clock domains)
  localparam int CAP_BIT_HOUGH_QUEUE    = 10; // ADDR_HOUGH_QUEUE_DROPPED and
                                              // the pre-voter candidate queue
                                              // of the 4 px/clock wrapper

  localparam logic [31:0] FPGA_CAPS =
        (32'd1 << CAP_BIT_CNN_ENGINE)
      | (32'd1 << CAP_BIT_CNN_IM2COL)
      | (32'd1 << CAP_BIT_CNN_RAW_FC)
      | (32'd1 << CAP_BIT_HOUGH_GEN2)
      | (32'd1 << CAP_BIT_CNN_RESULT_DMA)
      | (32'd1 << CAP_BIT_CNN_UPLOAD_DMA)
      | (32'd1 << CAP_BIT_CNN_DMA_STRIDE)
      | (32'd1 << CAP_BIT_CNN_EXPAND_ANY)
      | (32'd1 << CAP_BIT_PREPROC)
      | (32'd1 << CAP_BIT_SOFT_RESET)
      | (32'd1 << CAP_BIT_HOUGH_QUEUE);

  wire cnn_dma_start = avs_write && (avs_address == ADDR_CNN_DMA_CTRL) && avs_writedata[0];
  wire rack_edge = rack_sync[2] ^ rack_sync[1];

  localparam int MAX_WIDTH_LIMIT = (MAX_WIDTH > 65535) ? 65535 : MAX_WIDTH;

  logic [31:0] cycle_counter;
  logic [31:0] frame_start_cycle;
  logic [31:0] last_pixel_cycle;

  logic        cfg_hough_enable;

  logic        cfg_hough_mode_dump; // HOUGH_CONTROL bit1: 0=hit-record stream, 1=accumulator dump
  logic [31:0] cfg_hough_max_votes;
  logic [31:0] hough_hit_count;
  logic [31:0] hough_dropped_count;
  logic [31:0] hough_queue_dropped;

  logic        control_enable;
  logic        control_irq_enable;
  // Pulse width for cnn_soft_rst. domofon_cnn_top samples it with a 2FF
  // synchroniser on clk_axi (310MHz) and needs a rising edge; one clk_100
  // cycle is already 3.1 clk_axi cycles, so 16 is margin, not a requirement.
  logic [4:0]  soft_rst_cnt;
  logic        status_busy;
  logic        status_done;
  logic        status_error;

  logic [15:0] cfg_width;
  logic [15:0] cfg_height;
  logic [15:0] cfg_face_x;
  logic [15:0] cfg_face_y;
  logic [15:0] cfg_face_w;
  logic [15:0] cfg_face_h;
  logic [15:0] cfg_light_x;
  logic [15:0] cfg_light_y;
  logic [15:0] cfg_light_w;
  logic [15:0] cfg_light_h;
  // [15:0] = staly prog Sobela, [31:16] = przyrost progu na jednostke
  // luminancji w 1/256. Gorna polowa byla dotad odrzucana, wiec zero w niej
  // odtwarza dokladnie dawne zachowanie.
  logic [31:0] cfg_edge_threshold;
  wire preproc_luma_beat, preproc_s_ready;

  // ---- detector input pre-processor -----------------------------------
  logic        preproc_en_r;
  logic [31:0] preproc_base_r;
  logic [11:0] preproc_lut_ptr;
  logic        preproc_lut_wr;
  logic [7:0]  preproc_lut_byte;
  wire         preproc_busy_w;
  wire         preproc_enable;
  wire         preproc_lut_we;
  wire [11:0]  preproc_lut_addr;
  wire [7:0]   preproc_lut_data;

  // The block is compiled for one frame geometry -- buffer depths and the
  // address split come out of it -- so a different FRAME_SIZE must stop it
  // rather than have it compute something plausible and wrong.
  wire preproc_geom_ok = (cfg_width == 16'(PREPROC_W)) && (cfg_height == 16'(PREPROC_H));
  assign preproc_enable   = preproc_en_r && preproc_geom_ok;
  assign preproc_base     = preproc_base_r;
  // One entry per write, auto-incrementing. Four packed into a word would
  // have to be spread over four clocks, which means either stalling the bus
  // or assuming the host cannot write faster than that -- for 2296 entries
  // once at startup, neither is worth it.
  assign preproc_lut_we   = preproc_lut_wr;
  assign preproc_lut_addr = preproc_lut_ptr;
  assign preproc_lut_data = preproc_lut_byte;



  logic [63:0] src_addr;
  logic [63:0] edge_addr;
  logic [63:0] gray_addr;
  logic [31:0] src_stride;
  logic [31:0] edge_stride;

  logic        stream_in_valid;
  logic        stream_in_ready;
  logic        frame_done;
  logic [31:0] lap_count;
  logic signed [63:0] lap_sum;
  logic [63:0] lap_sumsq;
  logic [31:0] light_count;
  logic [63:0] light_sum;

  // Statistics reach the CSR readdata mux through a latch, not straight from
  // the pixel core. The core's accumulators were the system clock's critical
  // path: 2026-08-17, at a 110MHz target, the worst setup path in the whole
  // clk_100 domain was s1_lapsq[1][3] -> av_readdata_pre[16] with ELEVEN
  // logic levels and 0.001ns of slack -- one picosecond. The fitter retimes
  // (see golden_top.fit.retime.rpt), so the 64-bit accumulate adder ends up
  // combinationally in front of the mux and the launch register is the
  // per-lane partial, not lap_sumsq itself. A register right at the mux gives
  // that boundary back.
  //
  // Latched on frame_done rather than every cycle, for three reasons. The
  // values are only meaningful then anyway (see the "valid once frame_done
  // has fired" note above). Latching a cycle later than the final accumulate
  // would hand software the value from before it. And software reads each
  // 64-bit statistic as two 32-bit transactions, so freezing them removes any
  // chance of the halves coming from different frames -- today that cannot
  // happen because the accumulators stand still after the frame, but it stops
  // being something the next change has to remember.
  logic [31:0] stat_lap_count_r,   stat_light_count_r;
  logic signed [63:0] stat_lap_sum_r;
  logic [63:0] stat_lap_sumsq_r,   stat_light_sum_r;

  logic config_valid;
  logic frame_start_accept;

  assign avs_waitrequest = 1'b0;
  assign config_valid = (cfg_width != 16'd0) &&
                        (cfg_height != 16'd0) &&
                        (cfg_width <= MAX_WIDTH_LIMIT);

  // The pixel pipeline takes the decoder's Y plane: one byte per pixel, so a
  // 32-bit beat carries FOUR pixels. This replaced a 4 bytes/pixel BGRx feed
  // whose three colour bytes always held the same value -- the host built
  // them with `v|v<<8|v<<16` and the fabric ran rgb_to_gray to get v back.
  // A FullHD frame is 2.07MB instead of 8.29MB, and the CPU no longer pays
  // for videoconvert (YUV->BGR) plus CvtColor (BGR->GRAY), measured at
  // 3.7ms per frame for the second one alone.
  //
  // There is no colour mode: nothing needed one. Sobel, the laplacian
  // sharpness sum and the light-ROI mean are all gray-domain, and for HD
  // content rgb_to_gray was applying BT.601 weights to BT.709 luma anyway.
  // The CSR interface version is bumped to 2 so a mismatched host fails
  // loudly instead of feeding four pixels where one is expected.
  //
  // NOTE: the decoder's Y is studio range (16-235). The host must scale the
  // edge threshold and the light-ROI mean accordingly -- both are one
  // number per frame, so neither costs a pass over the pixels.
  // The pre-processor's frame start is the STREAM's, not the pixel core's.
  //
  // frame_start_accept below is qualified by stream_in_valid, which is
  // qualified by luma_beat -- and luma_beat is low until the pre-processor
  // reaches ST_Y, which it only does after a frame start. Feeding it that
  // signal is a deadlock the block can never leave: it would sit in ST_IDLE
  // holding luma_beat low, so no beat would ever be a start, so it would stay
  // in ST_IDLE. The first beat of an I420 frame is chroma by construction.
  // It also cannot be qualified by ast_in_ready, for the same reason one step
  // removed: s_ready is low in ST_IDLE, so ast_in_ready is low, so a start
  // conditioned on it never comes either. And it cannot simply drop the
  // qualifier -- Avalon-ST holds data and sop until ready, so a level would
  // stay asserted across the cycle the block does accept that beat, and
  // frame_start takes priority over the state machine's own consume. The beat
  // would be handshaked away and never stored.
  //
  // So: one pulse per packet, armed at reset and re-armed at end of packet.
  // The block leaves ST_IDLE on that pulse and takes the beat a cycle later,
  // once s_ready has risen with the new state.
  logic pre_start_armed;
  wire  preproc_frame_start = pre_start_armed && ast_in_valid &&
                              ast_in_startofpacket && control_enable && config_valid;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)                        pre_start_armed <= 1'b1;
    else if (!control_enable)          pre_start_armed <= 1'b1;
    else if (preproc_frame_start)      pre_start_armed <= 1'b0;
    else if (ast_in_valid && ast_in_ready && ast_in_endofpacket)
                                       pre_start_armed <= 1'b1;
  end

  // The pixel core's frame start has the mirror-image problem. Its start of
  // frame has to arrive on a beat it actually consumes, and the beat carrying
  // startofpacket is chroma, which it never sees. So the marker is held until
  // the frame's first luma beat rather than dropped with the beat it came on.
  logic sop_pending;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)                   sop_pending <= 1'b0;
    else if (!control_enable)     sop_pending <= 1'b0;
    else if (preproc_frame_start) sop_pending <= 1'b1;
    else if (stream_in_valid && stream_in_ready)
                                  sop_pending <= 1'b0;
  end

  wire stream_in_sop = preproc_enable ? sop_pending : ast_in_startofpacket;

  // With the pre-processor running the stream carries I420, and only its luma
  // beats are pixels. Disabled, luma_beat is constantly high and this is the
  // expression it has always been.
  assign stream_in_valid = ast_in_valid && control_enable && config_valid &&
                           preproc_luma_beat;
  // During an upload the incoming stream belongs to the burst FSM, not the
  // pixel core: same dma_read engine, same beats, different destination.
  // Two consumers now. A beat leaves when both are done with it: the
  // pre-processor takes chroma alone at one beat per clock, and luma is held
  // the four clocks the pixel core needs to walk its four pixels.
  // Was `&& (gray_sel == 2'd3)`: the beat used to be held the four clocks the
  // 1-pixel core needed to walk it. domofon_pixel_core_x4 takes all four in
  // one clock, so the beat leaves immediately and the byte walk is gone.
  wire core_ready_now = control_enable && config_valid && stream_in_ready;
  assign ast_in_ready = cnn_up_busy
      ? (cnn_up_state == UP_FETCH)
      : preproc_enable
          ? (preproc_s_ready && (!preproc_luma_beat || core_ready_now))
          : core_ready_now;
  assign frame_start_accept = stream_in_valid && stream_in_ready && stream_in_sop;

  domofon_cnn_preproc_x4 #(.InW(PREPROC_W), .InH(PREPROC_H)) u_preproc (
      .clk(clk), .rst_n(rst_n),
      .frame_start(preproc_frame_start),
      .cfg_enable(preproc_enable),
      .lut_we(preproc_lut_we), .lut_addr(preproc_lut_addr), .lut_data(preproc_lut_data),
      .s_data(ast_in_data), .s_valid(ast_in_valid), .s_ready(preproc_s_ready),
      .m_data(preproc_m_data), .m_valid(preproc_m_valid), .m_ready(preproc_m_ready),
      // m_eop is deliberately unconsumed: the writer restarts its address on
      // m_sop, so end-of-frame carries nothing the write path acts on.
      .m_sop(preproc_m_sop), .m_eop(),
      .luma_beat(preproc_luma_beat),
      .busy(preproc_busy_w)
  );


  // Result-burst engine. One cnn_mem read in flight at a time, because that
  // is all the conduit offers: rseq/rack_seq is a toggle handshake with no
  // pipelining, and cnn_top extracts 32 bits from each 256-bit LPDDR4B beat
  // and drops the rest. That caps this at roughly one word per read round
  // trip -- far short of the stream's own capability, but still an order of
  // magnitude better than paying a host CSR round trip per word. Widening it
  // means a 256-bit path out of cnn_top, which does need Platform Designer.
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cnn_dma_state <= DMA_IDLE;
      cnn_dma_left  <= 32'd0;
      cnn_dma_word  <= 32'd0;
      cnn_dma_in_group <= 32'd1;
      cnn_dma_busy  <= 1'b0;
      dma_valid_r   <= 1'b0;
      dma_sop_r     <= 1'b0;
      cnn_dma_mem_addr  <= 32'd0;
      cnn_dma_mem_rseq  <= 1'b0;
      rack_sync     <= 3'd0;
      rack_seen     <= 1'b0;
    end else begin
      rack_sync <= {rack_sync[1:0], cnn_mem_rack_seq};

      unique case (cnn_dma_state)
        DMA_IDLE: begin
          dma_valid_r <= 1'b0;
          if (cnn_dma_start && cnn_dma_count != 32'd0) begin
            cnn_dma_left  <= cnn_dma_count;
            cnn_dma_mem_addr  <= cnn_csr_mem_addr;
            cnn_dma_in_group  <= 32'd1;
            cnn_dma_busy  <= 1'b1;
            dma_sop_r     <= 1'b1;
            cnn_dma_state <= DMA_REQ;
          end else begin
            cnn_dma_busy <= 1'b0;
          end
        end

        DMA_REQ: begin
          // The read is launched by the same rseq toggle the CSR path uses,
          // so both share one handshake and cannot both be in flight: the
          // FSM only runs while cnn_dma_busy, and software has no reason to
          // poke MEM_CMD during a burst it started.
          cnn_dma_mem_rseq  <= ~cnn_dma_mem_rseq;
          rack_seen     <= 1'b0;
          cnn_dma_state <= DMA_WAIT;
        end

        DMA_WAIT: begin
          if (rack_edge && !rack_seen) begin
            rack_seen     <= 1'b1;
            cnn_dma_word  <= cnn_mem_rdata;
            dma_valid_r   <= 1'b1;
            cnn_dma_state <= DMA_PUSH;
          end
        end

        DMA_PUSH: begin
          if (ast_hough_ready) begin
            dma_valid_r  <= 1'b0;
            dma_sop_r    <= 1'b0;
            // Contiguous unless both knobs are set, so a caller that
            // configures neither is byte-for-byte the old behaviour.
            if (cnn_dma_group != 32'd0 && cnn_dma_stride != 32'd0 &&
                cnn_dma_in_group >= cnn_dma_group) begin
              cnn_dma_mem_addr <= (cnn_dma_mem_addr - ((cnn_dma_group - 32'd1) << 2))
                                  + cnn_dma_stride;
              cnn_dma_in_group <= 32'd1;
            end else begin
              cnn_dma_mem_addr <= cnn_dma_mem_addr + 32'd4;
              cnn_dma_in_group <= cnn_dma_in_group + 32'd1;
            end
            cnn_dma_left <= cnn_dma_left - 32'd1;
            if (cnn_dma_left == 32'd1) begin
              cnn_dma_busy  <= 1'b0;
              cnn_dma_state <= DMA_IDLE;
            end else begin
              cnn_dma_state <= DMA_REQ;
            end
          end
        end

        default: cnn_dma_state <= DMA_IDLE;
      endcase
    end
  end

  wire cnn_up_start = avs_write && (avs_address == ADDR_CNN_UP_CTRL) && avs_writedata[0];

  // Upload burst. One word in flight, paced by cnn_words_count advancing --
  // the loader in domofon_cnn_top increments it once per accepted store, so
  // its low bit is a per-word acknowledgement that costs no extra conduit
  // signal. The comparison is against a level captured when the store was
  // offered, not an edge, so a still-propagating acknowledgement from the
  // previous word cannot be mistaken for this one's.
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cnn_up_state <= UP_IDLE;
      cnn_up_addr  <= 32'd0;
      cnn_up_left  <= 32'd0;
      cnn_up_wdata <= 32'd0;
      cnn_up_busy  <= 1'b0;
      cnn_up_wseq  <= 1'b0;
      wcnt_sync    <= 3'd0;
      wcnt_ref     <= 1'b0;
    end else begin
      wcnt_sync <= {wcnt_sync[1:0], cnn_words_count[0]};

      unique case (cnn_up_state)
        UP_IDLE: begin
          if (cnn_up_start && cnn_up_count != 32'd0) begin
            // +4 because the loader stores at (cnn_mem_addr - 4): the CSR
            // path auto-increments in the same write that flips wseq, and
            // this must present the address the same way.
            cnn_up_addr  <= cnn_csr_mem_addr + 32'd4;
            cnn_up_left  <= cnn_up_count;
            cnn_up_busy  <= 1'b1;
            cnn_up_state <= UP_FETCH;
          end else begin
            cnn_up_busy <= 1'b0;
          end
        end

        UP_FETCH: begin
          // Gate on the handshake this state actually performs, not on
          // valid alone -- they coincide today because ready is asserted
          // throughout UP_FETCH, and this keeps them coinciding if that
          // ever stops being true.
          if (ast_in_valid && ast_in_ready) begin
            cnn_up_wdata <= ast_in_data;
            cnn_up_state <= UP_SEND;
          end
        end

        UP_SEND: begin
          cnn_up_wseq  <= ~cnn_up_wseq;
          wcnt_ref     <= wcnt_sync[2];
          cnn_up_state <= UP_WAIT;
        end

        UP_WAIT: begin
          if (wcnt_sync[2] != wcnt_ref) begin
            cnn_up_addr <= cnn_up_addr + 32'd4;
            cnn_up_left <= cnn_up_left - 32'd1;
            if (cnn_up_left == 32'd1) begin
              cnn_up_busy  <= 1'b0;
              cnn_up_state <= UP_IDLE;
            end else begin
              cnn_up_state <= UP_FETCH;
            end
          end
        end

        default: cnn_up_state <= UP_IDLE;
      endcase
    end
  end

  // hough_out carries either the voter's hits or a result burst, never both:
  // a burst only runs between frames, when the voter is idle.
  logic        hough_src_valid;
  logic [31:0] hough_src_data;
  logic        hough_src_sop;
  logic        hough_src_eop;

  assign ast_hough_valid         = cnn_dma_busy ? dma_valid_r : hough_src_valid;
  assign ast_hough_data          = cnn_dma_busy ? cnn_dma_word : hough_src_data;
  assign ast_hough_startofpacket = cnn_dma_busy ? dma_sop_r : hough_src_sop;
  assign ast_hough_endofpacket   = cnn_dma_busy ? (cnn_dma_left == 32'd1) : hough_src_eop;
  wire hough_src_ready = cnn_dma_busy ? 1'b0 : ast_hough_ready;

  assign cnn_mem_addr  = cnn_up_busy  ? cnn_up_addr :
                         cnn_dma_busy ? cnn_dma_mem_addr : cnn_csr_mem_addr;
  assign cnn_mem_rseq  = cnn_csr_mem_rseq ^ cnn_dma_mem_rseq;
  assign cnn_mem_wdata = cnn_up_busy ? cnn_up_wdata : cnn_csr_mem_wdata;
  assign cnn_mem_wseq  = cnn_csr_mem_wseq ^ cnn_up_wseq;

  domofon_edge_stream_wrapper_x4 #(
    .MAX_WIDTH(MAX_WIDTH)
  ) stream_wrapper (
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
    .in_valid(stream_in_valid),
    .in_ready(stream_in_ready),
    // Byte order matters and is not the obvious one. The beat carries its
    // FIRST pixel in [31:24], while domofon_pixel_core_x4 indexes lane 0 at
    // [7:0] -- so the beat is reversed here, and straight through the image
    // would come out mirrored within every group of four, silently.
    //
    // That order is not an assumption. The byte walk this replaces carried a
    // note recording how it was established: a bit-exact software model of
    // the whole edge path (scripts/edge_model.py) reproduced the fabric's
    // bitmap only with the four pixels reversed, and the wrong order produced
    // ~30% spurious edges from the artificial step at every fourth pixel. The
    // equivalence test in place at the time could not have caught it -- its
    // testbench packed the beat with the same convention it unpacked with,
    // checking an assumption against itself.
    .in_gray4({ast_in_data[7:0], ast_in_data[15:8],
               ast_in_data[23:16], ast_in_data[31:24]}),
    .in_startofpacket(stream_in_sop),
    .edge_valid(ast_edge_valid),
    .edge_ready(ast_edge_ready),
    .edge_data(ast_edge_data),
    .edge_startofpacket(ast_edge_startofpacket),
    .edge_endofpacket(ast_edge_endofpacket),
    .frame_done(frame_done),
    .lap_count(lap_count),
    .lap_sum(lap_sum),
    .lap_sumsq(lap_sumsq),
    .light_count(light_count),
    .light_sum(light_sum),

    .cfg_hough_enable(cfg_hough_enable),
    .cfg_hough_mode_dump(cfg_hough_mode_dump),
    .cfg_hough_max_votes(cfg_hough_max_votes),
    .ast_hough_valid(hough_src_valid),
    .ast_hough_ready(hough_src_ready),
    .ast_hough_data(hough_src_data),
    .ast_hough_startofpacket(hough_src_sop),
    .ast_hough_endofpacket(hough_src_eop),
    .hough_hit_count(hough_hit_count),
    .hough_dropped_count(hough_dropped_count),
    .hough_queue_dropped(hough_queue_dropped)
  );

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cycle_counter <= 32'd0;
    end else begin
      cycle_counter <= cycle_counter + 32'd1;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      frame_start_cycle <= 32'd0;
      last_pixel_cycle <= 32'd0;
    end else begin
      if (frame_start_accept) begin
        frame_start_cycle <= cycle_counter;
      end
      if (stream_in_valid && stream_in_ready) begin
        last_pixel_cycle <= cycle_counter;
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      control_enable <= 1'b0;
      control_irq_enable <= 1'b0;
      cnn_soft_rst <= 1'b0;
      soft_rst_cnt <= 5'd0;
      status_busy <= 1'b0;
      status_done <= 1'b0;
      status_error <= 1'b0;
      cfg_width <= 16'd1920;
      cfg_height <= 16'd1080;
      cfg_face_x <= 16'd0;
      cfg_face_y <= 16'd0;
      cfg_face_w <= 16'd0;
      cfg_face_h <= 16'd0;
      cfg_light_x <= 16'd0;
      cfg_light_y <= 16'd0;
      cfg_light_w <= 16'd0;
      cfg_light_h <= 16'd0;
      cfg_edge_threshold <= 32'd96;
      // Off out of reset: the host enables it after uploading the
      // quantisation table, and until then the stream is plain luma.
      preproc_en_r     <= 1'b0;
      preproc_base_r   <= 32'd0;
      preproc_lut_ptr  <= 12'd0;
      preproc_lut_wr   <= 1'b0;
      preproc_lut_byte <= 8'd0;
      src_addr <= 64'd0;
      edge_addr <= 64'd0;
      gray_addr <= 64'd0;
      src_stride <= 32'd0;
      edge_stride <= 32'd0;
      cfg_hough_enable <= 1'b0;
      cfg_hough_mode_dump <= 1'b0;
      cfg_hough_max_votes <= 32'd100000;
      cnn_mem_owner <= 1'b0;
      cnn_start_seq <= 1'b0;
      cnn_blob_base <= 32'd0;
      cnn_bufa <= 32'd0;
      cnn_bufb <= 32'd0;
      cnn_bufin <= 32'd0;
      cnn_bufout <= 32'd0;
      cnn_csr_mem_addr <= 32'd0;
      cnn_csr_mem_wdata <= 32'd0;
      cnn_csr_mem_wseq <= 1'b0;
      cnn_up_count <= 32'd0;
      cnn_csr_mem_rseq <= 1'b0;
      cnn_dma_count <= 32'd0;
      cnn_dma_group <= 32'd0;
      cnn_dma_stride <= 32'd0;
      cnn_mem_flush_seq <= 1'b0;
    end else begin
      // Self-clearing: the host writes the bit and never has to clear it,
      // which is what makes it usable from a startup path that cannot know
      // what the previous process left behind.
      if (soft_rst_cnt != 5'd0) begin
        soft_rst_cnt <= soft_rst_cnt - 5'd1;
        if (soft_rst_cnt == 5'd1) cnn_soft_rst <= 1'b0;
      end

      if (frame_start_accept) begin
        status_busy <= 1'b1;
        status_done <= 1'b0;
      end

      if (frame_done) begin
        status_busy <= 1'b0;
        status_done <= 1'b1;
        // Same edge that raises status_done, so anything software can see as
        // finished already has its statistics held. See the declarations.
        stat_lap_count_r   <= lap_count;
        stat_lap_sum_r     <= lap_sum;
        stat_lap_sumsq_r   <= lap_sumsq;
        stat_light_count_r <= light_count;
        stat_light_sum_r   <= light_sum;
      end

      // One clock wide, and the pointer moves after it: the write above sets
      // preproc_lut_wr, this clears it and steps to the next entry.
      if (preproc_lut_wr) begin
        preproc_lut_wr  <= 1'b0;
        preproc_lut_ptr <= preproc_lut_ptr + 12'd1;
      end

      if (avs_write) begin
        unique case (avs_address)
          ADDR_CONTROL: begin
            control_irq_enable <= avs_writedata[1];
            if (avs_writedata[0] && config_valid) begin
              control_enable <= 1'b1;
            end else if (!avs_writedata[0]) begin
              control_enable <= 1'b0;
              status_busy <= 1'b0;
            end
            if (avs_writedata[0] && !config_valid) begin
              status_error <= 1'b1;
            end
            // Last, so it wins over the enable handling above: bit 3 is a
            // "put everything back to a known state" request and must not
            // depend on what else the same write happened to ask for.
            if (avs_writedata[8]) begin
              cnn_soft_rst     <= 1'b1;
              soft_rst_cnt     <= 5'd16;
              control_enable   <= 1'b0;
              status_busy      <= 1'b0;
              status_done      <= 1'b0;
              status_error     <= 1'b0;
              preproc_en_r     <= 1'b0;
              cfg_hough_enable <= 1'b0;
            end
          end
          ADDR_STATUS: begin
            if (avs_writedata[1]) begin
              status_done <= 1'b0;
            end
            if (avs_writedata[2]) begin
              status_error <= 1'b0;
            end
          end
          ADDR_FRAME_SIZE: begin
            cfg_width <= avs_writedata[15:0];
            cfg_height <= avs_writedata[31:16];
          end
          ADDR_PREPROC_CTRL: begin
            preproc_en_r <= avs_writedata[0];
            if (avs_writedata[1]) preproc_lut_ptr <= 12'd0;
          end
          ADDR_PREPROC_BASE: preproc_base_r <= avs_writedata;
          ADDR_PREPROC_LUT: begin
            preproc_lut_byte <= avs_writedata[7:0];
            preproc_lut_wr   <= 1'b1;
          end
          ADDR_FACE_ROI_XY: begin
            cfg_face_x <= avs_writedata[15:0];
            cfg_face_y <= avs_writedata[31:16];
          end
          ADDR_FACE_ROI_WH: begin
            cfg_face_w <= avs_writedata[15:0];
            cfg_face_h <= avs_writedata[31:16];
          end
          ADDR_LIGHT_ROI_XY: begin
            cfg_light_x <= avs_writedata[15:0];
            cfg_light_y <= avs_writedata[31:16];
          end
          ADDR_LIGHT_ROI_WH: begin
            cfg_light_w <= avs_writedata[15:0];
            cfg_light_h <= avs_writedata[31:16];
          end
          ADDR_EDGE_THRESHOLD: cfg_edge_threshold <= avs_writedata;
          ADDR_SRC_ADDR_LO: src_addr[31:0] <= avs_writedata;
          ADDR_SRC_ADDR_HI: src_addr[63:32] <= avs_writedata;
          ADDR_EDGE_ADDR_LO: edge_addr[31:0] <= avs_writedata;
          ADDR_EDGE_ADDR_HI: edge_addr[63:32] <= avs_writedata;
          ADDR_GRAY_ADDR_LO: gray_addr[31:0] <= avs_writedata;
          ADDR_GRAY_ADDR_HI: gray_addr[63:32] <= avs_writedata;
          ADDR_SRC_STRIDE: src_stride <= avs_writedata;
          ADDR_EDGE_STRIDE: edge_stride <= avs_writedata;
          ADDR_HOUGH_CONTROL: begin
            cfg_hough_enable <= avs_writedata[0];
            cfg_hough_mode_dump <= avs_writedata[1];
          end
          ADDR_HOUGH_MAX_VOTES: cfg_hough_max_votes <= avs_writedata;
          ADDR_CNN_CTRL: begin
            if (avs_writedata[0])
              cnn_start_seq <= ~cnn_start_seq;
            cnn_mem_owner <= avs_writedata[1];
          end
          ADDR_CNN_BLOB:   cnn_blob_base <= avs_writedata;
          ADDR_CNN_BUFA:   cnn_bufa      <= avs_writedata;
          ADDR_CNN_BUFB:   cnn_bufb      <= avs_writedata;
          ADDR_CNN_BUFIN:  cnn_bufin     <= avs_writedata;
          ADDR_CNN_BUFOUT: cnn_bufout    <= avs_writedata;
          ADDR_CNN_MEM_ADDR: cnn_csr_mem_addr <= avs_writedata;
          ADDR_CNN_MEM_WDATA: begin
            cnn_csr_mem_wdata <= avs_writedata;
            cnn_csr_mem_wseq  <= ~cnn_csr_mem_wseq;
            cnn_csr_mem_addr  <= cnn_csr_mem_addr + 32'd4;
          end
          ADDR_CNN_DMA_COUNT: cnn_dma_count <= avs_writedata;
          ADDR_CNN_UP_COUNT:  cnn_up_count  <= avs_writedata;
          ADDR_CNN_DMA_GROUP:  cnn_dma_group  <= avs_writedata;
          ADDR_CNN_DMA_STRIDE: cnn_dma_stride <= avs_writedata;
          ADDR_CNN_MEM_CMD: begin
            if (avs_writedata[0])
              cnn_csr_mem_rseq <= ~cnn_csr_mem_rseq;
            if (avs_writedata[1])
              cnn_mem_flush_seq <= ~cnn_mem_flush_seq;
          end
          default: begin
          end
        endcase
      end
    end
  end

  always_comb begin
    avs_readdata = 32'd0;

    if (avs_read) begin
      unique case (avs_address)
        // bit 2 was bgr_order, dropped with the colour input path (v2)
        // Bit 8 reads back the pulse while it is still asserted, so a bench
        // can see the request was taken at all. Bits 2 and 3 read 0: retired
        // bgr_order and gray-input, and they stay retired.
        ADDR_CONTROL: avs_readdata = {23'd0, cnn_soft_rst, 6'd0,
                                      control_irq_enable, control_enable};
        ADDR_STATUS: avs_readdata = {29'd0, status_error, status_done,
                                     status_busy};
        ADDR_FRAME_SIZE: avs_readdata = {cfg_height, cfg_width};
        ADDR_FACE_ROI_XY: avs_readdata = {cfg_face_y, cfg_face_x};
        ADDR_FACE_ROI_WH: avs_readdata = {cfg_face_h, cfg_face_w};
        ADDR_LIGHT_ROI_XY: avs_readdata = {cfg_light_y, cfg_light_x};
        ADDR_LIGHT_ROI_WH: avs_readdata = {cfg_light_h, cfg_light_w};
        ADDR_EDGE_THRESHOLD: avs_readdata = cfg_edge_threshold;
        ADDR_SRC_ADDR_LO: avs_readdata = src_addr[31:0];
        ADDR_SRC_ADDR_HI: avs_readdata = src_addr[63:32];
        ADDR_EDGE_ADDR_LO: avs_readdata = edge_addr[31:0];
        ADDR_EDGE_ADDR_HI: avs_readdata = edge_addr[63:32];
        ADDR_GRAY_ADDR_LO: avs_readdata = gray_addr[31:0];
        ADDR_GRAY_ADDR_HI: avs_readdata = gray_addr[63:32];
        ADDR_SRC_STRIDE: avs_readdata = src_stride;
        ADDR_EDGE_STRIDE: avs_readdata = edge_stride;
        ADDR_LAP_COUNT: avs_readdata = stat_lap_count_r;
        ADDR_LAP_SUM_LO: avs_readdata = stat_lap_sum_r[31:0];
        ADDR_LAP_SUM_HI: avs_readdata = stat_lap_sum_r[63:32];
        ADDR_LAP_SUMSQ_LO: avs_readdata = stat_lap_sumsq_r[31:0];
        ADDR_LAP_SUMSQ_HI: avs_readdata = stat_lap_sumsq_r[63:32];
        ADDR_LIGHT_COUNT: avs_readdata = stat_light_count_r;
        ADDR_LIGHT_SUM_LO: avs_readdata = stat_light_sum_r[31:0];
        ADDR_LIGHT_SUM_HI: avs_readdata = stat_light_sum_r[63:32];
        ADDR_CYCLE_COUNTER: avs_readdata = cycle_counter;
        ADDR_FRAME_START_CYCLE: avs_readdata = frame_start_cycle;
        ADDR_LAST_PIXEL_CYCLE: avs_readdata = last_pixel_cycle;
        ADDR_HOUGH_CONTROL: avs_readdata = {30'd0, cfg_hough_mode_dump, cfg_hough_enable};
        ADDR_HOUGH_MAX_VOTES: avs_readdata = cfg_hough_max_votes;
        ADDR_HOUGH_HIT_COUNT: avs_readdata = hough_hit_count;
        ADDR_HOUGH_DROPPED_COUNT: avs_readdata = hough_dropped_count;
        ADDR_HOUGH_QUEUE_DROPPED: avs_readdata = hough_queue_dropped;
        ADDR_CNN_CTRL:      avs_readdata = {30'd0, cnn_mem_owner, 1'b0};
        ADDR_CNN_STATUS:    avs_readdata = {23'd0, cnn_mem_rack_seq,
                                            cnn_layer, cnn_done, cnn_busy};
        ADDR_CNN_BLOB:      avs_readdata = cnn_blob_base;
        ADDR_CNN_BUFA:      avs_readdata = cnn_bufa;
        ADDR_CNN_BUFB:      avs_readdata = cnn_bufb;
        ADDR_CNN_BUFIN:     avs_readdata = cnn_bufin;
        ADDR_CNN_BUFOUT:    avs_readdata = cnn_bufout;
        ADDR_CNN_MEM_ADDR:  avs_readdata = cnn_mem_addr;
        ADDR_CNN_DMA_COUNT: avs_readdata = cnn_dma_count;
        ADDR_CNN_DMA_CTRL:  avs_readdata = {30'd0, cnn_dma_busy, 1'b0};
        ADDR_CNN_UP_COUNT:  avs_readdata = cnn_up_count;
        ADDR_CNN_DMA_GROUP:  avs_readdata = cnn_dma_group;
        ADDR_CNN_DMA_STRIDE: avs_readdata = cnn_dma_stride;
        ADDR_CNN_UP_CTRL:   avs_readdata = {30'd0, cnn_up_busy, 1'b0};
        ADDR_CNN_MEM_RDATA: avs_readdata = cnn_mem_rdata;
        ADDR_CNN_WORDS:     avs_readdata = cnn_words_count;
        ADDR_FPGA_ID:       avs_readdata = {FPGA_ID_MAGIC, FPGA_IFACE_VERSION};
        ADDR_FPGA_CAPS:     avs_readdata = FPGA_CAPS;
        ADDR_PREPROC_CTRL:  avs_readdata = {31'd0, preproc_en_r};
        ADDR_PREPROC_BASE:  avs_readdata = preproc_base_r;
        // wr_drained is what gates starting the engine, not diagnostics: the
        // pre-processor produces the detector's input, so its writes have to
        // have landed first.
        ADDR_PREPROC_STATUS: avs_readdata = {29'd0,
                                             !preproc_geom_ok,
                                             preproc_wr_drained,
                                             preproc_busy_w};
        default: avs_readdata = 32'd0;
      endcase
    end
  end
endmodule
