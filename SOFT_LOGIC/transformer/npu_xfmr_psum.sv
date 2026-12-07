// =============================================================================
// File: SOFT_LOGIC/transformer/npu_xfmr_psum.sv
// Module: npu_xfmr_psum
// Project: CrocoScale SoC — Sub-Paged (32x64) PSUM & LUT Scheduler
//
// Description:
//   Manages dual ping-pong PSUM SRAM banks (A and B) sub-paged into 8 output
//   blocks of up to 32 token/pixel rows ({n_blk[2:0], m_row[4:0]} = 0..255).
//   Supports seamless back-to-back sub-block transitions as well as drained
//   sub-block stall recovery without corrupting partial sums.
// =============================================================================

`timescale 1ns / 1ps

module npu_xfmr_psum #(
    parameter int ARRAY_WIDTH = 8,
    parameter int PSUM_WIDTH  = 32
) (
    input  wire                        [2:0] state_i,
    input  wire                        [7:0] pass_rem_i,
    input  wire                              first_fresh_pass_i,
    input  wire                        [2:0] cur_nb_i,
    input  wire                        [5:0] sub_step_i,
    input  wire                              prev_subblk_drained_i,
    input  wire                              lut_en_i,

    // Direct Drain Read Address from Streaming AXI Writer
    input  wire                        [7:0] drain_psum_addr_i,

    // AXI Reader Bias & LUT Write Port
    input  wire signed [PSUM_WIDTH-1:0]      bias_wdata_i,
    input  wire                        [2:0] bias_blk_i,
    input  wire        [ARRAY_WIDTH-1:0]     bias_we_i,
    input  wire                        [7:0] lut_addr_i,
    input  wire                        [7:0] lut_wdata_i,
    input  wire                              lut_we_i,

    // Outputs to Hardened NPU PSUM & Mode Pins
    output logic                             swap_val_o,
    output logic                             psum_lut_en_o,
    output logic       [7:0]                 psum_A_addr_o,
    output logic       [ARRAY_WIDTH-1:0]     psum_A_we_o,
    output logic signed [PSUM_WIDTH-1:0]     psum_A_wdata_o,
    output logic       [7:0]                 psum_B_addr_o,
    output logic       [ARRAY_WIDTH-1:0]     psum_B_we_o,
    output logic signed [PSUM_WIDTH-1:0]     psum_B_wdata_o
);

    localparam logic [2:0] SEQ_PRELOAD  = 3'd1;
    localparam logic [2:0] SEQ_COMPUTE  = 3'd2;
    localparam logic [2:0] SEQ_LUT_LOAD = 3'd3;
    localparam logic [2:0] SEQ_DRAIN    = 3'd4;

    wire unused_ok = &{1'b0, pass_rem_i[7:1]};

    wire swap_val = ~pass_rem_i[0];
    assign swap_val_o    = swap_val;
    assign psum_lut_en_o = (state_i == SEQ_DRAIN) && lut_en_i;

    always_comb begin
        psum_A_wdata_o = bias_wdata_i;
        psum_B_wdata_o = (state_i == SEQ_LUT_LOAD) ? $signed({24'd0, lut_wdata_i}) : bias_wdata_i;
    end

    wire       need_stagger_ramp = (cur_nb_i == 3'd0) || prev_subblk_drained_i;
    wire       in_rd_win         = !sub_step_i[5];
    wire [7:0] raw_rd_addr       = {cur_nb_i, sub_step_i[4:0]};
    wire [7:0] comp_rd_addr      = !in_rd_win         ? 8'h00 :
                                   first_fresh_pass_i ? {cur_nb_i, 5'd0} :
                                                        raw_rd_addr;

    wire [2:0] wr_nb_hi          = cur_nb_i + {2'd0, sub_step_i[5]};
    wire [7:0] lin_step          = {wr_nb_hi, sub_step_i[4:0]};
    wire [7:0] raw_wr_addr       = lin_step - 8'd9;
    wire       wr_col0_valid     = (!need_stagger_ramp || (sub_step_i >= 6'd9)) &&
                                   (sub_step_i < 6'd41);
    wire [7:0] comp_wr_addr      = wr_col0_valid ? raw_wr_addr : 8'h00;

    wire [7:0] bias_addr         = {bias_blk_i, 5'd0};

    assign psum_A_addr_o = (state_i == SEQ_PRELOAD) ? bias_addr :
                           (state_i == SEQ_DRAIN)   ? drain_psum_addr_i :
                           (state_i == SEQ_COMPUTE) ? (swap_val ? comp_wr_addr : comp_rd_addr) : 8'h00;

    assign psum_B_addr_o = (state_i == SEQ_PRELOAD)  ? bias_addr :
                           (state_i == SEQ_LUT_LOAD) ? lut_addr_i :
                           (state_i == SEQ_COMPUTE)  ? (swap_val ? comp_rd_addr : comp_wr_addr) : 8'h00;

    for (genvar gc = 0; gc < ARRAY_WIDTH; gc++) begin : gen_psum_we
        wire [5:0] col_start = 6'd9 + 6'(gc);
        wire [5:0] col_end   = 6'd41 + 6'(gc);
        wire       wr_en_gc  = (state_i == SEQ_COMPUTE) &&
                               (!need_stagger_ramp || (sub_step_i >= col_start)) &&
                               (sub_step_i < col_end);

        assign psum_A_we_o[gc] = (state_i == SEQ_PRELOAD && !swap_val) ? bias_we_i[gc] :
                                 (swap_val ? wr_en_gc : 1'b0);

        assign psum_B_we_o[gc] = (state_i == SEQ_LUT_LOAD)            ? lut_we_i :
                                 (state_i == SEQ_PRELOAD && swap_val) ? bias_we_i[gc] :
                                 (!swap_val ? wr_en_gc : 1'b0);
    end

endmodule
