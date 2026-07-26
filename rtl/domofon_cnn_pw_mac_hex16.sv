// domofon_cnn_pw_mac_hex16 -- 16 parallel domofon_cnn_pw_mac_lane instances
// (v1's actual PW lane count), purely for standalone Fmax testing. Same
// reasoning as domofon_cnn_dw_mac_octet: a single isolated lane can't test
// for cross-instance DSP/accumulate sharing, only multiple real instances
// placed together can. Independent, unrelated inputs per lane.

`default_nettype none

module domofon_cnn_pw_mac_hex16 (
    input  wire         clk,
    input  wire         rst_n,

    input  wire  [15:0] first,
    input  wire  [15:0] valid,
    input  wire  [2:0]  pix [16],
    input  wire signed [7:0] w [16][16],
    input  wire signed [7:0] a [16][16],

    input  wire  [15:0] drain_rd,
    input  wire  [2:0]  rd_pix [16],
    output logic signed [31:0] rd_data [16]
);

    genvar g;
    generate
        for (g = 0; g < 16; g++) begin : g_lane
            domofon_cnn_pw_mac_lane u_lane (
                .clk(clk), .rst_n(rst_n),
                .first(first[g]), .valid(valid[g]), .pix(5'(pix[g])),
                .w(w[g]), .a(a[g]),
                .drain_rd(drain_rd[g]), .rd_pix(5'(rd_pix[g])),
                .rd_data(rd_data[g])
            );
        end
    endgenerate

endmodule

`default_nettype wire
