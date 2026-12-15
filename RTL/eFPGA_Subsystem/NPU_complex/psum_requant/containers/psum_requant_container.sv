`timescale 1ns / 1ps

module psum_requant_container #(
    parameter int PSUM_WIDTH       = 32,
    parameter int PSUM_WORDS       = 512,

    localparam int PSUM_ADDR_WIDTH = $clog2(PSUM_WORDS)
)(
    input  wire                                clk_i,

    // Bank A Interface (West Pins facing Slice 4)
    input  wire        [PSUM_ADDR_WIDTH-1:0]   bank_A_addr,
    input  wire                                bank_A_we,
    input  wire                                bank_A_re,
    input  wire signed [PSUM_WIDTH-1:0]        bank_A_wdata,
    output wire signed [PSUM_WIDTH-1:0]        bank_A_rdata,

    // Bank B Interface (West Pins facing Slice 4)
    input  wire        [PSUM_ADDR_WIDTH-1:0]   bank_B_addr,
    input  wire                                bank_B_we,
    input  wire                                bank_B_re,
    input  wire signed [PSUM_WIDTH-1:0]        bank_B_wdata,
    output wire signed [PSUM_WIDTH-1:0]        bank_B_rdata
);

    // -------------------------------------------------------------------------
    // Bank A Partial Sum SRAM (Accumulator Storage)
    // -------------------------------------------------------------------------
    sram_bank #(
        .DATA_WIDTH(PSUM_WIDTH),
        .DEPTH     (PSUM_WORDS),
        .DUAL_PORT (1'b0)
    ) bank_A_sram (
        .clk_i(clk_i),
        .we   (bank_A_we),
        .re   (bank_A_re),
        .addr (bank_A_addr),
        .waddr({PSUM_ADDR_WIDTH{1'b0}}),
        .wdata(bank_A_wdata),
        .rdata(bank_A_rdata)
    );

    // -------------------------------------------------------------------------
    // Bank B Partial Sum / Activation LUT SRAM
    // -------------------------------------------------------------------------
    sram_bank #(
        .DATA_WIDTH(PSUM_WIDTH),
        .DEPTH     (PSUM_WORDS),
        .DUAL_PORT (1'b0)
    ) bank_B_sram (
        .clk_i(clk_i),
        .we   (bank_B_we),
        .re   (bank_B_re),
        .addr (bank_B_addr),
        .waddr({PSUM_ADDR_WIDTH{1'b0}}),
        .wdata(bank_B_wdata),
        .rdata(bank_B_rdata)
    );

endmodule

