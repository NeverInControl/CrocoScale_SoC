// =============================================================================
// File: SOFT_LOGIC/transformer/npu_xfmr_sequencer.sv
// Module: npu_xfmr_sequencer
// Project: CrocoScale SoC — PSUM-Subpaged (32x64) Transformer & LLM Sequencer
//
// Description:
//   Top-level zero-soft-RAM soft-logic controller for high-efficiency general
//   matrix multiplication (GEMM), single-token autoregressive LLM decode (GEMV),
//   and Transformer inference targeting unmodified npu_wrapper silicon within
//   the 1,152-FLUT 9x16 FABulous eFPGA fabric.
// =============================================================================

`timescale 1ns / 1ps

module npu_xfmr_sequencer #(
    parameter int ARRAY_HEIGHT     = 8,
    parameter int ARRAY_WIDTH      = 8,
    parameter int ACTIVATION_WIDTH = 8,
    parameter int WEIGHT_WIDTH     = 8,
    parameter int PSUM_WIDTH       = 32,
    parameter int AXIL_ADDR_WIDTH  = 10,
    parameter int AXI_ADDR_WIDTH   = 32,
    parameter int AXI_DATA_WIDTH   = 32
) (
    input  wire                                          clk_i,
    input  wire                                          rst_n,

    // AXI4-Lite Slave Interface (CPU / Host MMIO via AXIL_S_BEL)
    input  wire  [AXIL_ADDR_WIDTH-1:0]                   s_axil_awaddr,
    input  wire  [2:0]                                   s_axil_awprot,
    input  wire                                          s_axil_awvalid,
    output logic                                         s_axil_awready,

    input  wire  [AXI_DATA_WIDTH-1:0]                    s_axil_wdata,
    input  wire  [(AXI_DATA_WIDTH/8)-1:0]                s_axil_wstrb,
    input  wire                                          s_axil_wvalid,
    output logic                                         s_axil_wready,

    output logic [1:0]                                   s_axil_bresp,
    output logic                                         s_axil_bvalid,
    input  wire                                          s_axil_bready,

    input  wire  [AXIL_ADDR_WIDTH-1:0]                   s_axil_araddr,
    input  wire  [2:0]                                   s_axil_arprot,
    input  wire                                          s_axil_arvalid,
    output logic                                         s_axil_arready,

    output logic [AXI_DATA_WIDTH-1:0]                    s_axil_rdata,
    output logic [1:0]                                   s_axil_rresp,
    output logic                                         s_axil_rvalid,
    input  wire                                          s_axil_rready,

    // AXI4 Read & Write Master Interface (to System RAM via AXI_M_BEL)
    output logic [AXI_ADDR_WIDTH-1:0]                    m_axi_awaddr,
    output logic [7:0]                                   m_axi_awlen,
    output logic                                         m_axi_awvalid,
    input  wire                                          m_axi_awready,
    output logic [AXI_DATA_WIDTH-1:0]                    m_axi_wdata,
    output logic [(AXI_DATA_WIDTH/8)-1:0]                m_axi_wstrb,
    output logic                                         m_axi_wlast,
    output logic                                         m_axi_wvalid,
    input  wire                                          m_axi_wready,
    input  wire  [1:0]                                   m_axi_bresp,
    input  wire                                          m_axi_bvalid,
    output logic                                         m_axi_bready,

    output logic [AXI_ADDR_WIDTH-1:0]                    m_axi_araddr,
    output logic [7:0]                                   m_axi_arlen,
    output logic                                         m_axi_arvalid,
    input  wire                                          m_axi_arready,
    input  wire  [AXI_DATA_WIDTH-1:0]                    m_axi_rdata,
    input  wire  [1:0]                                   m_axi_rresp,
    input  wire                                          m_axi_rlast,
    input  wire                                          m_axi_rvalid,
    output logic                                         m_axi_rready,

    // User Interrupt Output (to efpga_manager)
    output logic [3:0]                                   usr_irq_o,

    // Hardened NPU Array Mode Controls
    output logic                                         array_en_o,
    output logic                                         psum_systolic_en_o,
    output logic                                         psum_skew_en_o,
    output logic                                         psum_lut_en_o,
    output logic                                         compute_bank_swap_o,

    // Crossbar Selection per Systolic Row
    output logic [ARRAY_HEIGHT-1:0][3:0]                 crossbar_sel_o,

    // Activation SRAM Memory Interfaces & Requantized Output Stream
    output logic [ARRAY_HEIGHT-1:0][8:0]                 act_sram_addr_o,
    output logic [ARRAY_HEIGHT-1:0]                      act_sram_we_o,
    output logic [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0] act_sram_wdata_o,
    input  wire  [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0] act_sram_rdata_i,
    input  wire  [ARRAY_WIDTH-1:0][ACTIVATION_WIDTH-1:0]  out_act_i,

    // Systolic Weight Shift Chain, Wavefront Swap & Quantizer Shift Chain
    output logic signed [ARRAY_HEIGHT-1:0][WEIGHT_WIDTH-1:0] weight_shift_in_o,
    output logic [ARRAY_HEIGHT-1:0]                      weight_shift_en_o,
    output logic                                         swap_weights_o,
    output logic [29:0]                                  quant_shift_in_o,
    output logic                                         quant_shift_en_o,

    // PSUM Bank A/B Memory Interfaces
    output logic [7:0]                                   psum_A_addr_o,
    output logic [ARRAY_WIDTH-1:0]                       psum_A_we_o,
    output logic signed [PSUM_WIDTH-1:0]                 psum_A_wdata_o,
    output logic [7:0]                                   psum_B_addr_o,
    output logic [ARRAY_WIDTH-1:0]                       psum_B_we_o,
    output logic signed [PSUM_WIDTH-1:0]                 psum_B_wdata_o
);

    localparam logic [2:0] SEQ_COMPUTE = 3'd2;

    wire unused_ok = &{1'b0, act_sram_rdata_i};

    // CSR Decoded Wires
    wire        start_pulse;
    wire        start_drain_pulse;
    wire        auto_drain;
    wire        acc_cont;
    wire        skip_act_load;
    wire        lut_en;
    wire        causal_mask_en;
    wire        zero_bias;
    wire [2:0]  n_blks_m1;
    wire        auto_tn_en;
    wire [6:0]  k_passes_m1;
    wire        force_full_n_blks;
    wire        compact_m1_en;
    wire [15:0] cfg_m;
    wire [15:0] cfg_n;
    wire [10:0] cfg_k_valid;
    wire [7:0]  k_chunk_idx;
    wire [7:0]  tile_m;
    wire [7:0]  tile_n;
    wire [31:0] act_base;
    wire [31:0] weight_base;
    wire [31:0] out_base;
    wire [31:0] bias_base;
    wire [31:0] quant_base;
    wire [31:0] lut_base;

    // FSM & Inter-Module Synchronization Wires
    wire [2:0]  state;
    wire        fsm_busy;
    wire        fsm_done;
    wire        next_tn_pulse;
    wire        is_last_tn;
    wire [2:0]  auto_n_blks_m1;
    wire [7:0]  pass_rem;
    wire [6:0]  k_grp;
    wire        is_dummy_pass;
    wire        first_fresh_pass;
    wire [2:0]  cur_nb;
    wire [5:0]  sub_step;
    wire        prev_subblk_drained;
    wire [2:0]  drain_blk;
    wire        drain_quant_req;
    wire        drain_wb_req;
    wire        swap_weights;

    wire        preload_ready;
    wire        w_blk_ready;
    wire        lut_load_done;
    wire        quant_blk_ready;
    wire        blk_wb_done;

    wire [5:0]  valid_m;
    wire [1:0]  act_m_mode;
    wire        short_m = (act_m_mode <= 2'd1);
    wire [31:0] m_stride_bytes;
    wire        swap_val;

    wire [7:0]                  dma_act_we;
    wire [8:0]                  dma_act_addr;
    wire [7:0]                  drain_psum_addr;

    wire signed [PSUM_WIDTH-1:0] bias_wdata;
    wire [2:0]                   bias_blk;
    wire [ARRAY_WIDTH-1:0]       bias_we;
    wire [7:0]                   lut_addr;
    wire [7:0]                   lut_wdata;
    wire                         lut_we;

    assign swap_weights_o      = swap_weights;
    assign array_en_o          = (state == SEQ_COMPUTE);
    assign psum_systolic_en_o  = (state == SEQ_COMPUTE);
    assign psum_skew_en_o      = (state == SEQ_COMPUTE);
    assign compute_bank_swap_o = (state == SEQ_COMPUTE) ? swap_val : 1'b0;

    // AXI4-Lite Control & Status Registers
    npu_xfmr_axil_csr #(
        .AXI_ADDR_WIDTH(AXIL_ADDR_WIDTH),
        .AXI_DATA_WIDTH(AXI_DATA_WIDTH)
    ) csr_inst (
        .clk_i              (clk_i),
        .rst_n              (rst_n),
        .s_axil_awaddr      (s_axil_awaddr),
        .s_axil_awprot      (s_axil_awprot),
        .s_axil_awvalid     (s_axil_awvalid),
        .s_axil_awready     (s_axil_awready),
        .s_axil_wdata       (s_axil_wdata),
        .s_axil_wstrb       (s_axil_wstrb),
        .s_axil_wvalid      (s_axil_wvalid),
        .s_axil_wready      (s_axil_wready),
        .s_axil_bresp       (s_axil_bresp),
        .s_axil_bvalid      (s_axil_bvalid),
        .s_axil_bready      (s_axil_bready),
        .s_axil_araddr      (s_axil_araddr),
        .s_axil_arprot      (s_axil_arprot),
        .s_axil_arvalid     (s_axil_arvalid),
        .s_axil_arready     (s_axil_arready),
        .s_axil_rdata       (s_axil_rdata),
        .s_axil_rresp       (s_axil_rresp),
        .s_axil_rvalid      (s_axil_rvalid),
        .s_axil_rready      (s_axil_rready),
        .start_pulse_o      (start_pulse),
        .start_drain_pulse_o(start_drain_pulse),
        .auto_drain_o       (auto_drain),
        .acc_cont_o         (acc_cont),
        .skip_act_load_o    (skip_act_load),
        .lut_en_o           (lut_en),
        .causal_mask_en_o   (causal_mask_en),
        .zero_bias_o        (zero_bias),
        .n_blks_m1_o        (n_blks_m1),
        .auto_tn_en_o       (auto_tn_en),
        .k_passes_m1_o      (k_passes_m1),
        .force_full_n_blks_o(force_full_n_blks),
        .compact_m1_en_o    (compact_m1_en),
        .cfg_m_o            (cfg_m),
        .cfg_n_o            (cfg_n),
        .cfg_k_valid_o      (cfg_k_valid),
        .k_chunk_idx_o      (k_chunk_idx),
        .tile_m_o           (tile_m),
        .tile_n_o           (tile_n),
        .act_base_o         (act_base),
        .weight_base_o      (weight_base),
        .out_base_o         (out_base),
        .bias_base_o        (bias_base),
        .quant_base_o       (quant_base),
        .lut_base_o         (lut_base),
        .usr_irq_o          (usr_irq_o),
        .fsm_busy_i         (fsm_busy),
        .fsm_done_i         (fsm_done),
        .next_tn_pulse_i    (next_tn_pulse),
        .auto_n_blks_m1_i   (auto_n_blks_m1)
    );

    // Central Execution State Machine
    npu_xfmr_fsm fsm_inst (
        .clk_i                (clk_i),
        .rst_n                (rst_n),
        .start_i              (start_pulse),
        .start_drain_i        (start_drain_pulse),
        .auto_drain_i         (auto_drain),
        .acc_cont_i           (acc_cont),
        .lut_en_i             (lut_en),
        .auto_tn_en_i         (auto_tn_en),
        .is_last_tn_i         (is_last_tn),
        .short_m_i            (short_m),
        .n_blks_m1_i          (n_blks_m1),
        .k_passes_m1_i        (k_passes_m1),
        .preload_ready_i      (preload_ready),
        .w_blk_ready_i        (w_blk_ready),
        .lut_load_done_i      (lut_load_done),
        .quant_blk_ready_i    (quant_blk_ready),
        .blk_wb_done_i        (blk_wb_done),
        .state_o              (state),
        .busy_o               (fsm_busy),
        .done_o               (fsm_done),
        .next_tn_pulse_o      (next_tn_pulse),
        .pass_rem_o           (pass_rem),
        .k_grp_o              (k_grp),
        .is_dummy_pass_o      (is_dummy_pass),
        .first_fresh_pass_o   (first_fresh_pass),
        .cur_nb_o             (cur_nb),
        .sub_step_o           (sub_step),
        .prev_subblk_drained_o(prev_subblk_drained),
        .drain_blk_o          (drain_blk),
        .drain_quant_req_o    (drain_quant_req),
        .drain_wb_req_o       (drain_wb_req),
        .swap_weights_o       (swap_weights)
    );

    // Zero-Soft-RAM AXI4 Read & Direct-Streaming Engine
    npu_xfmr_axi_reader #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .WEIGHT_WIDTH    (WEIGHT_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH),
        .AXI_ADDR_WIDTH  (AXI_ADDR_WIDTH),
        .AXI_DATA_WIDTH  (AXI_DATA_WIDTH)
    ) axi_reader_inst (
        .clk_i            (clk_i),
        .rst_n            (rst_n),
        .start_i          (start_pulse),
        .next_tn_pulse_i  (next_tn_pulse),
        .start_drain_i    (start_drain_pulse),
        .acc_cont_i       (acc_cont),
        .skip_act_load_i  (skip_act_load),
        .lut_en_i         (lut_en),
        .zero_bias_i      (zero_bias),
        .compact_m1_i     (compact_m1_en),
        .state_i          (state),
        .cur_nb_i         (cur_nb),
        .sub_step_i       (sub_step),
        .k_grp_i          (k_grp),
        .is_dummy_pass_i  (is_dummy_pass),
        .n_blks_m1_i      (n_blks_m1),
        .k_passes_m1_i    (k_passes_m1),
        .swap_weights_i   (swap_weights),
        .drain_blk_i      (drain_blk),
        .drain_quant_req_i(drain_quant_req),
        .cfg_m_i          (cfg_m),
        .cfg_k_valid_i    (cfg_k_valid),
        .k_chunk_idx_i    (k_chunk_idx),
        .tile_m_i         (tile_m),
        .tile_n_i         (tile_n),
        .act_base_i       (act_base),
        .weight_base_i    (weight_base),
        .bias_base_i      (bias_base),
        .quant_base_i     (quant_base),
        .lut_base_i       (lut_base),
        .valid_m_o        (valid_m),
        .act_m_mode_o     (act_m_mode),
        .m_stride_bytes_o (m_stride_bytes),
        .preload_ready_o  (preload_ready),
        .w_blk_ready_o    (w_blk_ready),
        .lut_load_done_o  (lut_load_done),
        .quant_blk_ready_o(quant_blk_ready),
        .m_axi_araddr     (m_axi_araddr),
        .m_axi_arlen      (m_axi_arlen),
        .m_axi_arvalid    (m_axi_arvalid),
        .m_axi_arready    (m_axi_arready),
        .m_axi_rdata      (m_axi_rdata),
        .m_axi_rresp      (m_axi_rresp),
        .m_axi_rlast      (m_axi_rlast),
        .m_axi_rvalid     (m_axi_rvalid),
        .m_axi_rready     (m_axi_rready),
        .dma_act_we_o     (dma_act_we),
        .dma_act_addr_o   (dma_act_addr),
        .dma_act_wdata_o  (act_sram_wdata_o),
        .weight_shift_in_o(weight_shift_in_o),
        .weight_shift_en_o(weight_shift_en_o),
        .quant_shift_in_o (quant_shift_in_o),
        .quant_shift_en_o (quant_shift_en_o),
        .bias_wdata_o     (bias_wdata),
        .bias_blk_o       (bias_blk),
        .bias_we_o        (bias_we),
        .lut_addr_o       (lut_addr),
        .lut_wdata_o      (lut_wdata),
        .lut_we_o         (lut_we)
    );

    // Activation SRAM & Crossbar Driver
    npu_xfmr_addr #(
        .ARRAY_HEIGHT(ARRAY_HEIGHT)
    ) addr_inst (
        .state_i              (state),
        .act_m_mode_i         (act_m_mode),
        .k_grp_i              (k_grp),
        .is_dummy_pass_i      (is_dummy_pass),
        .cur_nb_i             (cur_nb),
        .sub_step_i           (sub_step),
        .prev_subblk_drained_i(prev_subblk_drained),
        .cfg_k_valid_i        (cfg_k_valid),
        .valid_m_i            (valid_m),
        .dma_act_we_i         (dma_act_we),
        .dma_act_addr_i       (dma_act_addr),
        .crossbar_sel_o       (crossbar_sel_o),
        .comp_act_we_o        (act_sram_we_o),
        .comp_act_addr_o      (act_sram_addr_o)
    );

    // Sub-Paged PSUM Bank A/B & LUT Address/Write-Enable Scheduler
    npu_xfmr_psum #(
        .ARRAY_WIDTH(ARRAY_WIDTH),
        .PSUM_WIDTH (PSUM_WIDTH)
    ) psum_inst (
        .state_i              (state),
        .pass_rem_i           (pass_rem),
        .first_fresh_pass_i   (first_fresh_pass),
        .cur_nb_i             (cur_nb),
        .sub_step_i           (sub_step),
        .prev_subblk_drained_i(prev_subblk_drained),
        .lut_en_i             (lut_en),
        .drain_psum_addr_i    (drain_psum_addr),
        .bias_wdata_i         (bias_wdata),
        .bias_blk_i           (bias_blk),
        .bias_we_i            (bias_we),
        .lut_addr_i           (lut_addr),
        .lut_wdata_i          (lut_wdata),
        .lut_we_i             (lut_we),
        .swap_val_o           (swap_val),
        .psum_lut_en_o        (psum_lut_en_o),
        .psum_A_addr_o        (psum_A_addr_o),
        .psum_A_we_o          (psum_A_we_o),
        .psum_A_wdata_o       (psum_A_wdata_o),
        .psum_B_addr_o        (psum_B_addr_o),
        .psum_B_we_o          (psum_B_we_o),
        .psum_B_wdata_o       (psum_B_wdata_o)
    );

    // Registered-Output AXI4 Burst Writer
    npu_xfmr_axi_writer #(
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .AXI_ADDR_WIDTH  (AXI_ADDR_WIDTH),
        .AXI_DATA_WIDTH  (AXI_DATA_WIDTH)
    ) axi_writer_inst (
        .clk_i              (clk_i),
        .rst_n              (rst_n),
        .start_i            (start_pulse),
        .next_tn_pulse_i    (next_tn_pulse),
        .start_drain_i      (start_drain_pulse),
        .state_i            (state),
        .lut_en_i           (lut_en),
        .causal_mask_en_i   (causal_mask_en),
        .force_full_n_blks_i(force_full_n_blks),
        .compact_m1_i       (compact_m1_en),
        .n_blks_m1_i        (n_blks_m1),
        .drain_blk_i        (drain_blk),
        .drain_wb_req_i     (drain_wb_req),
        .cfg_n_i            (cfg_n),
        .tile_m_i           (tile_m),
        .tile_n_i           (tile_n),
        .valid_m_i          (valid_m),
        .m_stride_bytes_i   (m_stride_bytes),
        .out_base_i         (out_base),
        .is_last_tn_o       (is_last_tn),
        .auto_n_blks_m1_o   (auto_n_blks_m1),
        .drain_psum_addr_o  (drain_psum_addr),
        .blk_wb_done_o      (blk_wb_done),
        .out_act_i          (out_act_i),
        .m_axi_awaddr       (m_axi_awaddr),
        .m_axi_awlen        (m_axi_awlen),
        .m_axi_awvalid      (m_axi_awvalid),
        .m_axi_awready      (m_axi_awready),
        .m_axi_wdata        (m_axi_wdata),
        .m_axi_wstrb        (m_axi_wstrb),
        .m_axi_wlast        (m_axi_wlast),
        .m_axi_wvalid       (m_axi_wvalid),
        .m_axi_wready       (m_axi_wready),
        .m_axi_bresp        (m_axi_bresp),
        .m_axi_bvalid       (m_axi_bvalid),
        .m_axi_bready       (m_axi_bready)
    );

endmodule
