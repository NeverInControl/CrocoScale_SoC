`timescale 1ns / 1ps

module psum_requant_top #(
    parameter int ARRAY_WIDTH      = 8,
    parameter int PSUM_WIDTH       = 32,
    parameter int PSUM_WORDS       = 512,

    localparam int PSUM_ADDR_WIDTH = $clog2(PSUM_WORDS)
)(
    input  wire                                               clk_i,

    // Bank A Vectorized Physical Interface
    input  wire        [ARRAY_WIDTH-1:0][PSUM_ADDR_WIDTH-1:0] bank_A_addr,
    input  wire        [ARRAY_WIDTH-1:0]                      bank_A_we,
    input  wire        [ARRAY_WIDTH-1:0]                      bank_A_re,
    input  wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]      bank_A_wdata,
    output wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]      bank_A_rdata,

    // Bank B Vectorized Physical Interface
    input  wire        [ARRAY_WIDTH-1:0][PSUM_ADDR_WIDTH-1:0] bank_B_addr,
    input  wire        [ARRAY_WIDTH-1:0]                      bank_B_we,
    input  wire        [ARRAY_WIDTH-1:0]                      bank_B_re,
    input  wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]      bank_B_wdata,
    output wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]      bank_B_rdata
);

    genvar c;
    generate
        for (c = 0; c < ARRAY_WIDTH; c++) begin : gen_containers
            psum_requant_container #(
                .PSUM_WIDTH(PSUM_WIDTH),
                .PSUM_WORDS(PSUM_WORDS)
            ) container_inst (
                .clk_i       (clk_i),
                .bank_A_addr (bank_A_addr[c]),
                .bank_A_we   (bank_A_we[c]),
                .bank_A_re   (bank_A_re[c]),
                .bank_A_wdata(bank_A_wdata[c]),
                .bank_A_rdata(bank_A_rdata[c]),
                .bank_B_addr (bank_B_addr[c]),
                .bank_B_we   (bank_B_we[c]),
                .bank_B_re   (bank_B_re[c]),
                .bank_B_wdata(bank_B_wdata[c]),
                .bank_B_rdata(bank_B_rdata[c])
            );
        end
    endgenerate

endmodule

