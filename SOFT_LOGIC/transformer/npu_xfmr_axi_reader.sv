// =============================================================================
// File: SOFT_LOGIC/transformer/npu_xfmr_axi_reader.sv
// Module: npu_xfmr_axi_reader
// Project: CrocoScale SoC — Zero-Soft-RAM Transformer & GEMM AXI4 Read Engine
//
// Description:
//   Multiplier-free, zero-soft-RAM AXI4 Read & Direct-Streaming Engine sized
//   strictly for the 1,152-FLUT CrocoScale FABulous eFPGA fabric:
//   - Adaptive Activation SRAM packing (K<=1024 for M<=4, K<=512 for M<=8,
//     K<=256 for M<=16, K<=128 for M<=32) plus single-burst contiguous M=1
//     activation loading (compact_m1_i).
//   - Autonomous N-tile continuation (next_tn_pulse_i) preserving pinned
//     Activation SRAM contents and continuous weight pointer progression.
//   - Zero-AXI-beat parallel 8-lane PSUM bias clear when zero_bias_i=1.
//   - 4 KB-safe continuous per-pass AXI4 weight bursts streaming directly into
//     PE shadow shift registers via RREADY pacing inside the safe window.
// =============================================================================

`timescale 1ns / 1ps

module npu_xfmr_axi_reader #(
    parameter int ARRAY_HEIGHT     = 8,
    parameter int ARRAY_WIDTH      = 8,
    parameter int ACTIVATION_WIDTH = 8,
    parameter int WEIGHT_WIDTH     = 8,
    parameter int PSUM_WIDTH       = 32,
    parameter int AXI_ADDR_WIDTH   = 32,
    parameter int AXI_DATA_WIDTH   = 32
) (
    input  wire                                          clk_i,
    input  wire                                          rst_n,

    // Sequencer Control & State Synchronization
    input  wire                                          start_i,
    input  wire                                          next_tn_pulse_i,
    input  wire                                          start_drain_i,
    input  wire                                          acc_cont_i,
    input  wire                                          skip_act_load_i,
    input  wire                                          lut_en_i,
    input  wire                                          zero_bias_i,
    input  wire                                          compact_m1_i,
    input  wire [2:0]                                    state_i,
    input  wire [2:0]                                    cur_nb_i,
    input  wire [5:0]                                    sub_step_i,
    input  wire [6:0]                                    k_grp_i,
    input  wire                                          is_dummy_pass_i,
    input  wire [2:0]                                    n_blks_m1_i,
    input  wire [6:0]                                    k_passes_m1_i,
    input  wire                                          swap_weights_i,
    input  wire [2:0]                                    drain_blk_i,
    input  wire                                          drain_quant_req_i,

    // Geometry & Base Addresses
    input  wire [15:0]                                   cfg_m_i,
    input  wire [10:0]                                   cfg_k_valid_i,
    input  wire [7:0]                                    k_chunk_idx_i,
    input  wire [7:0]                                    tile_m_i,
    input  wire [7:0]                                    tile_n_i,
    input  wire [AXI_ADDR_WIDTH-1:0]                     act_base_i,
    input  wire [AXI_ADDR_WIDTH-1:0]                     weight_base_i,
    input  wire [AXI_ADDR_WIDTH-1:0]                     bias_base_i,
    input  wire [AXI_ADDR_WIDTH-1:0]                     quant_base_i,
    input  wire [AXI_ADDR_WIDTH-1:0]                     lut_base_i,

    // Computed Tile Geometry Shared with Address, FSM & Writer Blocks
    output wire [5:0]                                    valid_m_o,
    output wire [1:0]                                    act_m_mode_o,
    output wire [31:0]                                   m_stride_bytes_o,

    // Sequencer Handshake Status Outputs
    output logic                                         preload_ready_o,
    output logic                                         w_blk_ready_o,
    output logic                                         lut_load_done_o,
    output logic                                         quant_blk_ready_o,

    // AXI4 Read Master Interface
    output logic [AXI_ADDR_WIDTH-1:0]                    m_axi_araddr,
    output logic [7:0]                                   m_axi_arlen,
    output logic                                         m_axi_arvalid,
    input  wire                                          m_axi_arready,
    input  wire  [AXI_DATA_WIDTH-1:0]                    m_axi_rdata,
    input  wire  [1:0]                                   m_axi_rresp,
    input  wire                                          m_axi_rlast,
    input  wire                                          m_axi_rvalid,
    output logic                                         m_axi_rready,

    // NPU Activation Preload Write Port
    output logic [7:0]                                   dma_act_we_o,
    output logic [8:0]                                   dma_act_addr_o,
    output logic [7:0][ACTIVATION_WIDTH-1:0]             dma_act_wdata_o,

    // NPU Weight, Bias, Quant & LUT Streaming Outputs
    output logic signed [ARRAY_HEIGHT-1:0][WEIGHT_WIDTH-1:0] weight_shift_in_o,
    output logic [ARRAY_HEIGHT-1:0]                      weight_shift_en_o,
    output logic [29:0]                                  quant_shift_in_o,
    output logic                                         quant_shift_en_o,
    output logic signed [PSUM_WIDTH-1:0]                 bias_wdata_o,
    output logic [2:0]                                   bias_blk_o,
    output logic [ARRAY_WIDTH-1:0]                       bias_we_o,
    output logic [7:0]                                   lut_addr_o,
    output logic [7:0]                                   lut_wdata_o,
    output logic                                         lut_we_o
);

    localparam logic [2:0] SEQ_PRELOAD  = 3'd1;
    localparam logic [2:0] SEQ_COMPUTE  = 3'd2;
    localparam logic [2:0] SEQ_LUT_LOAD = 3'd3;

    localparam logic [3:0] RD_IDLE        = 4'd0;
    localparam logic [3:0] RD_ACT_INIT    = 4'd1;
    localparam logic [3:0] RD_ACT_AR      = 4'd2;
    localparam logic [3:0] RD_ACT_R       = 4'd3;
    localparam logic [3:0] RD_BIAS_AR     = 4'd4;
    localparam logic [3:0] RD_BIAS_R      = 4'd5;
    localparam logic [3:0] RD_WEIGHT_IDLE = 4'd6;
    localparam logic [3:0] RD_WEIGHT_AR   = 4'd7;
    localparam logic [3:0] RD_WEIGHT_R    = 4'd8;
    localparam logic [3:0] RD_LUT_AR      = 4'd9;
    localparam logic [3:0] RD_LUT_R       = 4'd10;
    localparam logic [3:0] RD_LUT_SETTLE  = 4'd11;
    localparam logic [3:0] RD_QUANT_AR    = 4'd12;
    localparam logic [3:0] RD_QUANT_R     = 4'd13;

    wire unused_ok = &{1'b0, m_axi_rresp};

    logic [3:0] rd_state;

    // Row stride: 4 bytes in contiguous M=1 mode, else 32-row aligned (128B multiples)
    wire [15:0] m_stride_words = (cfg_m_i + 16'd31) & 16'hFFE0;
    wire [15:0] row_base       = {3'd0, tile_m_i, 5'd0};
    wire [15:0] rem_m          = (cfg_m_i > row_base) ? (cfg_m_i - row_base) : 16'd0;
    wire [5:0]  valid_m        = (rem_m >= 16'd32) ? 6'd32 : rem_m[5:0];
    wire        eff_compact_m1 = compact_m1_i && (valid_m == 6'd1);
    wire [31:0] m_stride_bytes = eff_compact_m1 ? 32'd4 : {14'd0, m_stride_words, 2'b00};
    wire [1:0]  act_m_mode     = (valid_m <= 6'd4)  ? 2'd0 :
                                 (valid_m <= 6'd8)  ? 2'd1 :
                                 (valid_m <= 6'd16) ? 2'd2 : 2'd3;

    assign valid_m_o        = valid_m;
    assign act_m_mode_o     = act_m_mode;
    assign m_stride_bytes_o = m_stride_bytes;

    // Preload, Zero-Bias & Stream Tracking Registers
    logic [31:0] act_strip_addr;
    logic [31:0] weight_curr_addr;
    logic [7:0]  kc_cnt;
    logic [8:0]  cur_act_strip;
    logic [5:0]  beat_cnt;
    logic [7:0]  w_arlen;
    logic        ar_first_pass;
    logic [6:0]  ar_pass_rem;
    logic [7:0]  ar_pass_words_rem;
    logic [3:0]  w_beat;
    logic        w_blk_buffered;
    logic        act_load_done;
    logic        bias_load_done;

    logic        zbias_active;
    logic [2:0]  zbias_blk;

    logic [1:0]  lut_byte_sub;
    logic [1:0]  lut_settle_cnt;
    logic        lut_done_latched;

    wire [8:0]  num_act_strips  = (cfg_k_valid_i + 11'd3) >> 2;
    wire [8:0]  rem_act_strips  = num_act_strips - cur_act_strip;
    wire [10:0] act_words_to_4k = 11'd1024 - {1'b0, act_strip_addr[11:2]};
    wire [7:0]  m1_cap_128      = (rem_act_strips > 9'd128) ? 8'd128 : rem_act_strips[7:0];
    wire [7:0]  m1_burst_words  = ({3'd0, m1_cap_128} <= act_words_to_4k)
                                  ? m1_cap_128 : act_words_to_4k[7:0];
    wire [7:0]  act_arlen       = eff_compact_m1 ? (m1_burst_words - 8'd1)
                                                 : ((valid_m > 6'd0) ? {2'd0, valid_m - 6'd1} : 8'd0);

    wire [7:0]  bias_arlen      = {2'd0, n_blks_m1_i, 3'b111};
    wire [31:0] bias_tile_addr  = bias_base_i + {16'd0, tile_n_i, 8'd0};
    wire [31:0] q_blk_addr      = quant_base_i + {16'd0, tile_n_i, drain_blk_i, 5'd0};
    wire [7:0]  pass_w_words    = ({4'd0, n_blks_m1_i} + 8'd1) << 4;

    wire [10:0] words_to_4k     = 11'd1024 - {1'b0, weight_curr_addr[11:2]};
    wire [7:0]  w_burst_words   = ({3'd0, ar_pass_words_rem} <= words_to_4k)
                                  ? ar_pass_words_rem : words_to_4k[7:0];

    // Activation Preload Direct Bus
    wire act_beat_fire = (rd_state == RD_ACT_R) && m_axi_rvalid;
    assign dma_act_wdata_o = {m_axi_rdata, m_axi_rdata};
    assign dma_act_we_o    = !act_beat_fire   ? 8'h00 :
                             cur_act_strip[0] ? 8'hF0 : 8'h0F;

    always_comb begin
        case (act_m_mode)
            2'd0:    dma_act_addr_o = {cur_act_strip[7:1], beat_cnt[1:0]};
            2'd1:    dma_act_addr_o = {cur_act_strip[6:1], beat_cnt[2:0]};
            2'd2:    dma_act_addr_o = {cur_act_strip[5:1], beat_cnt[3:0]};
            default: dma_act_addr_o = {cur_act_strip[4:1], beat_cnt[4:0]};
        endcase
    end

    // Zero-Bias Parallel Clear vs AXI Bias Stream
    always_comb begin
        if (zbias_active) begin
            bias_blk_o   = zbias_blk;
            bias_wdata_o = 32'sd0;
            bias_we_o    = 8'hFF;
        end else begin
            bias_blk_o   = beat_cnt[5:3];
            bias_wdata_o = $signed(m_axi_rdata);
            for (int c = 0; c < ARRAY_WIDTH; c++) begin
                bias_we_o[c] = (rd_state == RD_BIAS_R) && m_axi_rvalid && (beat_cnt[2:0] == 3'(c));
            end
        end
    end

    // Direct Zero-FF AXI-to-PE Shadow Weight Streaming
    wire need_next_w = (state_i == SEQ_COMPUTE) && !is_dummy_pass_i &&
                       ((cur_nb_i < n_blks_m1_i) || (k_grp_i < k_passes_m1_i));
    wire safe_window = w_beat[3] ? (sub_step_i >= 6'd15) : (sub_step_i >= 6'd11);
    wire can_shift_w = ((state_i == SEQ_PRELOAD) || (need_next_w && safe_window)) && !w_blk_buffered;
    wire w_beat_fire = (rd_state == RD_WEIGHT_R) && m_axi_rvalid && can_shift_w;

    assign weight_shift_in_o = {m_axi_rdata, m_axi_rdata};
    assign weight_shift_en_o = w_beat_fire ? (w_beat[3] ? 8'hF0 : 8'h0F) : 8'h00;

    // Direct Quantizer Shift & Direct 4-Byte-per-Beat LUT Writeback
    assign quant_shift_in_o = m_axi_rdata[29:0];
    assign quant_shift_en_o = (rd_state == RD_QUANT_R) && m_axi_rvalid;

    assign lut_addr_o = {beat_cnt[5:0], lut_byte_sub};
    always_comb begin
        case (lut_byte_sub)
            2'd0: lut_wdata_o = m_axi_rdata[7:0];
            2'd1: lut_wdata_o = m_axi_rdata[15:8];
            2'd2: lut_wdata_o = m_axi_rdata[23:16];
            2'd3: lut_wdata_o = m_axi_rdata[31:24];
        endcase
    end
    assign lut_we_o = (rd_state == RD_LUT_R) && m_axi_rvalid;

    assign preload_ready_o   = (state_i == SEQ_PRELOAD) && act_load_done &&
                               bias_load_done && !zbias_active && w_blk_buffered;
    assign w_blk_ready_o     = w_blk_buffered;
    assign lut_load_done_o   = (rd_state == RD_LUT_SETTLE) && (lut_settle_cnt == 2'd2);
    assign quant_blk_ready_o = (rd_state == RD_QUANT_R) && m_axi_rvalid && m_axi_rlast;

    // AXI4 Read Channel Combinational Multiplexing
    always_comb begin
        m_axi_arvalid = 1'b0;
        m_axi_araddr  = 32'd0;
        m_axi_arlen   = 8'd0;
        m_axi_rready  = 1'b0;

        case (rd_state)
            RD_ACT_AR: begin
                m_axi_arvalid = 1'b1;
                m_axi_araddr  = act_strip_addr;
                m_axi_arlen   = act_arlen;
            end
            RD_ACT_R: begin
                m_axi_rready  = 1'b1;
            end
            RD_BIAS_AR: begin
                m_axi_arvalid = 1'b1;
                m_axi_araddr  = bias_tile_addr;
                m_axi_arlen   = bias_arlen;
            end
            RD_BIAS_R: begin
                m_axi_rready  = 1'b1;
            end
            RD_WEIGHT_AR: begin
                m_axi_arvalid = 1'b1;
                m_axi_araddr  = weight_curr_addr;
                m_axi_arlen   = w_arlen;
            end
            RD_WEIGHT_R: begin
                m_axi_rready  = can_shift_w;
            end
            RD_LUT_AR: begin
                m_axi_arvalid = 1'b1;
                m_axi_araddr  = lut_base_i;
                m_axi_arlen   = 8'd63;
            end
            RD_LUT_R: begin
                m_axi_rready  = (lut_byte_sub == 2'd3);
            end
            RD_QUANT_AR: begin
                m_axi_arvalid = 1'b1;
                m_axi_araddr  = q_blk_addr;
                m_axi_arlen   = 8'd7;
            end
            RD_QUANT_R: begin
                m_axi_rready  = 1'b1;
            end
            default: ;
        endcase
    end

    always_ff @(posedge clk_i) begin
        if (!rst_n) begin
            rd_state          <= RD_IDLE;
            act_strip_addr    <= 32'd0;
            weight_curr_addr  <= 32'd0;
            kc_cnt            <= 8'd0;
            cur_act_strip     <= 9'd0;
            beat_cnt          <= 6'd0;
            w_arlen           <= 8'd0;
            ar_first_pass     <= 1'b0;
            ar_pass_rem       <= 7'd0;
            ar_pass_words_rem <= 8'd0;
            w_beat            <= 4'd0;
            w_blk_buffered    <= 1'b0;
            act_load_done     <= 1'b0;
            bias_load_done    <= 1'b0;
            zbias_active      <= 1'b0;
            zbias_blk         <= 3'd0;
            lut_byte_sub      <= 2'd0;
            lut_settle_cnt    <= 2'd0;
            lut_done_latched  <= 1'b0;
        end else begin
            if (zbias_active) begin
                if (zbias_blk == n_blks_m1_i) begin
                    zbias_active <= 1'b0;
                end else begin
                    zbias_blk <= zbias_blk + 3'd1;
                end
            end

            if (start_i || next_tn_pulse_i) begin
                w_beat         <= 4'd0;
                w_blk_buffered <= 1'b0;
            end else if (swap_weights_i) begin
                w_blk_buffered <= 1'b0;
            end else if (w_beat_fire) begin
                w_beat <= w_beat + 4'd1;
                if (w_beat == 4'd15) begin
                    w_blk_buffered <= 1'b1;
                end
            end

            if (state_i != SEQ_LUT_LOAD) begin
                lut_done_latched <= 1'b0;
            end

            case (rd_state)
                RD_IDLE: begin
                    if (start_i) begin
                        act_strip_addr    <= act_base_i + {17'd0, tile_m_i, 7'd0};
                        weight_curr_addr  <= weight_base_i;
                        kc_cnt            <= k_chunk_idx_i;
                        cur_act_strip     <= 9'd0;
                        beat_cnt          <= 6'd0;
                        ar_first_pass     <= 1'b1;
                        ar_pass_rem       <= k_passes_m1_i;
                        ar_pass_words_rem <= 8'd0;

                        act_load_done     <= skip_act_load_i || (valid_m == 6'd0) || (num_act_strips == 9'd0);
                        bias_load_done    <= acc_cont_i || zero_bias_i;
                        zbias_active      <= (!acc_cont_i && zero_bias_i);
                        zbias_blk         <= 3'd0;

                        if (!skip_act_load_i && (valid_m > 6'd0) && (num_act_strips > 9'd0)) begin
                            rd_state <= (k_chunk_idx_i != 8'd0) ? RD_ACT_INIT : RD_ACT_AR;
                        end else if (!acc_cont_i && !zero_bias_i) begin
                            rd_state <= RD_BIAS_AR;
                        end else begin
                            rd_state <= RD_WEIGHT_IDLE;
                        end
                    end else if (next_tn_pulse_i) begin
                        beat_cnt          <= 6'd0;
                        ar_first_pass     <= 1'b1;
                        ar_pass_rem       <= k_passes_m1_i;
                        ar_pass_words_rem <= 8'd0;

                        act_load_done     <= 1'b1;
                        bias_load_done    <= acc_cont_i || zero_bias_i;
                        zbias_active      <= (!acc_cont_i && zero_bias_i);
                        zbias_blk         <= 3'd0;

                        if (!acc_cont_i && !zero_bias_i) begin
                            rd_state <= RD_BIAS_AR;
                        end else begin
                            rd_state <= RD_WEIGHT_IDLE;
                        end
                    end else if (start_drain_i && lut_en_i) begin
                        beat_cnt         <= 6'd0;
                        lut_byte_sub     <= 2'd0;
                        lut_settle_cnt   <= 2'd0;
                        lut_done_latched <= 1'b0;
                        rd_state         <= RD_LUT_AR;
                    end else if ((state_i == SEQ_LUT_LOAD) && !lut_done_latched) begin
                        beat_cnt       <= 6'd0;
                        lut_byte_sub   <= 2'd0;
                        lut_settle_cnt <= 2'd0;
                        rd_state       <= RD_LUT_AR;
                    end else if (drain_quant_req_i) begin
                        rd_state <= RD_QUANT_AR;
                    end
                end

                RD_ACT_INIT: begin
                    act_strip_addr <= act_strip_addr + {m_stride_bytes[26:0], 5'd0};
                    if (kc_cnt == 8'd1) begin
                        kc_cnt   <= 8'd0;
                        rd_state <= RD_ACT_AR;
                    end else begin
                        kc_cnt   <= kc_cnt - 8'd1;
                    end
                end

                RD_ACT_AR: begin
                    if (m_axi_arready) begin
                        beat_cnt <= 6'd0;
                        rd_state <= RD_ACT_R;
                    end
                end

                RD_ACT_R: begin
                    if (m_axi_rvalid) begin
                        if (eff_compact_m1) begin
                            act_strip_addr <= act_strip_addr + 32'd4;
                            if ((cur_act_strip + 9'd1) < num_act_strips) begin
                                cur_act_strip <= cur_act_strip + 9'd1;
                                if (m_axi_rlast) begin
                                    rd_state <= RD_ACT_AR;
                                end
                            end else begin
                                act_load_done <= 1'b1;
                                if (!acc_cont_i && !zero_bias_i) begin
                                    rd_state <= RD_BIAS_AR;
                                end else begin
                                    rd_state <= RD_WEIGHT_IDLE;
                                end
                            end
                        end else if (m_axi_rlast) begin
                            beat_cnt       <= 6'd0;
                            act_strip_addr <= act_strip_addr + m_stride_bytes;
                            if ((cur_act_strip + 9'd1) < num_act_strips) begin
                                cur_act_strip <= cur_act_strip + 9'd1;
                                rd_state      <= RD_ACT_AR;
                            end else begin
                                act_load_done <= 1'b1;
                                if (!acc_cont_i && !zero_bias_i) begin
                                    rd_state <= RD_BIAS_AR;
                                end else begin
                                    rd_state <= RD_WEIGHT_IDLE;
                                end
                            end
                        end else begin
                            beat_cnt <= beat_cnt + 6'd1;
                        end
                    end
                end

                RD_BIAS_AR: begin
                    if (m_axi_arready) begin
                        beat_cnt <= 6'd0;
                        rd_state <= RD_BIAS_R;
                    end
                end

                RD_BIAS_R: begin
                    if (m_axi_rvalid) begin
                        if (m_axi_rlast) begin
                            beat_cnt       <= 6'd0;
                            bias_load_done <= 1'b1;
                            rd_state       <= RD_WEIGHT_IDLE;
                        end else begin
                            beat_cnt <= beat_cnt + 6'd1;
                        end
                    end
                end

                RD_WEIGHT_IDLE: begin
                    if (ar_pass_words_rem != 8'd0) begin
                        w_arlen           <= w_burst_words - 8'd1;
                        ar_pass_words_rem <= ar_pass_words_rem - w_burst_words;
                        rd_state          <= RD_WEIGHT_AR;
                    end else if (ar_first_pass) begin
                        ar_first_pass     <= 1'b0;
                        ar_pass_words_rem <= pass_w_words;
                    end else if (ar_pass_rem != 7'd0) begin
                        ar_pass_rem       <= ar_pass_rem - 7'd1;
                        ar_pass_words_rem <= pass_w_words;
                    end else begin
                        rd_state          <= RD_IDLE;
                    end
                end

                RD_WEIGHT_AR: begin
                    if (m_axi_arready) begin
                        rd_state <= RD_WEIGHT_R;
                    end
                end

                RD_WEIGHT_R: begin
                    if (w_beat_fire) begin
                        weight_curr_addr <= weight_curr_addr + 32'd4;
                        if (m_axi_rlast) begin
                            rd_state <= RD_WEIGHT_IDLE;
                        end
                    end
                end

                RD_LUT_AR: begin
                    if (m_axi_arready) begin
                        beat_cnt     <= 6'd0;
                        lut_byte_sub <= 2'd0;
                        rd_state     <= RD_LUT_R;
                    end
                end

                RD_LUT_R: begin
                    if (m_axi_rvalid) begin
                        if (lut_byte_sub == 2'd3) begin
                            lut_byte_sub <= 2'd0;
                            if (m_axi_rlast) begin
                                beat_cnt       <= 6'd0;
                                lut_settle_cnt <= 2'd0;
                                rd_state       <= RD_LUT_SETTLE;
                            end else begin
                                beat_cnt <= beat_cnt + 6'd1;
                            end
                        end else begin
                            lut_byte_sub <= lut_byte_sub + 2'd1;
                        end
                    end
                end

                RD_LUT_SETTLE: begin
                    if (lut_settle_cnt == 2'd2) begin
                        lut_done_latched <= 1'b1;
                        rd_state         <= RD_IDLE;
                    end else begin
                        lut_settle_cnt <= lut_settle_cnt + 2'd1;
                    end
                end

                RD_QUANT_AR: begin
                    if (m_axi_arready) begin
                        rd_state <= RD_QUANT_R;
                    end
                end

                RD_QUANT_R: begin
                    if (m_axi_rvalid && m_axi_rlast) begin
                        rd_state <= RD_IDLE;
                    end
                end

                default: rd_state <= RD_IDLE;
            endcase
        end
    end

endmodule
