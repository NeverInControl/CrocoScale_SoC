`timescale 1ns / 1ps

/* ===============================================================================================
 * SoC System Clock Hook (Default / Simulation / ASIC)
 *
 * Routes the external system clock to the SoC core. Reset synchronization and per-domain AASD
 * distribution are handled by soc_rst_ctrl.
 * =============================================================================================== */

module soc_clk_rst_gen (
    input  logic clk_i,
    output logic sys_clk_o
);

    assign sys_clk_o = clk_i;

endmodule
