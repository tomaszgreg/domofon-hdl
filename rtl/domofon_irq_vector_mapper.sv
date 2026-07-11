`timescale 1ns/1ps

module domofon_irq_vector_mapper (
  input  logic        clk,
  input  logic        reset,

  input  logic        receiver0_irq,
  input  logic        receiver1_irq,
  input  logic        receiver2_irq,
  input  logic        receiver3_irq,

  output logic [31:0] sender_irq
);
  always_comb begin
    sender_irq = 32'd0;
    sender_irq[1] = receiver0_irq; // button_pio_irq
    sender_irq[0] = receiver1_irq; // dipsw_pio_irq
    sender_irq[2] = receiver2_irq; // domofon DMA read
    sender_irq[3] = receiver3_irq; // domofon DMA write
  end
endmodule
