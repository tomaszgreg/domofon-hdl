// tb_domofon_cnn_pw_core -- bit-exact check for the v2 PW core against a
// behavioral reference model of dot32-per-lane + per-channel requant (int8
// mode) or raw bias-add (FC mode), matching domofon_cnn_requant.sv's math
// and docs/cnn_engine_format.md's addressing. Drives the real caller
// protocol (weight tile stream in blob order, param preload, activation
// SRAM writes, output beat capture) end to end.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_pw_core;

    localparam int MaxPix = 32;

    logic clk = 0;
    always #(3.226/2) clk = ~clk;
    logic rst_n = 0;

    logic [11:0]  cfg_in_tiles;
    logic [6:0]   cfg_out_tiles;
    logic [5:0]   cfg_n_pix;
    logic         cfg_raw_out;
    logic         start, busy, done;
    logic         act_we;
    logic [10:0]  act_waddr;
    logic [255:0] act_wdata;
    logic         par_we;
    logic [9:0]   par_waddr;
    logic [96:0]  par_wdata;
    logic         w_valid, w_ready;
    logic [255:0] w_data;
    logic         out_valid;
    logic [127:0] out_q;
    logic [31:0]  out_raw;
    logic [6:0]   out_oc_tile;
    logic [5:0]   out_pix;
    logic [3:0]   out_lane;

    domofon_cnn_pw_core #(.MaxPix(MaxPix)) dut (.*);

    // ------------------------------------------------------------------
    // model state
    // ------------------------------------------------------------------
    localparam int MaxOcTiles = 3;
    localparam int MaxIcTiles = 3;
    localparam int MaxOutCh = MaxOcTiles*16;
    localparam int MaxInCh  = MaxIcTiles*32;

    logic signed [7:0] model_w [MaxOutCh][MaxInCh];  // [out_ch][in_ch]
    logic signed [7:0] model_a [MaxPix][MaxInCh];    // [pix][in_ch]
    logic signed [31:0] model_bias [MaxOutCh];
    logic [15:0] model_mpos [MaxOutCh];
    logic signed [16:0] model_mneg [MaxOutCh];
    logic [5:0]  model_shpos [MaxOutCh], model_shneg [MaxOutCh];

    int unsigned errors = 0, checked = 0;

    // reference requant (matches domofon_cnn_requant.sv exactly -- same
    // function as tb_domofon_cnn_dw_core.sv)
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

    function automatic logic signed [31:0] ref_dot(input int ch, input int pix, input int in_c);
        automatic logic signed [31:0] s;
        s = 0;
        for (int k = 0; k < in_c; k++)
            s += 32'(16'(model_w[ch][k]) * 16'(model_a[pix][k]));
        return s;
    endfunction

    // ------------------------------------------------------------------
    // drivers
    // ------------------------------------------------------------------
    task automatic load_params(input int out_c);
        for (int c = 0; c < out_c; c++) begin
            @(negedge clk);
            par_we <= 1'b1; par_waddr <= 10'(c);
            par_wdata <= {model_bias[c], model_mpos[c], model_mneg[c],
                          model_shpos[c], model_shneg[c], 20'd0};
        end
        @(negedge clk);
        par_we <= 1'b0;
    endtask

    task automatic load_acts(input int np, input int in_tiles);
        for (int p = 0; p < np; p++) begin
            for (int t = 0; t < in_tiles; t++) begin
                automatic logic [255:0] word;
                for (int b = 0; b < 32; b++) word[b*8 +: 8] = model_a[p][t*32+b];
                @(negedge clk);
                act_we <= 1'b1; act_waddr <= 11'(p*in_tiles+t); act_wdata <= word;
            end
        end
        @(negedge clk);
        act_we <= 1'b0;
    endtask

    // blob order: [oc_tile][ic_tile][16 rows x 32B], one row per beat
    task automatic stream_weights(input int oc_tiles, input int in_tiles);
        for (int oct_i = 0; oct_i < oc_tiles; oct_i++) begin
            for (int ict_i = 0; ict_i < in_tiles; ict_i++) begin
                for (int row = 0; row < 16; row++) begin
                    automatic logic [255:0] beat;
                    for (int b = 0; b < 32; b++)
                        beat[b*8 +: 8] = model_w[oct_i*16+row][ict_i*32+b];
                    @(negedge clk);
                    w_valid <= 1'b1; w_data <= beat;
                    // w_ready is a level (high whenever the load-side
                    // double buffer slot is free) -- hold each beat across
                    // exactly one accepting posedge, same fix as the DW
                    // core's load_weights().
                    @(posedge clk);
                    while (!w_ready) @(posedge clk);
                end
            end
        end
        @(negedge clk);
        w_valid <= 1'b0;
    endtask

    task automatic check_outputs(input int oc_tiles, input int np, input int in_c, input bit raw);
        automatic int unsigned n_expected = raw ? (oc_tiles*16*np) : (oc_tiles*np);
        automatic int unsigned n_seen = 0;
        while (n_seen < n_expected) begin
            @(posedge clk);
            if (out_valid) begin
                if (raw) begin
                    automatic int ch = out_oc_tile*16 + out_lane;
                    automatic logic signed [31:0] exp = ref_dot(ch, out_pix, in_c) + model_bias[ch];
                    if (out_raw !== exp) begin
                        $display("MISMATCH raw ch=%0d pix=%0d expected=%0d got=%0d",
                                  ch, out_pix, exp, out_raw);
                        errors++;
                    end
                    checked++;
                end else begin
                    for (int l = 0; l < 16; l++) begin
                        automatic int ch = out_oc_tile*16 + l;
                        automatic logic signed [7:0] exp = ref_requant(ref_dot(ch, out_pix, in_c), ch);
                        automatic logic signed [7:0] got = out_q[l*8 +: 8];
                        if (got !== exp) begin
                            $display("MISMATCH ch=%0d pix=%0d expected=%0d got=%0d",
                                      ch, out_pix, exp, got);
                            errors++;
                        end
                    end
                    checked += 16;
                end
                n_seen++;
            end
        end
    endtask

    task automatic run_one_block(input int oc_tiles, input int in_tiles, input int np, input bit raw);
        automatic int out_c = oc_tiles*16;
        automatic int in_c  = in_tiles*32;

        for (int c = 0; c < out_c; c++) begin
            for (int k = 0; k < in_c; k++) model_w[c][k] = $urandom;
            model_bias[c]  = $urandom;
            model_mpos[c]  = $urandom_range(0, 30000);
            model_mneg[c]  = -($urandom_range(0, 30000));
            model_shpos[c] = $urandom_range(4, 20);
            model_shneg[c] = $urandom_range(4, 20);
        end
        for (int p = 0; p < np; p++)
            for (int k = 0; k < in_c; k++)
                model_a[p][k] = $urandom;

        cfg_in_tiles  <= 12'(in_tiles);
        cfg_out_tiles <= 7'(oc_tiles);
        cfg_n_pix     <= 6'(np);
        cfg_raw_out   <= raw;

        load_acts(np, in_tiles);
        load_params(out_c);

        @(negedge clk); start <= 1'b1;
        @(negedge clk); start <= 1'b0;

        fork
            stream_weights(oc_tiles, in_tiles);
            check_outputs(oc_tiles, np, in_c, raw);
        join

        do @(posedge clk); while (!done);
        $display("block done: oc_tiles=%0d in_tiles=%0d np=%0d raw=%0d",
                  oc_tiles, in_tiles, np, raw);
    endtask

    initial begin
        start = 1'b0; w_valid = 1'b0; w_data = '0;
        par_we = 1'b0; par_waddr = '0; par_wdata = '0;
        act_we = 1'b0; act_waddr = '0; act_wdata = '0;
        cfg_in_tiles = '0; cfg_out_tiles = '0; cfg_n_pix = '0; cfg_raw_out = 1'b0;
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        run_one_block(1, 1, 8, 1'b0);   // small, partial pix block
        run_one_block(2, 2, 8, 1'b0);   // multi oc/ic tile
        run_one_block(1, 3, 5, 1'b0);   // odd pix count, odd in_tiles
        run_one_block(2, 1, 1, 1'b1);   // FC-like: raw i32 output, 1 pixel
        run_one_block(1, 2, 3, 1'b1);   // raw mode, multiple pixels
        // MaxPix=16 cases (EXPERIMENT 2026-07-25: 16-pixel blocks + 4x drain)
        run_one_block(2, 2, 16, 1'b0);  // full 16-pixel block
        run_one_block(1, 2, 11, 1'b0);  // partial block above old max of 8
        run_one_block(1, 1, 16, 1'b1);  // raw mode at full old block size
        // MaxPix=32 cases (2026-07-26: acc[] in MLAB unblocked the bigger block)
        run_one_block(2, 2, 32, 1'b0);  // full 32-pixel block
        run_one_block(1, 2, 17, 1'b0);  // partial block just above the old max
        run_one_block(1, 1, 31, 1'b0);  // odd partial block at the new limit
        run_one_block(1, 1, 32, 1'b1);  // raw mode at full new block size

        $display("PW CORE TEST DONE: checked=%0d errors=%0d", checked, errors);
        if (errors == 0) $display("PW CORE TEST PASS");
        else              $display("PW CORE TEST FAIL");
        $finish;
    end

    initial begin
        #2000000;
        $display("PW CORE TEST TIMEOUT at state=%0d oct=%0d ict=%0d pix=%0d kk=%0d dpix=%0d dlane=%0d w_ready=%b busy=%b done=%b",
                  dut.state, dut.oct, dut.ict, dut.pix, dut.kk, dut.dpix, dut.dlane, w_ready, busy, done);
        $finish;
    end

endmodule

`default_nettype wire
