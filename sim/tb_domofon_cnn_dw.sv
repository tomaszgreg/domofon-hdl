// tb_domofon_cnn_dw -- runs ONE depthwise layer of the compiled SFace blob
// through domofon_cnn_dw_core tile by tile (32 channels each) and compares
// against the compiler goldens bit for bit.
//
//   vsim +BLOB=<blob> +GOLD=<dir> +LAYER=<odd n>

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_dw;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    logic [7:0]   cfg_in_w, cfg_in_h;
    logic         cfg_stride2;
    logic         start, busy, done;
    logic         w_valid, w_ready;
    logic [255:0] w_data;
    logic         par_we;
    logic [4:0]   par_waddr;
    logic [96:0]  par_wdata;
    logic         a_valid, a_ready;
    logic [255:0] a_data;
    logic         out_valid;
    logic [255:0] out_data;
    logic [7:0]   out_x, out_y;

    domofon_cnn_dw_core dut (.*);

    byte unsigned blob [];
    byte unsigned in_act [];
    byte unsigned exp_out [];
    byte unsigned got_out [0:1048575];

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
        if (got != sz) $fatal(1, "short read %s", path);
        $fclose(fd);
    endfunction

    int unsigned kind, in_c, in_h, in_w, out_c, out_h, out_w, stride;
    int unsigned w_addr, p_addr, cpad, tiles;
    int layer;
    int errors = 0;
    int unsigned cur_tile;

    // beat-taken flags: reflect the posedge that just passed
    logic w_taken, a_taken;
    always @(posedge clk) begin
        w_taken <= (w_valid && w_ready);
        a_taken <= (a_valid && a_ready);
    end

    // output monitor: channel tile cur_tile, NHWC assembly
    always @(posedge clk) begin
        if (out_valid) begin
            automatic int unsigned gpix = out_y * out_w + out_x;
            for (int c = 0; c < 32; c++)
                got_out[gpix * cpad + cur_tile * 32 + c] = out_data[c*8 +: 8];
        end
    end

    task automatic run_tile(input int unsigned t);
        cur_tile = t;
        // params for channels t*32 .. t*32+31
        for (int c = 0; c < 32; c++) begin
            automatic int unsigned base = p_addr + (t * 32 + c) * 16;
            automatic logic [31:0] bias = u32(base);
            automatic logic [15:0] m_pos = {blob[base+5], blob[base+4]};
            automatic logic [15:0] m_neg_raw = {blob[base+7], blob[base+6]};
            @(negedge clk);
            par_we    = 1;
            par_waddr = 5'(c);
            par_wdata = {bias, m_pos, {m_neg_raw[15], m_neg_raw},
                         blob[base+8][5:0], blob[base+9][5:0], 20'd0};
        end
        @(negedge clk);
        par_we = 0;

        start = 1;
        @(negedge clk);
        start = 0;

        // weights: 16 beats (channels 2r,2r+1 per beat)
        for (int r = 0; r < 16; r++) begin
            automatic logic [255:0] row = '0;
            for (int b = 0; b < 32; b++)
                row[b*8 +: 8] = blob[w_addr + (t * 32 + r * 2) * 16 + b];
            w_data  = row;
            w_valid = 1;
            do @(negedge clk); while (!w_taken);
        end
        w_valid = 0;

        // stream input pixels row-major for this tile
        for (int unsigned p = 0; p < in_h * in_w; p++) begin
            automatic logic [255:0] word = '0;
            for (int b = 0; b < 32; b++)
                word[b*8 +: 8] = in_act[p * cpad + t * 32 + b];
            a_data  = word;
            a_valid = 1;
            do @(negedge clk); while (!a_taken);
        end
        a_valid = 0;

        wait (done);
        @(negedge clk);
    endtask

    initial begin
        string blob_path, gold_dir, tmp;

        if (!$value$plusargs("BLOB=%s", blob_path)) $fatal(1, "+BLOB= required");
        if (!$value$plusargs("GOLD=%s", gold_dir))  $fatal(1, "+GOLD= required");
        if (!$value$plusargs("LAYER=%d", layer))    $fatal(1, "+LAYER= required");

        load_file(blob_path, blob);
        begin
            automatic int unsigned d = 64 + layer * 64;
            kind   = u32(d + 0);
            in_c   = u32(d + 4);
            in_h   = u32(d + 8);
            in_w   = u32(d + 12);
            out_c  = u32(d + 16);
            out_h  = u32(d + 20);
            out_w  = u32(d + 24);
            stride = u32(d + 28);
            w_addr = u32(d + 32);
            p_addr = u32(d + 36);
        end
        if (kind != 1) $fatal(1, "layer %0d is not depthwise", layer);
        cpad  = ((in_c + 31) / 32) * 32;
        tiles = cpad / 32;

        $sformat(tmp, "%s/layer%0d%0d_out.bin", gold_dir, (layer-1)/10, (layer-1)%10);
        load_file(tmp, in_act);
        $sformat(tmp, "%s/layer%0d%0d_out.bin", gold_dir, layer/10, layer%10);
        load_file(tmp, exp_out);

        cfg_in_w = 8'(in_w);
        cfg_in_h = 8'(in_h);
        cfg_stride2 = (stride == 2);

        start = 0; w_valid = 0; par_we = 0; a_valid = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);

        for (int unsigned t = 0; t < tiles; t++)
            run_tile(t);

        for (int unsigned i = 0; i < exp_out.size(); i++) begin
            if (got_out[i] !== exp_out[i]) begin
                if (errors < 10)
                    $display("MISMATCH pix=%0d ch=%0d: got %02x exp %02x",
                             i / cpad, i % cpad, got_out[i], exp_out[i]);
                errors++;
            end
        end
        if (errors == 0)
            $display("LAYER %0d PASS (%0d bytes compared)", layer, exp_out.size());
        else
            $display("LAYER %0d FAIL: %0d mismatches", layer, errors);
        $finish;
    end

    initial begin
        #500ms;
        $fatal(1, "timeout");
    end

endmodule

`default_nettype wire
