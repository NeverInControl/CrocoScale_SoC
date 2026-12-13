`timescale 1ns / 1ps

/* ===============================================================================================
 * SoC System Clock Hook (Vivado VCU118 Emulation)
 *
 * Routes the buffered system clock supplied by the top-level VCU118 MMCM/DRP wrapper to the SoC
 * core. Reset synchronization and per-domain AASD distribution are handled by soc_rst_ctrl.
 * =============================================================================================== */

module soc_clk_rst_gen (
    input  logic clk_i,
    output logic sys_clk_o
);

    assign sys_clk_o = clk_i;

endmodule
