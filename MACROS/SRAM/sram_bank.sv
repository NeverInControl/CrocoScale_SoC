`timescale 1ns / 1ps

/* ===============================================================================================
 * IHP 130nm CMOS5L Single-Port (1P) & True Dual-Port (2P) SRAM Hard Macro Wrapper
 * Process: IHP 130nm CMOS5L (sg13cmos5l)
 * Drop-in replacement for RTL sram_bank.sv when targeting ASIC foundry hard macros.
 * =============================================================================================== */

module sram_bank #(
    parameter int DATA_WIDTH = 8,
    parameter int DEPTH      = 1024,
    parameter bit DUAL_PORT  = 1'b0,
    parameter int ADDR_WIDTH = $clog2(DEPTH)
)(
    input  wire                         clk_i,
    input  wire                         we,
    input  wire        [ADDR_WIDTH-1:0] addr,
    input  wire        [ADDR_WIDTH-1:0] waddr,
    input  wire signed [DATA_WIDTH-1:0] wdata,
    output wire signed [DATA_WIDTH-1:0] rdata
);

    localparam bit DLY_TIE = 1'b1; // Required 1'b1 tie-off per IHP sg13cmos5l specification

    generate
        if (DUAL_PORT && DEPTH == 1024 && DATA_WIDTH == 8) begin : gen_ihp_2p_1024x8
            // Byte-masked RM_IHPSG13_2P_512x16: Port A = Read, Port B = Byte-Masked Write
            wire [15:0] dout_16;
            reg         raddr_msb_q;

            always_ff @(posedge clk_i) begin
                raddr_msb_q <= addr[9];
            end

            RM_IHPSG13_2P_512x16_c2_bm_bist u_sram_2p_512x16 (
                .A_CLK       (clk_i),
                .A_MEN       (1'b1),
                .A_WEN       (1'b0),
                .A_REN       (1'b1),
                .A_ADDR      (addr[8:0]),
                .A_DIN       (16'd0),
                .A_DLY       (DLY_TIE),
                .A_DOUT      (dout_16),
                .A_BM        (16'd0),
                .A_BIST_CLK  (1'b0),
                .A_BIST_EN   (1'b0),
                .A_BIST_MEN  (1'b0),
                .A_BIST_WEN  (1'b0),
                .A_BIST_REN  (1'b0),
                .A_BIST_ADDR (9'd0),
                .A_BIST_DIN  (16'd0),
                .A_BIST_BM   (16'd0),

                .B_CLK       (clk_i),
                .B_MEN       (we),
                .B_WEN       (we),
                .B_REN       (1'b0),
                .B_ADDR      (waddr[8:0]),
                .B_DIN       ({wdata[7:0], wdata[7:0]}),
                .B_DLY       (DLY_TIE),
                .B_DOUT      (),
                .B_BM        (waddr[9] ? 16'hFF00 : 16'h00FF),
                .B_BIST_CLK  (1'b0),
                .B_BIST_EN   (1'b0),
                .B_BIST_MEN  (1'b0),
                .B_BIST_WEN  (1'b0),
                .B_BIST_REN  (1'b0),
                .B_BIST_ADDR (9'd0),
                .B_BIST_DIN  (16'd0),
                .B_BIST_BM   (16'd0)
            );

            assign rdata = raddr_msb_q ? dout_16[15:8] : dout_16[7:0];

        end else if (DUAL_PORT && DEPTH == 512 && DATA_WIDTH == 8) begin : gen_ihp_2p_512x8
            RM_IHPSG13_2P_512x8_c2_bm_bist u_sram_2p_512x8 (
                .A_CLK       (clk_i),
                .A_MEN       (1'b1),
                .A_WEN       (1'b0),
                .A_REN       (1'b1),
                .A_ADDR      (addr[8:0]),
                .A_DIN       (8'd0),
                .A_DLY       (DLY_TIE),
                .A_DOUT      (rdata[7:0]),
                .A_BM        (8'd0),
                .A_BIST_CLK  (1'b0),
                .A_BIST_EN   (1'b0),
                .A_BIST_MEN  (1'b0),
                .A_BIST_WEN  (1'b0),
                .A_BIST_REN  (1'b0),
                .A_BIST_ADDR (9'd0),
                .A_BIST_DIN  (8'd0),
                .A_BIST_BM   (8'd0),

                .B_CLK       (clk_i),
                .B_MEN       (we),
                .B_WEN       (we),
                .B_REN       (1'b0),
                .B_ADDR      (waddr[8:0]),
                .B_DIN       (wdata[7:0]),
                .B_DLY       (DLY_TIE),
                .B_DOUT      (),
                .B_BM        (8'hFF),
                .B_BIST_CLK  (1'b0),
                .B_BIST_EN   (1'b0),
                .B_BIST_MEN  (1'b0),
                .B_BIST_WEN  (1'b0),
                .B_BIST_REN  (1'b0),
                .B_BIST_ADDR (9'd0),
                .B_BIST_DIN  (8'd0),
                .B_BIST_BM   (8'd0)
            );

        end else if (!DUAL_PORT && DEPTH == 1024 && DATA_WIDTH == 8) begin : gen_ihp_1p_1024x8
            RM_IHPSG13_1P_1024x8_c2_bm_bist u_sram_1p_1024x8 (
                .A_CLK       (clk_i),
                .A_MEN       (1'b1),
                .A_WEN       (we),
                .A_REN       (~we),
                .A_ADDR      (addr[9:0]),
                .A_DIN       (wdata[7:0]),
                .A_DLY       (DLY_TIE),
                .A_DOUT      (rdata[7:0]),
                .A_BM        (8'hFF),
                .A_BIST_CLK  (1'b0),
                .A_BIST_EN   (1'b0),
                .A_BIST_MEN  (1'b0),
                .A_BIST_WEN  (1'b0),
                .A_BIST_REN  (1'b0),
                .A_BIST_ADDR (10'd0),
                .A_BIST_DIN  (8'd0),
                .A_BIST_BM   (8'd0)
            );

        end else if (!DUAL_PORT && DEPTH == 512 && DATA_WIDTH == 8) begin : gen_ihp_1p_512x8
            RM_IHPSG13_1P_512x8_c3_bm_bist u_sram_1p_512x8 (
                .A_CLK       (clk_i),
                .A_MEN       (1'b1),
                .A_WEN       (we),
                .A_REN       (~we),
                .A_ADDR      (addr[8:0]),
                .A_DIN       (wdata[7:0]),
                .A_DLY       (DLY_TIE),
                .A_DOUT      (rdata[7:0]),
                .A_BM        (8'hFF),
                .A_BIST_CLK  (1'b0),
                .A_BIST_EN   (1'b0),
                .A_BIST_MEN  (1'b0),
                .A_BIST_WEN  (1'b0),
                .A_BIST_REN  (1'b0),
                .A_BIST_ADDR (9'd0),
                .A_BIST_DIN  (8'd0),
                .A_BIST_BM   (8'd0)
            );

        end else if (!DUAL_PORT && DEPTH == 512 && DATA_WIDTH == 32) begin : gen_ihp_1p_512x32
            RM_IHPSG13_1P_512x32_c2_bm_bist u_sram_1p_512x32 (
                .A_CLK       (clk_i),
                .A_MEN       (1'b1),
                .A_WEN       (we),
                .A_REN       (~we),
                .A_ADDR      (addr[8:0]),
                .A_DIN       (wdata[31:0]),
                .A_DLY       (DLY_TIE),
                .A_DOUT      (rdata[31:0]),
                .A_BM        (32'hFFFF_FFFF),
                .A_BIST_CLK  (1'b0),
                .A_BIST_EN   (1'b0),
                .A_BIST_MEN  (1'b0),
                .A_BIST_WEN  (1'b0),
                .A_BIST_REN  (1'b0),
                .A_BIST_ADDR (9'd0),
                .A_BIST_DIN  (32'd0),
                .A_BIST_BM   (32'd0)
            );

        end else if (!DUAL_PORT && DEPTH == 256 && DATA_WIDTH == 32) begin : gen_ihp_1p_256x32
            RM_IHPSG13_1P_256x32_c2_bm_bist u_sram_1p_256x32 (
                .A_CLK       (clk_i),
                .A_MEN       (1'b1),
                .A_WEN       (we),
                .A_REN       (~we),
                .A_ADDR      (addr[7:0]),
                .A_DIN       (wdata[31:0]),
                .A_DLY       (DLY_TIE),
                .A_DOUT      (rdata[31:0]),
                .A_BM        (32'hFFFF_FFFF),
                .A_BIST_CLK  (1'b0),
                .A_BIST_EN   (1'b0),
                .A_BIST_MEN  (1'b0),
                .A_BIST_WEN  (1'b0),
                .A_BIST_REN  (1'b0),
                .A_BIST_ADDR (8'd0),
                .A_BIST_DIN  (32'd0),
                .A_BIST_BM   (32'd0)
            );

        end else begin : gen_unsupported_config
            assign rdata = {DATA_WIDTH{1'b0}};
        end
    endgenerate

endmodule
