`timescale 1ns / 1ps

module act_bank_container #(
    parameter int ACTIVATION_WIDTH = 8,
    parameter bit ACT_DUAL_PORT    = 1'b1,
    parameter int ACT_WORDS        = ACT_DUAL_PORT ? 512 : 1024,
    parameter int WEIGHT_WIDTH     = 8,
    parameter int XBAR_SEL_WIDTH   = 4,

    localparam int ACT_ADDR_WIDTH  = $clog2(ACT_WORDS)
)(
    // West Interface (facing Slice 2 / eFPGA Fabric)
    input  wire                                           clk_i,
    input  wire                                           act_we,
    input  wire                                           act_re,
    input  wire        [ACT_ADDR_WIDTH-1:0]               act_addr,
    input  wire        [ACT_ADDR_WIDTH-1:0]               act_waddr,
    input  wire signed [ACTIVATION_WIDTH-1:0]             act_wdata,
    output wire signed [ACTIVATION_WIDTH-1:0]             act_rdata_west,

    input  wire signed [WEIGHT_WIDTH-1:0]                 weight_in_west,
    input  wire                                           weight_shift_en_west,
    input  wire        [XBAR_SEL_WIDTH-1:0]               xbar_sel_west,

    // East Interface (facing Slice 4 / Compute Core)
    output wire                                           clk_o,
    output wire signed [ACTIVATION_WIDTH-1:0]             act_rdata_east,
    output wire signed [WEIGHT_WIDTH-1:0]                 weight_in_east,
    output wire                                           weight_shift_en_east,
    output wire        [XBAR_SEL_WIDTH-1:0]               xbar_sel_east
);

    wire signed [ACTIVATION_WIDTH-1:0] sram_rdata;

    sram_bank #(
        .DATA_WIDTH(ACTIVATION_WIDTH),
        .DEPTH     (ACT_WORDS),
        .DUAL_PORT (ACT_DUAL_PORT)
    ) act_sram_inst (
        .clk_i(clk_i),
        .we   (act_we),
        .re   (act_re),
        .addr (act_addr),
        .waddr(act_waddr),
        .wdata(act_wdata),
        .rdata(sram_rdata)
    );

    // Local SRAM read data drives both West (Fabric readback) and East (Compute Core)
    assign act_rdata_west = sram_rdata;
    assign act_rdata_east = sram_rdata;

    // Clock feedthrough to East side
    assign clk_o = clk_i;

    // West-to-East feedthrough channels
    assign weight_in_east       = weight_in_west;
    assign weight_shift_en_east = weight_shift_en_west;
    assign xbar_sel_east        = xbar_sel_west;

endmodule
