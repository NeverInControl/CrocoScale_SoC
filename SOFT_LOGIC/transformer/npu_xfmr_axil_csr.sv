// =============================================================================
// File: SOFT_LOGIC/transformer/npu_xfmr_axil_csr.sv
// Module: npu_xfmr_axil_csr
// Project: CrocoScale SoC — Transformer & Sub-Paged GEMM Soft-Logic CSRs
//
// Description:
//   Compact AXI4-Lite Slave MMIO register file for the PSUM-subpaged (32x64)
//   GEMM and Transformer soft-logic controller. Supports autonomous N-tile
//   sweeping (auto_tn_en), contiguous M=1 burst mode (compact_m1_en),
//   extended K<=1024 single-call decode passes, zero-bias fast clear, and
//   sticky completion interrupt signaling on usr_irq_o[0].
// =============================================================================

`timescale 1ns / 1ps

module npu_xfmr_axil_csr #(
    parameter int AXI_ADDR_WIDTH = 10,
    parameter int AXI_DATA_WIDTH = 32
) (
    input  wire                          clk_i,
    input  wire                          rst_n,

    // AXI4-Lite Slave Interface
    input  wire [AXI_ADDR_WIDTH-1:0]     s_axil_awaddr,
    input  wire [2:0]                    s_axil_awprot,
    input  wire                          s_axil_awvalid,
    output logic                         s_axil_awready,

    input  wire [AXI_DATA_WIDTH-1:0]     s_axil_wdata,
    input  wire [(AXI_DATA_WIDTH/8)-1:0] s_axil_wstrb,
    input  wire                          s_axil_wvalid,
    output logic                         s_axil_wready,

    output logic [1:0]                   s_axil_bresp,
    output logic                         s_axil_bvalid,
    input  wire                          s_axil_bready,

    input  wire [AXI_ADDR_WIDTH-1:0]     s_axil_araddr,
    input  wire [2:0]                    s_axil_arprot,
    input  wire                          s_axil_arvalid,
    output logic                         s_axil_arready,

    output logic [AXI_DATA_WIDTH-1:0]    s_axil_rdata,
    output logic [1:0]                   s_axil_rresp,
    output logic                         s_axil_rvalid,
    input  wire                          s_axil_rready,

    // Decoded Configuration & Trigger Outputs
    output logic                         start_pulse_o,
    output logic                         start_drain_pulse_o,
    output logic                         auto_drain_o,
    output logic                         acc_cont_o,
    output logic                         skip_act_load_o,
    output logic                         lut_en_o,
    output logic                         causal_mask_en_o,
    output logic                         zero_bias_o,
    output logic [2:0]                   n_blks_m1_o,
    output logic                         auto_tn_en_o,
    output logic [6:0]                   k_passes_m1_o,
    output logic                         force_full_n_blks_o,
    output logic                         compact_m1_en_o,

    output logic [15:0]                  cfg_m_o,
    output logic [15:0]                  cfg_n_o,
    output logic [10:0]                  cfg_k_valid_o,
    output logic [7:0]                   k_chunk_idx_o,
    output logic [7:0]                   tile_m_o,
    output logic [7:0]                   tile_n_o,

    output logic [31:0]                  act_base_o,
    output logic [31:0]                  weight_base_o,
    output logic [31:0]                  out_base_o,
    output logic [31:0]                  bias_base_o,
    output logic [31:0]                  quant_base_o,
    output logic [31:0]                  lut_base_o,

    output logic [3:0]                   usr_irq_o,

    // Sequencer Status & Autonomous Tile-N Step Inputs
    input  wire                          fsm_busy_i,
    input  wire                          fsm_done_i,
    input  wire                          next_tn_pulse_i,
    input  wire [2:0]                    auto_n_blks_m1_i
);

    localparam logic [3:0] REG_IDX_CTRL        = 4'd0;
    localparam logic [3:0] REG_IDX_DIM_MN      = 4'd1;
    localparam logic [3:0] REG_IDX_DIM_KTILE   = 4'd2;
    localparam logic [3:0] REG_IDX_ACT_BASE    = 4'd3;
    localparam logic [3:0] REG_IDX_WEIGHT_BASE = 4'd4;
    localparam logic [3:0] REG_IDX_OUT_BASE    = 4'd5;
    localparam logic [3:0] REG_IDX_BIAS_BASE   = 4'd6;
    localparam logic [3:0] REG_IDX_QUANT_BASE  = 4'd7;
    localparam logic [3:0] REG_IDX_LUT_BASE    = 4'd8;

    wire unused_ok = &{1'b0, s_axil_awaddr[AXI_ADDR_WIDTH-1:6], s_axil_awaddr[1:0],
                       s_axil_araddr, s_axil_awprot, s_axil_arprot, s_axil_wstrb};

    logic        reg_auto_drain;
    logic        reg_acc_cont;
    logic        reg_skip_act_load;
    logic        reg_lut_en;
    logic        reg_causal_mask_en;
    logic        reg_zero_bias;
    logic [2:0]  reg_n_blks_m1;
    logic        reg_auto_tn_en;
    logic [6:0]  reg_k_passes_m1;
    logic        reg_force_full_n_blks;
    logic [2:0]  reg_cfg_k_valid_hi;
    logic        reg_compact_m1_en;
    logic        reg_done;

    logic [15:0] reg_cfg_m;
    logic [15:0] reg_cfg_n;
    logic [7:0]  reg_cfg_k_valid_lo;
    logic [7:0]  reg_k_chunk_idx;
    logic [7:0]  reg_tile_m;
    logic [7:0]  reg_tile_n;

    logic [31:2] reg_act_base;
    logic [24:2] reg_weight_base;
    logic [24:2] reg_out_base;
    logic [24:2] reg_bias_base;
    logic [24:2] reg_quant_base;
    logic [24:2] reg_lut_base;

    wire wr_en = s_axil_awvalid && s_axil_wvalid && (!s_axil_bvalid || s_axil_bready);
    wire rd_en = s_axil_arvalid && (!s_axil_rvalid || s_axil_rready);

    assign s_axil_awready = wr_en;
    assign s_axil_wready  = wr_en;
    assign s_axil_bresp   = 2'b00;

    assign s_axil_arready = rd_en;
    assign s_axil_rresp   = 2'b00;
    assign s_axil_rdata   = {reg_done, fsm_busy_i, 30'd0};

    always_ff @(posedge clk_i) begin
        if (!rst_n) begin
            s_axil_bvalid         <= 1'b0;
            s_axil_rvalid         <= 1'b0;
            start_pulse_o         <= 1'b0;
            start_drain_pulse_o   <= 1'b0;

            reg_auto_drain        <= 1'b1;
            reg_acc_cont          <= 1'b0;
            reg_skip_act_load     <= 1'b0;
            reg_lut_en            <= 1'b0;
            reg_causal_mask_en    <= 1'b0;
            reg_zero_bias         <= 1'b0;
            reg_n_blks_m1         <= 3'd7;
            reg_auto_tn_en        <= 1'b0;
            reg_k_passes_m1       <= 7'd15;
            reg_force_full_n_blks <= 1'b0;
            reg_cfg_k_valid_hi    <= 3'd0;
            reg_compact_m1_en     <= 1'b0;
            reg_done              <= 1'b0;

            reg_cfg_m             <= 16'd32;
            reg_cfg_n             <= 16'd64;
            reg_cfg_k_valid_lo    <= 8'd128;
            reg_k_chunk_idx       <= 8'd0;
            reg_tile_m            <= 8'd0;
            reg_tile_n            <= 8'd0;

            reg_act_base          <= 30'd0;
            reg_weight_base       <= 23'd0;
            reg_out_base          <= 23'd0;
            reg_bias_base         <= 23'd0;
            reg_quant_base        <= 23'd0;
            reg_lut_base          <= 23'd0;
        end else begin
            start_pulse_o       <= 1'b0;
            start_drain_pulse_o <= 1'b0;

            if (fsm_done_i) begin
                reg_done <= 1'b1;
            end
            if (next_tn_pulse_i) begin
                reg_tile_n <= reg_tile_n + 8'd1;
            end

            if (wr_en) begin
                s_axil_bvalid <= 1'b1;
                case (s_axil_awaddr[5:2])
                    REG_IDX_CTRL: begin
                        start_pulse_o         <= s_axil_wdata[0];
                        start_drain_pulse_o   <= s_axil_wdata[1];
                        reg_auto_drain        <= s_axil_wdata[2];
                        reg_acc_cont          <= s_axil_wdata[3];
                        reg_skip_act_load     <= s_axil_wdata[4];
                        reg_lut_en            <= s_axil_wdata[5];
                        reg_causal_mask_en    <= s_axil_wdata[6];
                        reg_zero_bias         <= s_axil_wdata[7];
                        reg_n_blks_m1         <= s_axil_wdata[10:8];
                        reg_auto_tn_en        <= s_axil_wdata[11];
                        reg_k_passes_m1       <= s_axil_wdata[18:12];
                        reg_force_full_n_blks <= s_axil_wdata[19];
                        reg_cfg_k_valid_hi    <= s_axil_wdata[22:20];
                        reg_compact_m1_en     <= s_axil_wdata[23];
                        if (s_axil_wdata[0] || s_axil_wdata[1]) begin
                            reg_done <= 1'b0;
                        end
                    end
                    REG_IDX_DIM_MN: begin
                        reg_cfg_m <= s_axil_wdata[15:0];
                        reg_cfg_n <= s_axil_wdata[31:16];
                    end
                    REG_IDX_DIM_KTILE: begin
                        reg_cfg_k_valid_lo <= s_axil_wdata[7:0];
                        reg_k_chunk_idx    <= s_axil_wdata[15:8];
                        reg_tile_m         <= s_axil_wdata[23:16];
                        reg_tile_n         <= s_axil_wdata[31:24];
                    end
                    REG_IDX_ACT_BASE:    reg_act_base    <= s_axil_wdata[31:2];
                    REG_IDX_WEIGHT_BASE: reg_weight_base <= s_axil_wdata[24:2];
                    REG_IDX_OUT_BASE:    reg_out_base    <= s_axil_wdata[24:2];
                    REG_IDX_BIAS_BASE:   reg_bias_base   <= s_axil_wdata[24:2];
                    REG_IDX_QUANT_BASE:  reg_quant_base  <= s_axil_wdata[24:2];
                    REG_IDX_LUT_BASE:    reg_lut_base    <= s_axil_wdata[24:2];
                    default: ;
                endcase
            end else if (s_axil_bvalid && s_axil_bready) begin
                s_axil_bvalid <= 1'b0;
            end

            if (rd_en) begin
                s_axil_rvalid <= 1'b1;
            end else if (s_axil_rvalid && s_axil_rready) begin
                s_axil_rvalid <= 1'b0;
            end
        end
    end

    assign auto_drain_o        = reg_auto_drain;
    assign acc_cont_o          = reg_acc_cont;
    assign skip_act_load_o     = reg_skip_act_load;
    assign lut_en_o            = reg_lut_en;
    assign causal_mask_en_o    = reg_causal_mask_en;
    assign zero_bias_o         = reg_zero_bias;
    assign n_blks_m1_o         = reg_auto_tn_en ? auto_n_blks_m1_i : reg_n_blks_m1;
    assign auto_tn_en_o        = reg_auto_tn_en;
    assign k_passes_m1_o       = reg_k_passes_m1;
    assign force_full_n_blks_o = reg_force_full_n_blks;
    assign compact_m1_en_o     = reg_compact_m1_en;

    assign cfg_m_o             = reg_cfg_m;
    assign cfg_n_o             = reg_cfg_n;
    assign cfg_k_valid_o       = {reg_cfg_k_valid_hi, reg_cfg_k_valid_lo};
    assign k_chunk_idx_o       = reg_k_chunk_idx;
    assign tile_m_o            = reg_tile_m;
    assign tile_n_o            = reg_tile_n;

    assign act_base_o          = {reg_act_base, 2'b00};
    assign weight_base_o       = {reg_act_base[31:25], reg_weight_base, 2'b00};
    assign out_base_o          = {reg_act_base[31:25], reg_out_base, 2'b00};
    assign bias_base_o         = {reg_act_base[31:25], reg_bias_base, 2'b00};
    assign quant_base_o        = {reg_act_base[31:25], reg_quant_base, 2'b00};
    assign lut_base_o          = {reg_act_base[31:25], reg_lut_base, 2'b00};

    assign usr_irq_o           = {3'b000, reg_done};

endmodule
