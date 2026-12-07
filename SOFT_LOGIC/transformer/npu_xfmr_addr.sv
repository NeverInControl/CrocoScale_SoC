// =============================================================================
// File: SOFT_LOGIC/transformer/npu_xfmr_addr.sv
// Module: npu_xfmr_addr
// Project: CrocoScale SoC — Transformer & Sub-Paged GEMM Activation Address Driver
//
// Description:
//   Drives the 8 Activation SRAM bank read/write ports and the 8x8 crossbar
//   during preload and systolic compute:
//   - Adaptive Activation SRAM packing (act_m_mode_i) allowing K<=1024 single-call
//     tiles when M<=4, K<=512 when M<=8, K<=256 when M<=16, and K<=128 when M<=32.
//   - Power-of-two 32-step sub-block replay across active output sub-blocks with
//     staggered wavefront zero-gating on pass starts, stalls, and dummy passes.
// =============================================================================

`timescale 1ns / 1ps

module npu_xfmr_addr #(
    parameter int ARRAY_HEIGHT = 8
) (
    input  wire [2:0]  state_i,
    input  wire [1:0]  act_m_mode_i,
    input  wire [6:0]  k_grp_i,
    input  wire        is_dummy_pass_i,
    input  wire [2:0]  cur_nb_i,
    input  wire [5:0]  sub_step_i,
    input  wire        prev_subblk_drained_i,
    input  wire [10:0] cfg_k_valid_i,
    input  wire [5:0]  valid_m_i,

    // Preload Write Port from AXI Reader
    input  wire [7:0]      dma_act_we_i,
    input  wire [8:0]      dma_act_addr_i,

    // Outputs to Hardened NPU Activation SRAMs & Crossbar
    output logic [ARRAY_HEIGHT-1:0][3:0] crossbar_sel_o,
    output logic [7:0]                   comp_act_we_o,
    output logic [7:0][8:0]              comp_act_addr_o
);

    localparam logic [2:0] SEQ_COMPUTE = 3'd2;

    wire need_stagger_ramp = (cur_nb_i == 3'd0) || prev_subblk_drained_i;

    always_comb begin
        for (int r = 0; r < ARRAY_HEIGHT; r++) begin
            logic        start_ok;
            logic        end_ok;
            logic [4:0]  m_row;
            logic [10:0] k_col;
            logic        row_valid;
            logic [8:0]  sram_comp_addr;

            start_ok  = !need_stagger_ramp || (sub_step_i >= 6'(r));
            end_ok    = (sub_step_i < (6'd32 + 6'(r)));
            m_row     = sub_step_i[4:0] - 5'(r);
            k_col     = {1'b0, k_grp_i, 3'(r)};

            row_valid = (state_i == SEQ_COMPUTE) && !is_dummy_pass_i &&
                        start_ok && end_ok && ({1'b0, m_row} < valid_m_i) &&
                        (k_col < cfg_k_valid_i);

            case (act_m_mode_i)
                2'd0:    sram_comp_addr = {k_grp_i[6:0], m_row[1:0]};
                2'd1:    sram_comp_addr = {k_grp_i[5:0], m_row[2:0]};
                2'd2:    sram_comp_addr = {k_grp_i[4:0], m_row[3:0]};
                default: sram_comp_addr = {k_grp_i[3:0], m_row[4:0]};
            endcase

            crossbar_sel_o[r]  = row_valid ? 4'(r) : 4'b1000;
            comp_act_we_o[r]   = (state_i == SEQ_COMPUTE) ? 1'b0 : dma_act_we_i[r];
            comp_act_addr_o[r] = (state_i == SEQ_COMPUTE) ? sram_comp_addr : dma_act_addr_i;
        end
    end

endmodule
