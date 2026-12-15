`timescale 1ns / 1ps

module sram_bank #(
    parameter int DATA_WIDTH = 8,
    parameter int DEPTH      = 1024,
    parameter bit DUAL_PORT  = 1'b0,
    parameter int ADDR_WIDTH = $clog2(DEPTH)
)(
    input  wire                          clk_i,
    input  wire                          we,
    input  wire                          re,
    input  wire         [ADDR_WIDTH-1:0] addr,
    input  wire         [ADDR_WIDTH-1:0] waddr,
    input  wire signed  [DATA_WIDTH-1:0] wdata,
    output logic signed [DATA_WIDTH-1:0] rdata
);

    reg signed [DATA_WIDTH-1:0] mem [0:DEPTH-1];

    generate
        if (DUAL_PORT) begin : gen_2p
            always_ff @(posedge clk_i) begin
                if (we) begin
                    mem[waddr] <= wdata;
                end
                if (re) begin
                    rdata <= mem[addr];
                end
            end
        end else begin : gen_1p
            always_ff @(posedge clk_i) begin
                if (we) begin
                    mem[addr] <= wdata;
                end else if (re) begin
                    rdata <= mem[addr];
                end
            end
        end
    endgenerate

endmodule
