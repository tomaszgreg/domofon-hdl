// tb_domofon_cnn_pw -- runs ONE pointwise (or FC) layer of the compiled
// SFace blob through domofon_cnn_pw_core in 32-pixel blocks and compares
// the output bit for bit against the compiler's golden dump.
//
//   vsim +BLOB=<sface_blob.bin> +GOLD=<golden dir> +LAYER=<n>
//
// Layer n input comes from golden layer n-1 (or input_int8.bin for n=0),
// so every run also validates the format contract end to end: descriptor
// decode, tiled weight order, chparam packing, NHWC addressing.

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_pw;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    // dut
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

    domofon_cnn_pw_core dut (.*);

    // ------------------------------------------------------------------
    // blob / golden loading
    // ------------------------------------------------------------------
    byte unsigned blob [];
    byte unsigned in_act [];
    byte unsigned exp_out [];

    function automatic int unsigned u32(input int unsigned off);
        return {blob[off+3], blob[off+2], blob[off+1], blob[off]};
    endfunction

    function automatic void load_file(input string path, ref byte unsigned dst []);
        int fd, sz, got;
        fd = $fopen(path, "rb");
        if (fd == 0) $fatal(1, "cannot open %s", path);
        void'($fseek(fd, 0, 2));
        sz = $ftell(fd);
        void'($fseek(fd, 0, 0));
        dst = new [sz];
        got = $fread(dst, fd);
        if (got != sz) $fatal(1, "short read %s: %0d/%0d", path, got, sz);
        $fclose(fd);
    endfunction

    // descriptor fields
    int unsigned kind, in_c, in_h, in_w, out_c, out_h, out_w;
    int unsigned w_addr, p_addr;
    int unsigned in_cpad, out_cpad, n_total_pix, in_tiles, oc_tiles;

    int layer;
    int errors = 0;

    // weight-beat consumption flag: reflects the posedge that just passed
    logic w_consumed;
    always @(posedge clk) w_consumed <= (w_valid && w_ready);

    // collected output bytes (written by the monitor below)
    byte unsigned got_out_mem [0:1048575];
    int unsigned cur_block_base = 0;

    task automatic run_layer();
        int unsigned n_blocks, blk, np, gpix;
        int unsigned wbytes;

        n_blocks = (n_total_pix + 31) / 32;
        wbytes = oc_tiles * in_tiles * 512;

        // preload the whole layer's chparams once
        for (int c = 0; c < out_c; c++) begin
            automatic int unsigned base = p_addr + c * 16;
            automatic logic [31:0] bias = u32(base);
            automatic logic [15:0] m_pos = {blob[base+5], blob[base+4]};
            automatic logic [15:0] m_neg_raw = {blob[base+7], blob[base+6]};
            automatic logic [5:0]  sh_pos = blob[base+8][5:0];
            automatic logic [5:0]  sh_neg = blob[base+9][5:0];
            @(negedge clk);
            par_we    = 1;
            par_waddr = 10'(c);
            par_wdata = {bias, m_pos, {m_neg_raw[15], m_neg_raw}, sh_pos, sh_neg, 20'd0};
        end
        @(negedge clk);
        par_we = 0;

        for (blk = 0; blk < n_blocks; blk++) begin
            np = (blk == n_blocks - 1 && (n_total_pix % 32) != 0)
                 ? (n_total_pix % 32) : 32;
            if (cfg_raw_out) np = 1;

            // activations for this block
            for (int p = 0; p < np; p++) begin
                gpix = blk * 32 + p;
                for (int t = 0; t < in_tiles; t++) begin
                    automatic logic [255:0] word = '0;
                    for (int b = 0; b < 32; b++)
                        word[b*8 +: 8] = in_act[gpix * in_cpad + t * 32 + b];
                    @(negedge clk);
                    act_we    = 1;
                    act_waddr = 11'(p * in_tiles + t);
                    act_wdata = word;
                end
            end
            @(negedge clk);
            act_we = 0;

            cfg_n_pix = 6'(np);
            @(negedge clk);
            start = 1;
            @(negedge clk);
            start = 0;

            // stream all weight rows for this block
            for (int unsigned off = 0; off < wbytes; off += 32) begin
                automatic logic [255:0] row = '0;
                for (int b = 0; b < 32; b++)
                    row[b*8 +: 8] = blob[w_addr + off + b];
                w_data  = row;
                w_valid = 1;
                do @(negedge clk); while (!w_consumed);
            end
            w_valid = 0;

            wait (done);
            @(negedge clk);
        end

        // compare
        for (int unsigned i = 0; i < exp_out.size(); i++) begin
            if (got_out_mem[i] !== exp_out[i]) begin
                if (errors < 12)
                    $display("MISMATCH pix=%0d ch=%0d (blockpix=%0d): got %02x exp %02x",
                             i / out_cpad, i % out_cpad, (i / out_cpad) % 32,
                             got_out_mem[i], exp_out[i]);
                errors++;
            end
        end
        if (errors == 0)
            $display("LAYER %0d PASS (%0d bytes compared)", layer, exp_out.size());
        else begin
            automatic int unsigned hist [0:31];
            automatic int unsigned hist_oct [0:7];
            for (int i = 0; i < 32; i++) hist[i] = 0;
            for (int i = 0; i < 8; i++) hist_oct[i] = 0;
            for (int unsigned i = 0; i < exp_out.size(); i++)
                if (got_out_mem[i] !== exp_out[i]) begin
                    hist[(i / out_cpad) % 32]++;
                    hist_oct[(i % out_cpad) / 16]++;
                end
            for (int i = 0; i < 32; i++)
                if (hist[i] != 0) $display("  blockpix %0d: %0d bad", i, hist[i]);
            for (int i = 0; i < 8; i++)
                if (hist_oct[i] != 0) $display("  oc_tile %0d: %0d bad", i, hist_oct[i]);
            $display("LAYER %0d FAIL: %0d mismatches", layer, errors);
        end
    endtask

    // output monitor writes into got_out_mem using block base tracked here
    always @(posedge clk) begin
        if (out_valid) begin
            if (cfg_raw_out) begin
                automatic int unsigned ch = out_oc_tile * 16 + out_lane;
                {got_out_mem[ch*4+3], got_out_mem[ch*4+2],
                 got_out_mem[ch*4+1], got_out_mem[ch*4]} = out_raw;
            end else begin
                automatic int unsigned gpix = cur_block_base + out_pix;
                for (int l = 0; l < 16; l++)
                    got_out_mem[gpix * out_cpad + out_oc_tile * 16 + l] = out_q[l*8 +: 8];
            end
        end
    end

    // track block base: bump on each done
    always @(posedge clk)
        if (done) cur_block_base <= cur_block_base + 32;

    initial begin
        string blob_path, gold_dir, tmp;
        int n_layers;

        if (!$value$plusargs("BLOB=%s", blob_path)) $fatal(1, "+BLOB= required");
        if (!$value$plusargs("GOLD=%s", gold_dir))  $fatal(1, "+GOLD= required");
        if (!$value$plusargs("LAYER=%d", layer))    $fatal(1, "+LAYER= required");

        load_file(blob_path, blob);
        if (u32(0) != 32'h4E4E4344) $fatal(1, "bad magic");
        n_layers = u32(8);
        if (layer >= n_layers) $fatal(1, "layer out of range");

        begin
            automatic int unsigned d = 64 + layer * 64;
            kind   = u32(d + 0);
            in_c   = u32(d + 4);
            in_h   = u32(d + 8);
            in_w   = u32(d + 12);
            out_c  = u32(d + 16);
            out_h  = u32(d + 20);
            out_w  = u32(d + 24);
            w_addr = u32(d + 32);
            p_addr = u32(d + 36);
        end
        if (kind == 1) $fatal(1, "layer %0d is depthwise; this TB covers pw/fc", layer);

        if (kind == 2) begin
            in_cpad     = in_c * in_h * in_w;       // NHWC-flat, already mult of 32
            in_tiles    = in_cpad / 32;
            n_total_pix = 1;
            cfg_raw_out = 1;
        end else begin
            in_cpad     = ((in_c + 31) / 32) * 32;
            in_tiles    = in_cpad / 32;
            n_total_pix = out_h * out_w;
            cfg_raw_out = 0;
        end
        out_cpad  = ((out_c + 31) / 32) * 32;
        oc_tiles  = (out_c + 15) / 16;

        cfg_in_tiles  = 12'(in_tiles);
        cfg_out_tiles = 7'(oc_tiles);

        if (layer == 0) tmp = {gold_dir, "/input_int8.bin"};
        else            $sformat(tmp, "%s/layer%0d%0d_out.bin", gold_dir,
                                 (layer - 1) / 10, (layer - 1) % 10);
        load_file(tmp, in_act);

        if (kind == 2) tmp = {gold_dir, "/fc_out_i32.bin"};
        else           $sformat(tmp, "%s/layer%0d%0d_out.bin", gold_dir,
                                layer / 10, layer % 10);
        load_file(tmp, exp_out);

        start = 0; act_we = 0; par_we = 0; w_valid = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        run_layer();

        $finish;
    end

    initial begin
        #500ms;
        $fatal(1, "timeout");
    end

endmodule

`default_nettype wire
