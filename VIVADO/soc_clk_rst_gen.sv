`timescale 1ns / 1ps

/* ===============================================================================================
 * SoC Clock & Reset Synchronizer (Vivado VCU118 Emulation)
 *
 * Routes the buffered system clock supplied by the top-level VCU118 MMCM/DRP wrapper and
 * provides a 2-stage async-assert, sync-deassert active-low reset synchronizer with ASYNC_REG
 * placement constraints for metastability hardening.
 * =============================================================================================== */

module soc_clk_rst_gen (
    input  logic clk_i,
    input  logic rstn_i,
    output logic sys_clk_o,
    output logic sys_rstn_o,
    output logic sys_rst_o
);

    assign sys_clk_o = clk_i;

    (* ASYNC_REG = "TRUE" *) logic rst_sync_0;
    (* ASYNC_REG = "TRUE" *) logic rst_sync_1;

    always_ff @(posedge sys_clk_o or negedge rstn_i) begin
        if (!rstn_i) begin
            rst_sync_0 <= 1'b0;
            rst_sync_1 <= 1'b0;
        end else begin
            rst_sync_0 <= 1'b1;
            rst_sync_1 <= rst_sync_0;
        end
    end

    assign sys_rstn_o = rst_sync_1;
    assign sys_rst_o  = ~rst_sync_1;

endmodule

