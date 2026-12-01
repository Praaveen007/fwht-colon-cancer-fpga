// -----------------------------------------------------------------------------
// tdp_ram.v  -  True dual-port RAM, single clock, synchronous (registered) read.
// Read-first behaviour. Follows the Vivado TDP block-RAM inference template.
// -----------------------------------------------------------------------------
`timescale 1ns/1ps
module tdp_ram #(
    parameter AW = 11,
    parameter DW = 27
)(
    input  wire          clk,
    // port A
    input  wire          we_a,
    input  wire [AW-1:0] addr_a,
    input  wire [DW-1:0] din_a,
    output reg  [DW-1:0] dout_a,
    // port B
    input  wire          we_b,
    input  wire [AW-1:0] addr_b,
    input  wire [DW-1:0] din_b,
    output reg  [DW-1:0] dout_b
);
    (* ram_style = "block" *) reg [DW-1:0] mem [0:(1<<AW)-1];

    always @(posedge clk) begin
        if (we_a) mem[addr_a] <= din_a;
        dout_a <= mem[addr_a];
    end

    always @(posedge clk) begin
        if (we_b) mem[addr_b] <= din_b;
        dout_b <= mem[addr_b];
    end
endmodule
