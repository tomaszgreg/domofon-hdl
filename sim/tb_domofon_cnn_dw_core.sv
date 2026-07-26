// tb_domofon_cnn_dw_core -- bit-exact check for the v2 DW core against a
// behavioral reference model of the whole depthwise-conv + requant
// pipeline (docs/cnn_engine_format.md, same math as sface_compile.py).
// Drives the real caller protocol (weight load, requant param load,
// row-major pixel stream, output beat capture) end to end, covering
// stride 1 and stride 2, and checks every output pixel/channel.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_dw_core;

    logic clk = 0;
    always #(3.226/2) clk = ~clk;
    logic rst_n = 0;

    logic [7:0] cfg_in_w, cfg_in_h;
    logic       cfg_stride2;
    logic       start;
    logic       busy, done;
    logic       w_valid, w_ready;
    logic [255:0] w_data;
    logic       par_we;
    logic [4:0] par_waddr;
    logic [96:0] par_wdata;
    logic       a_valid, a_ready;
    logic [255:0] a_data;
    logic       out_valid;
    logic [255:0] out_data;
    logic [7:0] out_x, out_y;

    domofon_cnn_dw_core dut (
        .clk(clk), .rst_n(rst_n),
        .cfg_in_w(cfg_in_w), .cfg_in_h(cfg_in_h), .cfg_stride2(cfg_stride2),
        .start(start), .busy(busy), .done(done),
        .w_valid(w_valid), .w_ready(w_ready), .w_data(w_data),
        .par_we(par_we), .par_waddr(par_waddr), .par_wdata(par_wdata),
        .a_valid(a_valid), .a_ready(a_ready), .a_data(a_data),
        .out_valid(out_valid), .out_data(out_data), .out_x(out_x), .out_y(out_y)
    );

    // ------------------------------------------------------------------
    // model state: weights[channel][tap], requant params[channel], image
    // ------------------------------------------------------------------
    logic signed [7:0] model_taps [32][9];
    logic signed [31:0] model_bias [32];
    logic [15:0] model_mpos [32];
    logic signed [16:0] model_mneg [32];
    logic [5:0]  model_shpos [32], model_shneg [32];

    localparam int MAXHW = 16;
    logic signed [7:0] img [MAXHW][MAXHW][32];

    int unsigned errors = 0;
    int unsigned checked = 0;
    // 6x6 + 8x8/2 + 5x7 + 9x9/2 output pixels, 32 channels each
    localparam int unsigned expected_total = (36 + 16 + 35 + 16) * 32;

    // reference requant (matches domofon_cnn_requant.sv exactly)
    function automatic logic signed [7:0] ref_requant(
        input logic signed [31:0] mac_sum, input int ch
    );
        logic signed [32:0] acc;
        logic signed [16:0] m;
        logic        [5:0]  sh;
        logic signed [49:0] t;
        logic signed [50:0] rounded, shifted;
        acc = 33'(mac_sum) + 33'(model_bias[ch]);
        if (acc >= 0) begin m = {1'b0, model_mpos[ch]}; sh = model_shpos[ch]; end
        else          begin m = model_mneg[ch];         sh = model_shneg[ch]; end
        t = acc * m;
        rounded = 51'(t) + (51'sd1 <<< (sh - 6'd1));
        shifted = rounded >>> sh;
        if (shifted > 51'sd127)       return 8'sd127;
        else if (shifted < -51'sd127) return -8'sd127;
        else                          return 8'(shifted);
    endfunction

    // reference depthwise conv for one output pixel/channel
    function automatic logic signed [7:0] ref_pixel(
        input int oy, input int ox, input int ch,
        input int in_w, input int in_h, input bit stride2
    );
        automatic int unsigned s = stride2 ? 2 : 1;
        automatic logic signed [31:0] acc32;
        acc32 = 0;
        for (int dy = -1; dy <= 1; dy++) begin
            for (int dx = -1; dx <= 1; dx++) begin
                automatic int iy = oy*s + dy;
                automatic int ix = ox*s + dx;
                automatic int tap = (dy+1)*3 + (dx+1);
                if (iy >= 0 && iy < in_h && ix >= 0 && ix < in_w)
                    acc32 += 32'(16'(img[iy][ix][ch]) * 16'(model_taps[ch][tap]));
            end
        end
        return ref_requant(acc32, ch);
    endfunction

    // ------------------------------------------------------------------
    // drivers
    // ------------------------------------------------------------------
    task automatic load_weights();
        for (int r = 0; r < 16; r++) begin
            automatic logic [255:0] beat = '0;
            for (int half = 0; half < 2; half++)
                for (int t = 0; t < 9; t++)
                    beat[half*128 + t*8 +: 8] = model_taps[r*2+half][t];
            @(negedge clk);
            w_valid <= 1'b1; w_data <= beat;
            // hold this beat across exactly one accepting posedge -- w_ready
            // is a level (high for the whole S_WEIGHTS state), so waiting on
            // negedges here would let two posedges sample the same beat
            @(posedge clk);
            while (!w_ready) @(posedge clk);
        end
        @(negedge clk);
        w_valid <= 1'b0;
    endtask

    task automatic load_params();
        for (int ch = 0; ch < 32; ch++) begin
            @(negedge clk);
            par_we <= 1'b1; par_waddr <= 5'(ch);
            par_wdata <= {model_bias[ch], model_mpos[ch], model_mneg[ch],
                          model_shpos[ch], model_shneg[ch], 20'd0};
        end
        @(negedge clk);
        par_we <= 1'b0;
    endtask

    // feeds the image row-major; runs concurrently with the checker
    task automatic feed_image(input int in_w, input int in_h);
        for (int y = 0; y < in_h; y++) begin
            for (int x = 0; x < in_w; x++) begin
                automatic logic [255:0] beat;
                for (int c = 0; c < 32; c++) beat[c*8 +: 8] = img[y][x][c];
                @(negedge clk);
                a_valid <= 1'b1; a_data <= beat;
                // same fix as load_weights(): a_ready is also a level signal
                @(posedge clk);
                while (!a_ready) @(posedge clk);
            end
        end
        @(negedge clk);
        a_valid <= 1'b0;
    endtask

    // checker: runs as its own process, consuming out_valid beats
    task automatic check_outputs(input int out_w, input int out_h, input bit stride2, input int in_w, input int in_h);
        automatic int unsigned n_expected = out_w * out_h;
        automatic int unsigned n_seen = 0;
        while (n_seen < n_expected) begin
            @(posedge clk);
            if (out_valid) begin
                for (int c = 0; c < 32; c++) begin
                    automatic logic signed [7:0] exp = ref_pixel(out_y, out_x, c, in_w, in_h, stride2);
                    automatic logic signed [7:0] got = out_data[c*8 +: 8];
                    if (got !== exp) begin
                        $display("MISMATCH y=%0d x=%0d ch=%0d expected=%0d got=%0d", out_y, out_x, c, exp, got);
                        errors++;
                    end
                    checked++;
                end
                n_seen++;
            end
        end
    endtask

    task automatic run_one_layer(input int in_w, input int in_h, input bit stride2, input int seed);
        automatic int out_w, out_h;
        out_w = stride2 ? in_w/2 : in_w;
        out_h = stride2 ? in_h/2 : in_h;

        // randomize model state
        for (int ch = 0; ch < 32; ch++) begin
            for (int t = 0; t < 9; t++) model_taps[ch][t] = $urandom;
            model_bias[ch]  = $urandom;
            model_mpos[ch]  = $urandom_range(0, 30000);
            model_mneg[ch]  = -($urandom_range(0, 30000));
            model_shpos[ch] = $urandom_range(4, 20);
            model_shneg[ch] = $urandom_range(4, 20);
        end
        for (int y = 0; y < in_h; y++)
            for (int x = 0; x < in_w; x++)
                for (int c = 0; c < 32; c++)
                    img[y][x][c] = $urandom;

        cfg_in_w <= 8'(in_w); cfg_in_h <= 8'(in_h); cfg_stride2 <= stride2;
        @(negedge clk); start <= 1'b1;
        @(negedge clk); start <= 1'b0;

        load_weights();
        load_params();

        // stride2 + odd in_h can leave the last input row genuinely unread
        // (rows_ok is satisfied without it for the last output row -- see
        // domofon_cnn_dw_core.sv's need_top/rows_ok comment) -- feed_image
        // would then block forever on a_ready for that trailing row, so it
        // cannot simply be waited on.
        //
        // It used to be raced with join_any + disable fork, which ALSO
        // killed the checker whenever feed_image happened to finish first.
        // That made `checked` vary run to run (2208..2368 against 3296
        // expected) and quietly verified only part of every layer -- the
        // test passed while checking a subset, which is worse than not
        // having it. Now only the feeder is abandoned; the checker is the
        // sole completion gate and always sees every output pixel.
        fork : feeder
            feed_image(in_w, in_h);
        join_none
        check_outputs(out_w, out_h, stride2, in_w, in_h);
        disable feeder;

        do @(posedge clk); while (!done);
        $display("layer done: in=%0dx%0d stride2=%0d out=%0dx%0d", in_w, in_h, stride2, out_w, out_h);
    endtask

    initial begin
        start = 1'b0; w_valid = 1'b0; w_data = '0;
        par_we = 1'b0; par_waddr = '0; par_wdata = '0;
        a_valid = 1'b0; a_data = '0;
        cfg_in_w = '0; cfg_in_h = '0; cfg_stride2 = 1'b0;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        run_one_layer(6, 6, 1'b0, 1);   // stride 1, small
        run_one_layer(8, 8, 1'b1, 2);   // stride 2
        run_one_layer(5, 7, 1'b0, 3);   // non-square, stride 1
        run_one_layer(9, 9, 1'b1, 4);   // stride 2, odd input size

        $display("DW CORE TEST DONE: checked=%0d (oczekiwane %0d) errors=%0d",
                  checked, expected_total, errors);
        if (checked != expected_total) begin
            $display("DW CORE TEST FAIL: sprawdzono %0d z %0d wartosci", checked, expected_total);
            errors++;
        end
        if (errors == 0) $display("DW CORE TEST PASS");
        else              $display("DW CORE TEST FAIL");
        $finish;
    end

    initial begin
        #2000000;
        $display("DW CORE TEST TIMEOUT at state=%0d cy=%0d cx=%0d w_ready=%b w_valid=%b a_ready=%b a_valid=%b in_rows_loaded=%0d",
                  dut.state, dut.cy, dut.cx, w_ready, w_valid, a_ready, a_valid, dut.in_rows_loaded);
        $finish;
    end

    // periodic progress trace
    initial begin
        forever begin
            #(3.226*200);
            $display("[%0t] state=%0d cy=%0d cx=%0d r_cnt=%0d c_cnt=%0d g_cnt=%0d gr_cnt=%0d dl=%0d w_ready=%b a_ready=%b busy=%b done=%b",
                      $time, dut.state, dut.cy, dut.cx, dut.r_cnt, dut.c_cnt, dut.g_cnt, dut.gr_cnt, dut.dl,
                      w_ready, a_ready, busy, done);
        end
    end

endmodule

`default_nettype wire
