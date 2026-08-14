`timescale 1ns/1ps

// tb_domofon_pixel_core_x4_diff -- domofon_pixel_core_x4 against
// domofon_pixel_core, same image, output stream compared element by element.
//
// There is no golden model here on purpose. The 1-pixel core is in production
// and its results are what the phone check and the sharpness statistics have
// always been built on, so the question worth answering is not "does the wide
// core match some reference" but "does it match the core it replaces". A
// differential test answers exactly that and cannot drift from the reference
// the way a hand-written model would.
//
// It exists because tb_domofon_pixel_core.sv checks nothing: 113 lines of
// $display, no golden, no PASS/FAIL. Widening a core with no self-checking
// bench is how the SFace regression shipped.
//
// The two cores run at different rates -- the wide one finishes a frame in
// a quarter of the cycles -- so the streams are captured into queues and compared
// afterwards rather than cycle by cycle.

module tb_domofon_pixel_core_x4_diff;

    localparam int W = 64;
    localparam int H = 40;
    localparam int MAXW = 128;

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0;

    logic [15:0] cfg_width  = W;
    logic [15:0] cfg_height = H;
    // a face ROI that is neither the whole frame nor empty, so the laplacian
    // accumulators actually gate on something, and likewise for light
    logic [15:0] cfg_face_x = 10, cfg_face_y = 6, cfg_face_w = 30, cfg_face_h = 20;
    logic [15:0] cfg_light_x = 4, cfg_light_y = 2, cfg_light_w = 24, cfg_light_h = 12;
    // non-zero luma coefficient so the scaled-threshold path is exercised
    logic [31:0] cfg_edge_threshold = {16'd40, 16'd120};

    logic [7:0] img [H][W];

    // ---------------- 1-pixel reference ----------------
    logic        a_start, a_valid;
    logic [7:0]  a_gray;
    logic        a_ready, a_gvalid;
    logic [7:0]  a_gvalue;
    logic        a_fvalid;
    logic [15:0] a_fx, a_fy, a_sobel;
    logic        a_edge;
    logic signed [15:0] a_lap;
    logic        a_done;
    logic [31:0] a_lapcnt, a_lightcnt;
    logic signed [63:0] a_lapsum;
    logic [63:0] a_lapsq, a_lightsum;

    domofon_pixel_core #(.MAX_WIDTH(MAXW)) u_ref (
        .clk(clk), .rst_n(rst_n),
        .cfg_width(cfg_width), .cfg_height(cfg_height),
        .cfg_face_x(cfg_face_x), .cfg_face_y(cfg_face_y),
        .cfg_face_w(cfg_face_w), .cfg_face_h(cfg_face_h),
        .cfg_light_x(cfg_light_x), .cfg_light_y(cfg_light_y),
        .cfg_light_w(cfg_light_w), .cfg_light_h(cfg_light_h),
        .cfg_edge_threshold(cfg_edge_threshold),
        .frame_start(a_start), .pixel_valid(a_valid), .pixel_gray(a_gray),
        .pixel_ready(a_ready), .gray_valid(a_gvalid), .gray_value(a_gvalue),
        .filter_valid(a_fvalid), .filter_x(a_fx), .filter_y(a_fy),
        .sobel_magnitude(a_sobel), .edge_flag(a_edge), .laplacian_value(a_lap),
        .frame_done(a_done),
        .lap_count(a_lapcnt), .lap_sum(a_lapsum), .lap_sumsq(a_lapsq),
        .light_count(a_lightcnt), .light_sum(a_lightsum)
    );

    // ---------------- 4-pixel core under test ----------------
    logic        b_start, b_valid;
    logic [31:0] b_gray4;
    logic        b_ready, b_gvalid;
    logic [31:0] b_gvalue4;
    logic [3:0]  b_fvalid, b_edge;
    logic [15:0] b_fx [4], b_fy [4], b_sobel [4];
    logic signed [15:0] b_lap [4];
    logic        b_done;
    logic [31:0] b_lapcnt, b_lightcnt;
    logic signed [63:0] b_lapsum;
    logic [63:0] b_lapsq, b_lightsum;

    domofon_pixel_core_x4 #(.MAX_WIDTH(MAXW)) u_dut (
        .clk(clk), .rst_n(rst_n),
        .cfg_width(cfg_width), .cfg_height(cfg_height),
        .cfg_face_x(cfg_face_x), .cfg_face_y(cfg_face_y),
        .cfg_face_w(cfg_face_w), .cfg_face_h(cfg_face_h),
        .cfg_light_x(cfg_light_x), .cfg_light_y(cfg_light_y),
        .cfg_light_w(cfg_light_w), .cfg_light_h(cfg_light_h),
        .cfg_edge_threshold(cfg_edge_threshold),
        .frame_start(b_start), .pixel_valid(b_valid), .pixel_gray4(b_gray4),
        .pixel_ready(b_ready), .gray_valid(b_gvalid), .gray_value4(b_gvalue4),
        .filter_valid(b_fvalid), .filter_x(b_fx), .filter_y(b_fy),
        .sobel_magnitude(b_sobel), .edge_flag(b_edge), .laplacian_value(b_lap),
        .frame_done(b_done),
        .lap_count(b_lapcnt), .lap_sum(b_lapsum), .lap_sumsq(b_lapsq),
        .light_count(b_lightcnt), .light_sum(b_lightsum)
    );

    // ---------------- capture ----------------
    // one entry per filter result: {x, y, sobel, edge, lap}
    typedef struct packed {
        logic [15:0] fx;
        logic [15:0] fy;
        logic [15:0] sobel;
        logic        edg;
        logic signed [15:0] lap;
    } res_t;

    res_t qa [$];
    res_t qb [$];

    always @(posedge clk) if (rst_n && a_fvalid)
        qa.push_back('{a_fx, a_fy, a_sobel, a_edge, a_lap});

    always @(posedge clk) if (rst_n) begin
        // lane order is raster order: lane j carries centre x-1+j, so pushing
        // them in index order keeps the sequence the reference produces
        for (int j = 0; j < 4; j++)
            if (b_fvalid[j])
                qb.push_back('{b_fx[j], b_fy[j], b_sobel[j], b_edge[j], b_lap[j]});
    end

    int errors = 0;

    task automatic drive_ref();
        a_start = 0; a_valid = 0; a_gray = 0;
        @(posedge clk);
        for (int yy = 0; yy < H; yy++)
            for (int xx = 0; xx < W; xx++) begin
                a_gray  <= img[yy][xx];
                a_valid <= 1'b1;
                a_start <= (yy == 0 && xx == 0);
                @(posedge clk);
            end
        a_valid <= 1'b0;
        a_start <= 1'b0;
        repeat (8) @(posedge clk);
    endtask

    task automatic drive_dut();
        b_start = 0; b_valid = 0; b_gray4 = 0;
        @(posedge clk);
        for (int yy = 0; yy < H; yy++)
            for (int xx = 0; xx < W; xx += 4) begin
                b_gray4 <= {img[yy][xx+3], img[yy][xx+2], img[yy][xx+1], img[yy][xx]};
                b_valid <= 1'b1;
                b_start <= (yy == 0 && xx == 0);
                @(posedge clk);
            end
        b_valid <= 1'b0;
        b_start <= 1'b0;
        repeat (8) @(posedge clk);
    endtask

    initial begin
        int seed;
        res_t ra, rb;

        // deterministic pseudo-random image with some flat runs and some
        // hard steps, so both the threshold path and the sign paths get hit
        seed = 32'h5eed_1234;
        for (int yy = 0; yy < H; yy++)
            for (int xx = 0; xx < W; xx++) begin
                seed = seed * 32'd1103515245 + 32'd12345;
                if (((xx / 7) + (yy / 5)) % 3 == 0)
                    img[yy][xx] = 8'(seed[23:16]);          // texture
                else if (xx % 11 == 0)
                    img[yy][xx] = 8'd250;                   // hard step
                else
                    img[yy][xx] = 8'(40 + (yy % 9) * 3);    // flat-ish
            end

        repeat (5) @(posedge clk);
        rst_n = 1;

        fork
            drive_ref();
            drive_dut();
        join

        repeat (16) @(posedge clk);

        $display("wynikow: referencja %0d, x4 %0d", qa.size(), qb.size());
        if (qa.size() != qb.size()) begin
            $display("BLAD: rozna liczba wynikow");
            errors++;
        end

        for (int i = 0; i < qa.size() && i < qb.size(); i++) begin
            ra = qa[i];
            rb = qb[i];
            if (ra !== rb) begin
                if (errors < 12)
                    $display("BLAD #%0d: ref x=%0d y=%0d sob=%0d e=%0b lap=%0d | x4 x=%0d y=%0d sob=%0d e=%0b lap=%0d",
                             i, ra.fx, ra.fy, ra.sobel, ra.edg, ra.lap,
                             rb.fx, rb.fy, rb.sobel, rb.edg, rb.lap);
                errors++;
            end
        end

        if (a_lapcnt !== b_lapcnt)     begin $display("BLAD lap_count:   %0d vs %0d", a_lapcnt, b_lapcnt); errors++; end
        if (a_lapsum !== b_lapsum)     begin $display("BLAD lap_sum:     %0d vs %0d", a_lapsum, b_lapsum); errors++; end
        if (a_lapsq !== b_lapsq)       begin $display("BLAD lap_sumsq:   %0d vs %0d", a_lapsq, b_lapsq); errors++; end
        if (a_lightcnt !== b_lightcnt) begin $display("BLAD light_count: %0d vs %0d", a_lightcnt, b_lightcnt); errors++; end
        if (a_lightsum !== b_lightsum) begin $display("BLAD light_sum:   %0d vs %0d", a_lightsum, b_lightsum); errors++; end

        $display("akumulatory: lap_count=%0d lap_sum=%0d lap_sumsq=%0d light_count=%0d light_sum=%0d",
                 a_lapcnt, a_lapsum, a_lapsq, a_lightcnt, a_lightsum);

        if (errors == 0) $display("PIXEL CORE X4 DIFF TEST PASS");
        else             $display("PIXEL CORE X4 DIFF TEST FAIL: %0d bledow", errors);
        $finish;
    end

endmodule
