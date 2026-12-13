`timescale 1ns / 1ps

/* ===============================================================================================
 * IHP 130nm CMOS5L Single-Port (1P) & True Dual-Port (2P) SRAM Hard Macro Blackbox Models
 * Process: IHP 130nm CMOS5L (sg13cmos5l)
 * =============================================================================================== */

/* 1024x8 Single-Port SRAM Macro (Activation Memory - V2 Default 1P) */
(* blackbox *)
module RM_IHPSG13_1P_1024x8_c2_bm_bist (
    input  wire        A_CLK,
    input  wire        A_MEN,
    input  wire        A_WEN,
    input  wire        A_REN,
    input  wire [9:0]  A_ADDR,
    input  wire [7:0]  A_DIN,
    input  wire        A_DLY,
    output reg  [7:0]  A_DOUT,
    input  wire [7:0]  A_BM,

    input  wire        A_BIST_CLK,
    input  wire        A_BIST_EN,
    input  wire        A_BIST_MEN,
    input  wire        A_BIST_WEN,
    input  wire        A_BIST_REN,
    input  wire [9:0]  A_BIST_ADDR,
    input  wire [7:0]  A_BIST_DIN,
    input  wire [7:0]  A_BIST_BM
);

    reg [7:0] mem [0:1023];

    always @(posedge A_CLK) begin
        if (A_MEN && A_WEN) begin
            mem[A_ADDR] <= (A_DIN & A_BM) | (mem[A_ADDR] & ~A_BM);
        end
        if (A_MEN && A_REN) begin
            A_DOUT <= mem[A_ADDR];
        end
    end

endmodule

/* 512x8 Single-Port SRAM Macro (Activation Memory - Half-Size Option 1P) */
(* blackbox *)
module RM_IHPSG13_1P_512x8_c3_bm_bist (
    input  wire        A_CLK,
    input  wire        A_MEN,
    input  wire        A_WEN,
    input  wire        A_REN,
    input  wire [8:0]  A_ADDR,
    input  wire [7:0]  A_DIN,
    input  wire        A_DLY,
    output reg  [7:0]  A_DOUT,
    input  wire [7:0]  A_BM,

    input  wire        A_BIST_CLK,
    input  wire        A_BIST_EN,
    input  wire        A_BIST_MEN,
    input  wire        A_BIST_WEN,
    input  wire        A_BIST_REN,
    input  wire [8:0]  A_BIST_ADDR,
    input  wire [7:0]  A_BIST_DIN,
    input  wire [7:0]  A_BIST_BM
);

    reg [7:0] mem [0:511];

    always @(posedge A_CLK) begin
        if (A_MEN && A_WEN) begin
            mem[A_ADDR] <= (A_DIN & A_BM) | (mem[A_ADDR] & ~A_BM);
        end
        if (A_MEN && A_REN) begin
            A_DOUT <= mem[A_ADDR];
        end
    end

endmodule

/* 512x16 True Dual-Port SRAM Macro (Byte-Masked as 1024x8 1R1W Activation Memory - V2 2P) */
(* blackbox *)
module RM_IHPSG13_2P_512x16_c2_bm_bist (
    input  wire        A_CLK,
    input  wire        A_MEN,
    input  wire        A_WEN,
    input  wire        A_REN,
    input  wire [8:0]  A_ADDR,
    input  wire [15:0] A_DIN,
    input  wire        A_DLY,
    output reg  [15:0] A_DOUT,
    input  wire [15:0] A_BM,
    input  wire        A_BIST_CLK,
    input  wire        A_BIST_EN,
    input  wire        A_BIST_MEN,
    input  wire        A_BIST_WEN,
    input  wire        A_BIST_REN,
    input  wire [8:0]  A_BIST_ADDR,
    input  wire [15:0] A_BIST_DIN,
    input  wire [15:0] A_BIST_BM,

    input  wire        B_CLK,
    input  wire        B_MEN,
    input  wire        B_WEN,
    input  wire        B_REN,
    input  wire [8:0]  B_ADDR,
    input  wire [15:0] B_DIN,
    input  wire        B_DLY,
    output reg  [15:0] B_DOUT,
    input  wire [15:0] B_BM,
    input  wire        B_BIST_CLK,
    input  wire        B_BIST_EN,
    input  wire        B_BIST_MEN,
    input  wire        B_BIST_WEN,
    input  wire        B_BIST_REN,
    input  wire [8:0]  B_BIST_ADDR,
    input  wire [15:0] B_BIST_DIN,
    input  wire [15:0] B_BIST_BM
);

    reg [15:0] mem [0:511];

    always @(posedge A_CLK) begin
        if (A_MEN && A_WEN) begin
            mem[A_ADDR] <= (A_DIN & A_BM) | (mem[A_ADDR] & ~A_BM);
        end
        if (A_MEN && A_REN) begin
            A_DOUT <= mem[A_ADDR];
        end
    end

    always @(posedge B_CLK) begin
        if (B_MEN && B_WEN) begin
            mem[B_ADDR] <= (B_DIN & B_BM) | (mem[B_ADDR] & ~B_BM);
        end
        if (B_MEN && B_REN) begin
            B_DOUT <= mem[B_ADDR];
        end
    end

endmodule

/* 512x8 True Dual-Port SRAM Macro (Activation Memory - Half-Size Option 2P) */
(* blackbox *)
module RM_IHPSG13_2P_512x8_c2_bm_bist (
    input  wire        A_CLK,
    input  wire        A_MEN,
    input  wire        A_WEN,
    input  wire        A_REN,
    input  wire [8:0]  A_ADDR,
    input  wire [7:0]  A_DIN,
    input  wire        A_DLY,
    output reg  [7:0]  A_DOUT,
    input  wire [7:0]  A_BM,
    input  wire        A_BIST_CLK,
    input  wire        A_BIST_EN,
    input  wire        A_BIST_MEN,
    input  wire        A_BIST_WEN,
    input  wire        A_BIST_REN,
    input  wire [8:0]  A_BIST_ADDR,
    input  wire [7:0]  A_BIST_DIN,
    input  wire [7:0]  A_BIST_BM,

    input  wire        B_CLK,
    input  wire        B_MEN,
    input  wire        B_WEN,
    input  wire        B_REN,
    input  wire [8:0]  B_ADDR,
    input  wire [7:0]  B_DIN,
    input  wire        B_DLY,
    output reg  [7:0]  B_DOUT,
    input  wire [7:0]  B_BM,
    input  wire        B_BIST_CLK,
    input  wire        B_BIST_EN,
    input  wire        B_BIST_MEN,
    input  wire        B_BIST_WEN,
    input  wire        B_BIST_REN,
    input  wire [8:0]  B_BIST_ADDR,
    input  wire [7:0]  B_BIST_DIN,
    input  wire [7:0]  B_BIST_BM
);

    reg [7:0] mem [0:511];

    always @(posedge A_CLK) begin
        if (A_MEN && A_WEN) begin
            mem[A_ADDR] <= (A_DIN & A_BM) | (mem[A_ADDR] & ~A_BM);
        end
        if (A_MEN && A_REN) begin
            A_DOUT <= mem[A_ADDR];
        end
    end

    always @(posedge B_CLK) begin
        if (B_MEN && B_WEN) begin
            mem[B_ADDR] <= (B_DIN & B_BM) | (mem[B_ADDR] & ~B_BM);
        end
        if (B_MEN && B_REN) begin
            B_DOUT <= mem[B_ADDR];
        end
    end

endmodule

/* 512x32 Single-Port SRAM Macro (Partial Sum Memory - V2 Default) */
(* blackbox *)
module RM_IHPSG13_1P_512x32_c2_bm_bist (
    input  wire        A_CLK,
    input  wire        A_MEN,
    input  wire        A_WEN,
    input  wire        A_REN,
    input  wire [8:0]  A_ADDR,
    input  wire [31:0] A_DIN,
    input  wire        A_DLY,
    output reg  [31:0] A_DOUT,
    input  wire [31:0] A_BM,

    input  wire        A_BIST_CLK,
    input  wire        A_BIST_EN,
    input  wire        A_BIST_MEN,
    input  wire        A_BIST_WEN,
    input  wire        A_BIST_REN,
    input  wire [8:0]  A_BIST_ADDR,
    input  wire [31:0] A_BIST_DIN,
    input  wire [31:0] A_BIST_BM
);

    reg [31:0] mem [0:511];

    always @(posedge A_CLK) begin
        if (A_MEN && A_WEN) begin
            mem[A_ADDR] <= (A_DIN & A_BM) | (mem[A_ADDR] & ~A_BM);
        end
        if (A_MEN && A_REN) begin
            A_DOUT <= mem[A_ADDR];
        end
    end

endmodule

/* 256x32 Single-Port SRAM Macro (Partial Sum Memory - Half-Size Option) */
(* blackbox *)
module RM_IHPSG13_1P_256x32_c2_bm_bist (
    input  wire        A_CLK,
    input  wire        A_MEN,
    input  wire        A_WEN,
    input  wire        A_REN,
    input  wire [7:0]  A_ADDR,
    input  wire [31:0] A_DIN,
    input  wire        A_DLY,
    output reg  [31:0] A_DOUT,
    input  wire [31:0] A_BM,

    input  wire        A_BIST_CLK,
    input  wire        A_BIST_EN,
    input  wire        A_BIST_MEN,
    input  wire        A_BIST_WEN,
    input  wire        A_BIST_REN,
    input  wire [7:0]  A_BIST_ADDR,
    input  wire [31:0] A_BIST_DIN,
    input  wire [31:0] A_BIST_BM
);

    reg [31:0] mem [0:255];

    always @(posedge A_CLK) begin
        if (A_MEN && A_WEN) begin
            mem[A_ADDR] <= (A_DIN & A_BM) | (mem[A_ADDR] & ~A_BM);
        end
        if (A_MEN && A_REN) begin
            A_DOUT <= mem[A_ADDR];
        end
    end

endmodule
