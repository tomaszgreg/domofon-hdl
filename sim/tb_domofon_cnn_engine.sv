// tb_domofon_cnn_engine -- full-network run: blob + im2col input in a
// behavioral 32B-word memory, sequencer executes all 28 layers, final FC
// result compared word for word against the compiler golden.
//
//   vsim +BLOB=<blob> +GOLD=<dir>

`timescale 1ns/1ps
`default_nettype none

module tb_domofon_cnn_engine;

    logic clk = 0;
    logic rst_n = 0;
    always #5 clk = ~clk;

    localparam logic [31:0] BLOB_BASE = 32'h0000_0000;
    localparam logic [31:0] BUFA      = 32'h00A0_0000;
    localparam logic [31:0] BUFB      = 32'h00B0_0000;
    localparam logic [31:0] BUFIN     = 32'h00C0_0000;
    localparam logic [31:0] BUFOUT    = 32'h00D0_0000;
    localparam int          MEM_BYTES = 32'h00E0_0000;

    logic         start, busy, done;
    logic [5:0]   status_layer;
    logic         req_valid, req_ready, req_write;
    logic [31:0]  req_addr;
    logic [255:0] req_wdata;
    logic [31:0]  req_wstrb;
    logic         resp_valid;
    logic [255:0] resp_data;

    domofon_cnn_engine dut (
        .clk(clk), .rst_n(rst_n),
        .cfg_blob_base(BLOB_BASE), .cfg_bufa(BUFA), .cfg_bufb(BUFB),
        .cfg_bufin(BUFIN), .cfg_bufout(BUFOUT),
        .start(start), .busy(busy), .done(done), .status_layer(status_layer),
        .req_valid(req_valid), .req_ready(req_ready), .req_write(req_write),
        .req_addr(req_addr), .req_wdata(req_wdata), .req_wstrb(req_wstrb),
        .resp_valid(resp_valid), .resp_data(resp_data)
    );

    // ------------------------------------------------------------------
    // behavioral memory: 1-cycle-latency single-outstanding reads
    // ------------------------------------------------------------------
    byte unsigned mem [0:MEM_BYTES-1];

    assign req_ready = 1'b1;

    always @(posedge clk) begin
        resp_valid <= 1'b0;
        if (req_valid && req_ready) begin
            if (req_write) begin
                for (int b = 0; b < 32; b++)
                    if (req_wstrb[b])
                        mem[req_addr + b] <= req_wdata[b*8 +: 8];
            end else begin
                for (int b = 0; b < 32; b++)
                    resp_data[b*8 +: 8] <= mem[req_addr + b];
                resp_valid <= 1'b1;
            end
        end
    end

    // ------------------------------------------------------------------
    function automatic void load_at(input string path, input int unsigned base);
        int fd, sz, got;
        byte unsigned tmp [];
        fd = $fopen(path, "rb");
        if (fd == 0) $fatal(1, "cannot open %s", path);
        void'($fseek(fd, 0, 2));
        sz = $ftell(fd);
        void'($fseek(fd, 0, 0));
        tmp = new [sz];
        got = $fread(tmp, fd);
        if (got != sz) $fatal(1, "short read %s", path);
        $fclose(fd);
        for (int i = 0; i < sz; i++) mem[base + i] = tmp[i];
    endfunction

    byte unsigned exp_fc [];

    initial begin
        string blob_path, gold_dir;
        int errors = 0;

        if (!$value$plusargs("BLOB=%s", blob_path)) $fatal(1, "+BLOB= required");
        if (!$value$plusargs("GOLD=%s", gold_dir))  $fatal(1, "+GOLD= required");

        load_at(blob_path, BLOB_BASE);
        load_at({gold_dir, "/input_int8.bin"}, BUFIN);
        begin
            int fd, sz, got;
            fd = $fopen({gold_dir, "/fc_out_i32.bin"}, "rb");
            if (fd == 0) $fatal(1, "cannot open golden fc");
            void'($fseek(fd, 0, 2)); sz = $ftell(fd); void'($fseek(fd, 0, 0));
            exp_fc = new [sz];
            got = $fread(exp_fc, fd);
            $fclose(fd);
        end

        start = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
        repeat (2) @(negedge clk);
        start = 1;
        @(negedge clk);
        start = 0;

        wait (done);
        @(negedge clk);

        for (int unsigned i = 0; i < exp_fc.size(); i++) begin
            if (mem[BUFOUT + i] !== exp_fc[i]) begin
                if (errors < 10)
                    $display("FC MISMATCH @%0d: got %02x exp %02x",
                             i, mem[BUFOUT + i], exp_fc[i]);
                errors++;
            end
        end
        if (errors == 0)
            $display("FULL NET PASS (%0d fc bytes)", exp_fc.size());
        else
            $display("FULL NET FAIL: %0d mismatches", errors);
        $finish;
    end

    // progress + generous timeout (single-outstanding memory is slow)
    initial begin
        forever begin
            #2ms;
            $display("progress: layer=%0d state=busy=%0d t=%0t", status_layer, busy, $time);
        end
    end

    initial begin
        #400ms;
        $fatal(1, "timeout");
    end

endmodule

`default_nettype wire
