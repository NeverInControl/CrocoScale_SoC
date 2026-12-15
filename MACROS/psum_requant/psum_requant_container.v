`timescale 1ns / 1ps

/* ===============================================================================================
 * Partial Sum Dual-SRAM Container Hard Macro Blackbox Model
 * Drop-in replacement for RTL psum_requant_container.sv
 * =============================================================================================== */

(* blackbox *)
module psum_requant_container #(
    parameter integer PSUM_WIDTH       = 32,
    parameter integer PSUM_WORDS       = 512,
    parameter integer PSUM_ADDR_WIDTH  = $clog2(PSUM_WORDS)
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

    assign bank_A_rdata = {PSUM_WIDTH{1'b0}};
    assign bank_B_rdata = {PSUM_WIDTH{1'b0}};

endmodule

