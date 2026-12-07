// =============================================================================
// File: SOFT_LOGIC/transformer/npu_xfmr_fsm.sv
// Module: npu_xfmr_fsm
// Project: CrocoScale SoC — Transformer & Sub-Paged GEMM Central FSM
//
// Description:
//   Orchestrates execution states (IDLE, PRELOAD, COMPUTE, LUT_LOAD, DRAIN)
//   for the zero-soft-RAM sub-paged (32x64) Transformer/GEMM controller:
//   - Short-row (valid_m <= 8) 28-cycle sub-block & early final-pass tail
//     advancement alongside full 32-row power-of-two progression.
//   - Autonomous N-tile sweeping (auto_tn_en) chaining consecutive 64-col
//     output tiles inside hardware without CPU IRQ intervention.
//   - Extended pass counter supporting up to 128 passes (K <= 1024) in a
//     single invocation alongside odd-pass ACC_CONT parity preservation.
// =============================================================================

`timescale 1ns / 1ps

module npu_xfmr_fsm (
    input  wire       clk_i,
    input  wire       rst_n,

    // Control & Geometry Configuration
    input  wire       start_i,
    input  wire       start_drain_i,
    input  wire       auto_drain_i,
    input  wire       acc_cont_i,
    input  wire       lut_en_i,
    input  wire       auto_tn_en_i,
    input  wire       is_last_tn_i,
    input  wire       short_m_i,
    input  wire [2:0] n_blks_m1_i,
    input  wire [6:0] k_passes_m1_i,

    // Handshake Inputs from Reader & Writer Engines
    input  wire       preload_ready_i,
    input  wire       w_blk_ready_i,
    input  wire       lut_load_done_i,
    input  wire       quant_blk_ready_i,
    input  wire       blk_wb_done_i,

    // Sequencer State & Status Outputs
    output logic [2:0] state_o,
    output logic       busy_o,
    output logic       done_o,
    output wire        next_tn_pulse_o,

    // Pass & Sub-Block Progression Outputs
    output logic [7:0] pass_rem_o,
    output logic [6:0] k_grp_o,
    output logic       is_dummy_pass_o,
    output logic       first_fresh_pass_o,
    output logic [2:0] cur_nb_o,
    output logic [5:0] sub_step_o,
    output logic       prev_subblk_drained_o,

    // Drain Sub-Block & Handshake Outputs
    output logic [2:0] drain_blk_o,
    output logic       drain_quant_req_o,
    output logic       drain_wb_req_o,

    // Strobe Pulses
    output logic       swap_weights_o
);

    localparam logic [2:0] SEQ_IDLE     = 3'd0;
    localparam logic [2:0] SEQ_PRELOAD  = 3'd1;
    localparam logic [2:0] SEQ_COMPUTE  = 3'd2;
    localparam logic [2:0] SEQ_LUT_LOAD = 3'd3;
    localparam logic [2:0] SEQ_DRAIN    = 3'd4;

    localparam logic [1:0] DR_LOAD_Q = 2'd0;
    localparam logic [1:0] DR_SETTLE = 2'd1;
    localparam logic [1:0] DR_WB_BLK = 2'd2;

    logic [2:0] state_reg;
    logic [7:0] pass_rem;
    logic [6:0] k_grp;
    logic       need_dummy_tail;
    logic       first_fresh_pass;
    logic [2:0] cur_nb;
    logic [5:0] sub_step;
    logic       prev_subblk_drained;

    logic [1:0] dr_substate;
    logic [2:0] drain_blk;
    logic       settle_cnt;

    wire       odd_cont_fix       = acc_cont_i && (k_passes_m1_i[0] == 1'b0);
    wire [7:0] init_rem           = {1'b0, k_passes_m1_i} + {7'd0, odd_cont_fix};

    wire       is_last_nb         = (cur_nb == n_blks_m1_i);
    wire       is_final_pass      = (pass_rem == 8'd0);
    wire       is_dummy_pass      = need_dummy_tail && is_final_pass;
    wire       next_pass_is_dummy = need_dummy_tail && (pass_rem == 8'd1);

    wire       preload_done       = (state_reg == SEQ_PRELOAD) && preload_ready_i;

    wire       short_nb_adv       = (state_reg == SEQ_COMPUTE) && !is_last_nb && short_m_i &&
                                    (sub_step >= 6'd27) && (is_dummy_pass || w_blk_ready_i);
    wire       fast_nb_adv        = (state_reg == SEQ_COMPUTE) && !is_last_nb && !short_m_i &&
                                    (sub_step == 6'd31) && (is_dummy_pass || w_blk_ready_i);
    wire       slow_nb_adv        = (state_reg == SEQ_COMPUTE) && !is_last_nb && !short_m_i &&
                                    (sub_step >= 6'd47) && (is_dummy_pass || w_blk_ready_i);
    wire       subblk_advance     = short_nb_adv || fast_nb_adv || slow_nb_adv;

    wire [5:0] tail_min_step      = !short_m_i                          ? 6'd47 :
                                    (is_final_pass || next_pass_is_dummy) ? 6'd24 : 6'd27;
    wire       pass_tail_done     = (state_reg == SEQ_COMPUTE) && is_last_nb &&
                                    (sub_step >= tail_min_step);
    wire       pass_advance       = pass_tail_done && !is_final_pass &&
                                    (next_pass_is_dummy || w_blk_ready_i);

    wire       comp_only_done     = pass_tail_done && is_final_pass && !auto_drain_i;
    wire       tile_drain_done    = (state_reg == SEQ_DRAIN) && (dr_substate == DR_WB_BLK) &&
                                    blk_wb_done_i && (drain_blk == n_blks_m1_i);
    wire       drain_done         = tile_drain_done && (!auto_tn_en_i || is_last_tn_i);

    assign next_tn_pulse_o       = tile_drain_done && auto_tn_en_i && !is_last_tn_i;
    assign state_o               = state_reg;
    assign busy_o                = (state_reg != SEQ_IDLE);
    assign done_o                = comp_only_done || drain_done;

    assign pass_rem_o            = pass_rem;
    assign k_grp_o               = k_grp;
    assign is_dummy_pass_o       = is_dummy_pass;
    assign first_fresh_pass_o    = first_fresh_pass;
    assign cur_nb_o              = cur_nb;
    assign sub_step_o            = sub_step;
    assign prev_subblk_drained_o = prev_subblk_drained;

    assign drain_blk_o           = drain_blk;
    assign drain_quant_req_o     = (state_reg == SEQ_DRAIN) && (dr_substate == DR_LOAD_Q);
    assign drain_wb_req_o        = (state_reg == SEQ_DRAIN) && (dr_substate == DR_WB_BLK);

    assign swap_weights_o        = preload_done ||
                                   (subblk_advance && !is_dummy_pass) ||
                                   (pass_advance   && !next_pass_is_dummy);

    always_ff @(posedge clk_i) begin
        if (!rst_n) begin
            state_reg           <= SEQ_IDLE;
            pass_rem            <= 8'd0;
            k_grp               <= 7'd0;
            need_dummy_tail     <= 1'b0;
            first_fresh_pass    <= 1'b0;
            cur_nb              <= 3'd0;
            sub_step            <= 6'd0;
            prev_subblk_drained <= 1'b0;
            dr_substate         <= DR_LOAD_Q;
            drain_blk           <= 3'd0;
            settle_cnt          <= 1'b0;
        end else begin
            case (state_reg)
                SEQ_IDLE: begin
                    if (start_i) begin
                        pass_rem            <= init_rem;
                        k_grp               <= 7'd0;
                        need_dummy_tail     <= odd_cont_fix;
                        first_fresh_pass    <= ~acc_cont_i;
                        cur_nb              <= 3'd0;
                        sub_step            <= 6'd0;
                        prev_subblk_drained <= 1'b0;
                        state_reg           <= SEQ_PRELOAD;
                    end else if (start_drain_i) begin
                        drain_blk   <= 3'd0;
                        settle_cnt  <= 1'b0;
                        dr_substate <= DR_LOAD_Q;
                        state_reg   <= lut_en_i ? SEQ_LUT_LOAD : SEQ_DRAIN;
                    end
                end

                SEQ_PRELOAD: begin
                    if (preload_done) begin
                        cur_nb              <= 3'd0;
                        sub_step            <= 6'd0;
                        prev_subblk_drained <= 1'b0;
                        state_reg           <= SEQ_COMPUTE;
                    end
                end

                SEQ_COMPUTE: begin
                    if (subblk_advance) begin
                        cur_nb              <= cur_nb + 3'd1;
                        sub_step            <= 6'd0;
                        prev_subblk_drained <= short_nb_adv || slow_nb_adv;
                    end else if (pass_tail_done) begin
                        if (is_final_pass) begin
                            sub_step         <= 6'd0;
                            first_fresh_pass <= 1'b0;
                            if (auto_drain_i) begin
                                drain_blk   <= 3'd0;
                                settle_cnt  <= 1'b0;
                                dr_substate <= DR_LOAD_Q;
                                state_reg   <= lut_en_i ? SEQ_LUT_LOAD : SEQ_DRAIN;
                            end else begin
                                state_reg   <= SEQ_IDLE;
                            end
                        end else if (pass_advance) begin
                            pass_rem            <= pass_rem - 8'd1;
                            if (!next_pass_is_dummy) begin
                                k_grp <= k_grp + 7'd1;
                            end
                            first_fresh_pass    <= 1'b0;
                            cur_nb              <= 3'd0;
                            sub_step            <= 6'd0;
                            prev_subblk_drained <= 1'b0;
                        end else if (sub_step < 6'd48) begin
                            sub_step <= sub_step + 6'd1;
                        end
                    end else if (sub_step < 6'd48) begin
                        sub_step <= sub_step + 6'd1;
                    end
                end

                SEQ_LUT_LOAD: begin
                    if (lut_load_done_i) begin
                        drain_blk   <= 3'd0;
                        settle_cnt  <= 1'b0;
                        dr_substate <= DR_LOAD_Q;
                        state_reg   <= SEQ_DRAIN;
                    end
                end

                SEQ_DRAIN: begin
                    case (dr_substate)
                        DR_LOAD_Q: begin
                            if (quant_blk_ready_i) begin
                                settle_cnt  <= 1'b0;
                                dr_substate <= DR_SETTLE;
                            end
                        end
                        DR_SETTLE: begin
                            if (settle_cnt) begin
                                dr_substate <= DR_WB_BLK;
                            end else begin
                                settle_cnt <= 1'b1;
                            end
                        end
                        DR_WB_BLK: begin
                            if (blk_wb_done_i) begin
                                if (drain_blk == n_blks_m1_i) begin
                                    if (auto_tn_en_i && !is_last_tn_i) begin
                                        pass_rem            <= init_rem;
                                        k_grp               <= 7'd0;
                                        need_dummy_tail     <= odd_cont_fix;
                                        first_fresh_pass    <= ~acc_cont_i;
                                        cur_nb              <= 3'd0;
                                        sub_step            <= 6'd0;
                                        prev_subblk_drained <= 1'b0;
                                        state_reg           <= SEQ_PRELOAD;
                                    end else begin
                                        state_reg           <= SEQ_IDLE;
                                    end
                                end else begin
                                    drain_blk   <= drain_blk + 3'd1;
                                    dr_substate <= DR_LOAD_Q;
                                end
                            end
                        end
                        default: dr_substate <= DR_LOAD_Q;
                    endcase
                end

                default: state_reg <= SEQ_IDLE;
            endcase
        end
    end

endmodule
