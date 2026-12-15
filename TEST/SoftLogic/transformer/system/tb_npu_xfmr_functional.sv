// =============================================================================
// File: TEST/SoftLogic/transformer/system/tb_npu_xfmr_functional.sv
// Module: tb_npu_xfmr_functional
// Project: CrocoScale SoC — Transformer & Sub-Paged GEMM System Verification
//
// Description:
//   End-to-end AXI-only functional verification suite for npu_xfmr_sequencer
//   connected through efpga_boundary_harness to unmodified npu_wrapper and
//   System AXI4 RAM (axi_ram).
//
//   Strict Verification Contract:
//   - Input matrices, weights, biases, quant configs, and LUTs are pre-populated
//     exclusively in System AXI4 RAM (sys_ram_inst.mem).
//   - Execution is driven solely via AXI4-Lite MMIO CSR writes and verified
//     directly from System AXI4 RAM after soc_usr_irq[0] asserts (with optional
//     read-only PSUM diagnostic peeks when idle). Zero direct buffer injection.
//
//   Test Suites:
//   - Suite 1: Multi-Tile 64x128x128 GEMM + Per-Channel Requant + GELU LUT +
//              SKIP_ACT_LOAD A-tile reuse + Cycle/Efficiency/Bandwidth report.
//   - Suite 2: Multi-K-Chunk 32x200x64 GEMM (128 + 72 odd passes, ACC_CONT=1).
//   - Suite 3: Zero-Copy 5-Stage Chained Autoregressive Transformer Block
//              (Q -> Causal-Masked Softmax exp(QK^T) -> PV -> GELU FFN1 -> FFN2).
//   - Suite 4: Arbitrary Non-Multiple Matrix Dimensions (M=19, K=37, N=44).
// =============================================================================

`timescale 1ns / 1ps

module tb_npu_xfmr_functional;

    parameter int ARRAY_HEIGHT     = 8;
    parameter int ARRAY_WIDTH      = 8;
    parameter int TILE_SIZE        = 16;
    parameter int ACT_HALO_PAD     = 2;
    parameter int ACTIVATION_WIDTH = 8;
    parameter int WEIGHT_WIDTH     = 8;
    parameter int PSUM_WIDTH       = 32;
    parameter int SCALE_WIDTH      = 16;

    // AXI-Lite CSR Byte Offsets
    localparam logic [9:0] REG_CTRL        = 10'h000;
    localparam logic [9:0] REG_DIM_MN      = 10'h004;
    localparam logic [9:0] REG_DIM_KTILE   = 10'h008;
    localparam logic [9:0] REG_ACT_BASE    = 10'h00C;
    localparam logic [9:0] REG_WEIGHT_BASE = 10'h010;
    localparam logic [9:0] REG_OUT_BASE    = 10'h014;
    localparam logic [9:0] REG_BIAS_BASE   = 10'h018;
    localparam logic [9:0] REG_QUANT_BASE  = 10'h01C;
    localparam logic [9:0] REG_LUT_BASE    = 10'h020;

    // System AXI4 RAM Regions (512 KB, ADDR_WIDTH = 19)
    localparam logic [31:0] RAM_ACT_BASE    = 32'h0000_0000;
    localparam logic [31:0] RAM_OUT_LIN     = 32'h0000_8000;
    localparam logic [31:0] RAM_OUT_GELU    = 32'h0001_0000;
    localparam logic [31:0] RAM_BUF_Q       = 32'h0001_8000;
    localparam logic [31:0] RAM_BUF_P       = 32'h0001_C000;
    localparam logic [31:0] RAM_BUF_ATTN    = 32'h0002_0000;
    localparam logic [31:0] RAM_BUF_FFN1    = 32'h0002_4000;
    localparam logic [31:0] RAM_BUF_FFN2    = 32'h0002_8000;
    localparam logic [31:0] RAM_WEIGHT_BASE = 32'h0003_0000;
    localparam logic [31:0] RAM_BIAS_BASE   = 32'h0006_0000;
    localparam logic [31:0] RAM_QUANT_BASE  = 32'h0006_2000;
    localparam logic [31:0] RAM_LUT_GELU    = 32'h0006_4000;
    localparam logic [31:0] RAM_LUT_EXP     = 32'h0006_4400;

    logic clk;
    logic rst_n;

    // SoC-Facing AXI4-Lite Master Signals
    logic [9:0]  s_axil_awaddr;
    logic [2:0]  s_axil_awprot;
    logic        s_axil_awvalid;
    wire         s_axil_awready;
    logic [31:0] s_axil_wdata;
    logic [3:0]  s_axil_wstrb;
    logic        s_axil_wvalid;
    wire         s_axil_wready;
    wire  [1:0]  s_axil_bresp;
    wire         s_axil_bvalid;
    logic        s_axil_bready;
    logic [9:0]  s_axil_araddr;
    logic [2:0]  s_axil_arprot;
    logic        s_axil_arvalid;
    wire         s_axil_arready;
    wire  [31:0] s_axil_rdata;
    wire  [1:0]  s_axil_rresp;
    wire         s_axil_rvalid;
    logic        s_axil_rready;

    // Fabric-Facing AXI4-Lite Slave Signals
    wire [9:0]   fab_axil_awaddr;
    wire [2:0]   fab_axil_awprot;
    wire         fab_axil_awvalid;
    wire         fab_axil_awready;
    wire [31:0]  fab_axil_wdata;
    wire [3:0]   fab_axil_wstrb;
    wire         fab_axil_wvalid;
    wire         fab_axil_wready;
    wire [1:0]   fab_axil_bresp;
    wire         fab_axil_bvalid;
    wire         fab_axil_bready;
    wire [9:0]   fab_axil_araddr;
    wire [2:0]   fab_axil_arprot;
    wire         fab_axil_arvalid;
    wire         fab_axil_arready;
    wire [31:0]  fab_axil_rdata;
    wire [1:0]   fab_axil_rresp;
    wire         fab_axil_rvalid;
    wire         fab_axil_rready;

    wire [3:0]   fab_usr_irq;
    wire [3:0]   soc_usr_irq;

    // Fabric-Facing AXI4 Master Signals
    wire [31:0]  fab_axi_awaddr;
    wire [7:0]   fab_axi_awlen;
    wire         fab_axi_awvalid;
    wire         fab_axi_awready;
    wire [31:0]  fab_axi_wdata;
    wire [3:0]   fab_axi_wstrb;
    wire         fab_axi_wlast;
    wire         fab_axi_wvalid;
    wire         fab_axi_wready;
    wire [1:0]   fab_axi_bresp;
    wire         fab_axi_bvalid;
    wire         fab_axi_bready;

    wire [31:0]  fab_axi_araddr;
    wire [7:0]   fab_axi_arlen;
    wire         fab_axi_arvalid;
    wire         fab_axi_arready;
    wire [31:0]  fab_axi_rdata;
    wire [1:0]   fab_axi_rresp;
    wire         fab_axi_rlast;
    wire         fab_axi_rvalid;
    wire         fab_axi_rready;

    // SoC-Facing AXI4 Signals (Harness <-> System RAM)
    wire [31:0]  m_axi_awaddr;
    wire [7:0]   m_axi_awlen;
    wire [2:0]   m_axi_awsize;
    wire [1:0]   m_axi_awburst;
    wire         m_axi_awlock;
    wire [3:0]   m_axi_awcache;
    wire         m_axi_awvalid;
    wire         m_axi_awready;
    wire [31:0]  m_axi_wdata;
    wire [3:0]   m_axi_wstrb;
    wire         m_axi_wlast;
    wire         m_axi_wvalid;
    wire         m_axi_wready;
    wire [1:0]   m_axi_bresp;
    wire         m_axi_bvalid;
    wire         m_axi_bready;
    wire [31:0]  m_axi_araddr;
    wire [7:0]   m_axi_arlen;
    wire [2:0]   m_axi_arsize;
    wire [1:0]   m_axi_arburst;
    wire         m_axi_arlock;
    wire [3:0]   m_axi_arcache;
    wire         m_axi_arvalid;
    wire         m_axi_arready;
    wire [31:0]  m_axi_rdata;
    wire [1:0]   m_axi_rresp;
    wire         m_axi_rlast;
    wire         m_axi_rvalid;
    wire         m_axi_rready;

    // Fabric-Facing NPU Boundary Wires
    wire                                                 fab_npu_array_en;
    wire                                                 fab_npu_psum_systolic_en;
    wire                                                 fab_npu_psum_skew_en;
    wire                                                 fab_npu_psum_lut_en;
    wire                                                 fab_npu_compute_bank_swap;
    wire        [ARRAY_HEIGHT-1:0][3:0]                  fab_crossbar_sel;
    wire signed [ARRAY_HEIGHT-1:0][WEIGHT_WIDTH-1:0]     fab_weight_shift_in;
    wire        [ARRAY_HEIGHT-1:0]                       fab_weight_shift_en;
    wire                                                 fab_npu_swap_weights;
    wire        [29:0]                                   fab_npu_quant_shift_in;
    wire                                                 fab_npu_quant_shift_en;
    wire        [7:0]                                    fab_psum_A_addr;
    wire        [ARRAY_WIDTH-1:0]                        fab_psum_A_we;
    wire signed [PSUM_WIDTH-1:0]                         fab_psum_A_wdata;
    wire signed [PSUM_WIDTH-1:0]                         fab_psum_A_rdata;
    wire        [7:0]                                    fab_psum_B_addr;
    wire        [ARRAY_WIDTH-1:0]                        fab_psum_B_we;
    wire signed [PSUM_WIDTH-1:0]                         fab_psum_B_wdata;
    wire signed [PSUM_WIDTH-1:0]                         fab_psum_B_rdata;
    wire        [ARRAY_HEIGHT-1:0]                       fab_ext_act_sram_we;
    wire        [ARRAY_HEIGHT-1:0][8:0]                  fab_ext_act_sram_addr;
    wire        [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0] fab_ext_act_sram_wdata;
    wire        [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0] fab_act_sram_rdata;
    wire        [ARRAY_WIDTH-1:0][ACTIVATION_WIDTH-1:0]  fab_out_act = '0;
    wire        [3:0]                                    fab_slot_soft_rst_n;

    // Idle-only read-only PSUM diagnostic peek mux (identical to tb_npu_flex_functional)
    logic       tb_peek_en;
    logic [7:0] tb_peek_addr;
    logic [2:0] tb_peek_bank;

    wire [7:0]  mux_psum_A_addr = tb_peek_en ? tb_peek_addr : fab_psum_A_addr;
    wire [2:0]  mux_psum_A_bank = tb_peek_en ? tb_peek_bank : 3'd0;

    // NPU-Facing Harness Wires
    wire        [ARRAY_HEIGHT-1:0]                       npu_act_clk;
    wire                                                 npu_array_en;
    wire                                                 npu_psum_systolic_en;
    wire                                                 npu_psum_lut_en;
    wire                                                 npu_psum_skew_en;
    wire                                                 npu_compute_bank_swap;
    wire                                                 npu_swap_weights;
    wire        [29:0]                                   npu_quant_shift_in;
    wire                                                 npu_quant_shift_en;
    wire                                                 npu_act_unsigned;
    wire                                                 npu_weight_unsigned;
    wire                                                 npu_act_int4_en;
    wire        [1:0]                                    npu_psum_in_shift;
    wire        [1:0]                                    npu_psum_rdata_mode;
    wire        [ARRAY_HEIGHT-1:0][3:0]                  npu_crossbar_sel;
    wire signed [ARRAY_HEIGHT-1:0][WEIGHT_WIDTH-1:0]     npu_weight_shift_in;
    wire        [ARRAY_HEIGHT-1:0]                       npu_weight_shift_en;
    wire        [ARRAY_HEIGHT-1:0]                       npu_ext_act_sram_we;
    wire        [ARRAY_HEIGHT-1:0][8:0]                  npu_ext_act_sram_addr;
    wire        [ARRAY_HEIGHT-1:0][8:0]                  npu_ext_act_sram_waddr;
    wire        [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0] npu_ext_act_sram_wdata;
    wire        [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0] npu_act_sram_rdata;
    wire        [8:0]                                    npu_psum_A_addr;
    wire        [ARRAY_WIDTH-1:0]                        npu_psum_A_we;
    wire signed [PSUM_WIDTH-1:0]                         npu_psum_A_wdata;
    wire        [2:0]                                    npu_psum_A_read_bank_sel;
    wire signed [PSUM_WIDTH-1:0]                         npu_psum_A_rdata;
    wire        [8:0]                                    npu_psum_B_addr;
    wire        [ARRAY_WIDTH-1:0]                        npu_psum_B_we;
    wire signed [PSUM_WIDTH-1:0]                         npu_psum_B_wdata;
    wire        [2:0]                                    npu_psum_B_read_bank_sel;
    wire signed [PSUM_WIDTH-1:0]                         npu_psum_B_rdata;
    wire        [ARRAY_HEIGHT-1:0]                       npu_ext_act_sram_re;
    wire                                                 npu_psum_A_re;
    wire                                                 npu_psum_B_re;

    initial clk = 1'b0;
    always #5 clk = ~clk;

    // Cycle & AXI Bandwidth Profiling Counters (Read-Only Passive Monitors)
    longint prof_total_cycles;
    longint prof_compute_cycles;
    longint prof_axi_rd_beats;
    longint prof_axi_wr_beats;
    bit     prof_active;

    always @(posedge clk) begin
        if (prof_active) begin
            prof_total_cycles <= prof_total_cycles + 1;
            if (npu_array_en) begin
                prof_compute_cycles <= prof_compute_cycles + 1;
            end
            if (m_axi_rvalid && m_axi_rready) begin
                prof_axi_rd_beats <= prof_axi_rd_beats + 1;
            end
            if (m_axi_wvalid && m_axi_wready) begin
                prof_axi_wr_beats <= prof_axi_wr_beats + 1;
            end
        end
    end

    // System AXI4 RAM (512 KB)
    axi_ram #(
        .DATA_WIDTH     (32),
        .ADDR_WIDTH     (19),
        .ID_WIDTH       (8),
        .PIPELINE_OUTPUT(0)
    ) sys_ram_inst (
        .clk          (clk),
        .rst          (~rst_n),
        .s_axi_awid   (8'd0),
        .s_axi_awaddr (m_axi_awaddr[18:0]),
        .s_axi_awlen  (m_axi_awlen),
        .s_axi_awsize (m_axi_awsize),
        .s_axi_awburst(m_axi_awburst),
        .s_axi_awlock (m_axi_awlock),
        .s_axi_awcache(m_axi_awcache),
        .s_axi_awprot (3'd0),
        .s_axi_awvalid(m_axi_awvalid),
        .s_axi_awready(m_axi_awready),
        .s_axi_wdata  (m_axi_wdata),
        .s_axi_wstrb  (m_axi_wstrb),
        .s_axi_wlast  (m_axi_wlast),
        .s_axi_wvalid (m_axi_wvalid),
        .s_axi_wready (m_axi_wready),
        .s_axi_bid    (),
        .s_axi_bresp  (m_axi_bresp),
        .s_axi_bvalid (m_axi_bvalid),
        .s_axi_bready (m_axi_bready),
        .s_axi_arid   (8'd0),
        .s_axi_araddr (m_axi_araddr[18:0]),
        .s_axi_arlen  (m_axi_arlen),
        .s_axi_arsize (m_axi_arsize),
        .s_axi_arburst(m_axi_arburst),
        .s_axi_arlock (m_axi_arlock),
        .s_axi_arcache(m_axi_arcache),
        .s_axi_arprot (3'd0),
        .s_axi_arvalid(m_axi_arvalid),
        .s_axi_arready(m_axi_arready),
        .s_axi_rid    (),
        .s_axi_rdata  (m_axi_rdata),
        .s_axi_rresp  (m_axi_rresp),
        .s_axi_rlast  (m_axi_rlast),
        .s_axi_rvalid (m_axi_rvalid),
        .s_axi_rready (m_axi_rready)
    );

    // Physical Perimeter BEL Boundary Harness
    efpga_boundary_harness #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .WEIGHT_WIDTH    (WEIGHT_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH),
        .CFG_AXI_M       (12'hF3E),
        .CFG_NPU_CTRL    (12'h000),
        .CFG_DEBUG       (24'h00_0004)
    ) harness_inst (
        .clk_i                   (clk),
        .s_axil_awaddr           (s_axil_awaddr),
        .s_axil_awprot           (s_axil_awprot),
        .s_axil_awvalid          (s_axil_awvalid),
        .s_axil_awready          (s_axil_awready),
        .s_axil_wdata            (s_axil_wdata),
        .s_axil_wstrb            (s_axil_wstrb),
        .s_axil_wvalid           (s_axil_wvalid),
        .s_axil_wready           (s_axil_wready),
        .s_axil_bresp            (s_axil_bresp),
        .s_axil_bvalid           (s_axil_bvalid),
        .s_axil_bready           (s_axil_bready),
        .s_axil_araddr           (s_axil_araddr),
        .s_axil_arprot           (s_axil_arprot),
        .s_axil_arvalid          (s_axil_arvalid),
        .s_axil_arready          (s_axil_arready),
        .s_axil_rdata            (s_axil_rdata),
        .s_axil_rresp            (s_axil_rresp),
        .s_axil_rvalid           (s_axil_rvalid),
        .s_axil_rready           (s_axil_rready),
        .m_axi_awaddr            (m_axi_awaddr),
        .m_axi_awlen             (m_axi_awlen),
        .m_axi_awsize            (m_axi_awsize),
        .m_axi_awburst           (m_axi_awburst),
        .m_axi_awlock            (m_axi_awlock),
        .m_axi_awcache           (m_axi_awcache),
        .m_axi_awvalid           (m_axi_awvalid),
        .m_axi_awready           (m_axi_awready),
        .m_axi_wdata             (m_axi_wdata),
        .m_axi_wstrb             (m_axi_wstrb),
        .m_axi_wlast             (m_axi_wlast),
        .m_axi_wvalid            (m_axi_wvalid),
        .m_axi_wready            (m_axi_wready),
        .m_axi_bresp             (m_axi_bresp),
        .m_axi_bvalid            (m_axi_bvalid),
        .m_axi_bready            (m_axi_bready),
        .m_axi_araddr            (m_axi_araddr),
        .m_axi_arlen             (m_axi_arlen),
        .m_axi_arsize            (m_axi_arsize),
        .m_axi_arburst           (m_axi_arburst),
        .m_axi_arlock            (m_axi_arlock),
        .m_axi_arcache           (m_axi_arcache),
        .m_axi_arvalid           (m_axi_arvalid),
        .m_axi_arready           (m_axi_arready),
        .m_axi_rdata             (m_axi_rdata),
        .m_axi_rresp             (m_axi_rresp),
        .m_axi_rlast             (m_axi_rlast),
        .m_axi_rvalid            (m_axi_rvalid),
        .m_axi_rready            (m_axi_rready),
        .pmod_io_i               (8'h00),
        .pmod_io_o               (),
        .pmod_io_oe_o            (),
        .soc_debug_out_i         (32'd0),
        .soc_debug_in_o          (),
        .soc_usr_irq_o           (soc_usr_irq),
        .soc_slot_soft_rst_n_i   ({3'b0, rst_n}),
        .npu_act_clk             (npu_act_clk),
        .npu_array_en            (npu_array_en),
        .npu_psum_systolic_en    (npu_psum_systolic_en),
        .npu_psum_lut_en         (npu_psum_lut_en),
        .npu_psum_skew_en        (npu_psum_skew_en),
        .npu_compute_bank_swap   (npu_compute_bank_swap),
        .npu_swap_weights        (npu_swap_weights),
        .npu_quant_shift_in      (npu_quant_shift_in),
        .npu_quant_shift_en      (npu_quant_shift_en),
        .npu_act_unsigned        (npu_act_unsigned),
        .npu_weight_unsigned     (npu_weight_unsigned),
        .npu_act_int4_en         (npu_act_int4_en),
        .npu_psum_in_shift       (npu_psum_in_shift),
        .npu_psum_rdata_mode     (npu_psum_rdata_mode),
        .npu_crossbar_sel        (npu_crossbar_sel),
        .npu_weight_shift_in     (npu_weight_shift_in),
        .npu_weight_shift_en     (npu_weight_shift_en),
        .npu_ext_act_sram_we     (npu_ext_act_sram_we),
        .npu_ext_act_sram_re     (npu_ext_act_sram_re),
        .npu_ext_act_sram_addr   (npu_ext_act_sram_addr),
        .npu_ext_act_sram_waddr  (npu_ext_act_sram_waddr),
        .npu_ext_act_sram_wdata  (npu_ext_act_sram_wdata),
        .npu_act_sram_rdata      (npu_act_sram_rdata),
        .npu_psum_A_addr         (npu_psum_A_addr),
        .npu_psum_A_we           (npu_psum_A_we),
        .npu_psum_A_re           (npu_psum_A_re),
        .npu_psum_A_wdata        (npu_psum_A_wdata),
        .npu_psum_A_read_bank_sel(npu_psum_A_read_bank_sel),
        .npu_psum_A_rdata        (npu_psum_A_rdata),
        .npu_psum_B_addr         (npu_psum_B_addr),
        .npu_psum_B_we           (npu_psum_B_we),
        .npu_psum_B_re           (npu_psum_B_re),
        .npu_psum_B_wdata        (npu_psum_B_wdata),
        .npu_psum_B_read_bank_sel(npu_psum_B_read_bank_sel),
        .npu_psum_B_rdata        (npu_psum_B_rdata),
        .fab_axil_awaddr         (fab_axil_awaddr),
        .fab_axil_awprot         (fab_axil_awprot),
        .fab_axil_awvalid        (fab_axil_awvalid),
        .fab_axil_awready        (fab_axil_awready),
        .fab_axil_wdata          (fab_axil_wdata),
        .fab_axil_wstrb          (fab_axil_wstrb),
        .fab_axil_wvalid         (fab_axil_wvalid),
        .fab_axil_wready         (fab_axil_wready),
        .fab_axil_bresp          (fab_axil_bresp),
        .fab_axil_bvalid         (fab_axil_bvalid),
        .fab_axil_bready         (fab_axil_bready),
        .fab_axil_araddr         (fab_axil_araddr),
        .fab_axil_arprot         (fab_axil_arprot),
        .fab_axil_arvalid        (fab_axil_arvalid),
        .fab_axil_arready        (fab_axil_arready),
        .fab_axil_rdata          (fab_axil_rdata),
        .fab_axil_rresp          (fab_axil_rresp),
        .fab_axil_rvalid         (fab_axil_rvalid),
        .fab_axil_rready         (fab_axil_rready),
        .fab_axi_awaddr          (fab_axi_awaddr),
        .fab_axi_awlen           (fab_axi_awlen),
        .fab_axi_awsize          (3'd2),
        .fab_axi_awburst         (2'b01),
        .fab_axi_awlock          (1'b0),
        .fab_axi_awcache         (4'd0),
        .fab_axi_awvalid         (fab_axi_awvalid),
        .fab_axi_awready         (fab_axi_awready),
        .fab_axi_wdata           (fab_axi_wdata),
        .fab_axi_wstrb           (fab_axi_wstrb),
        .fab_axi_wlast           (fab_axi_wlast),
        .fab_axi_wvalid          (fab_axi_wvalid),
        .fab_axi_wready          (fab_axi_wready),
        .fab_axi_bresp           (fab_axi_bresp),
        .fab_axi_bvalid          (fab_axi_bvalid),
        .fab_axi_bready          (fab_axi_bready),
        .fab_axi_araddr          (fab_axi_araddr),
        .fab_axi_arlen           (fab_axi_arlen),
        .fab_axi_arsize          (3'd2),
        .fab_axi_arburst         (2'b01),
        .fab_axi_arlock          (1'b0),
        .fab_axi_arcache         (4'd0),
        .fab_axi_arvalid         (fab_axi_arvalid),
        .fab_axi_arready         (fab_axi_arready),
        .fab_axi_rdata           (fab_axi_rdata),
        .fab_axi_rresp           (fab_axi_rresp),
        .fab_axi_rlast           (fab_axi_rlast),
        .fab_axi_rvalid          (fab_axi_rvalid),
        .fab_axi_rready          (fab_axi_rready),
        .fab_pmod_i              (),
        .fab_pmod_o              (8'h00),
        .fab_pmod_oe             (8'h00),
        .fab_npu_array_en        (fab_npu_array_en),
        .fab_npu_psum_systolic_en(fab_npu_psum_systolic_en),
        .fab_npu_psum_lut_en     (fab_npu_psum_lut_en),
        .fab_npu_psum_skew_en    (fab_npu_psum_skew_en),
        .fab_npu_compute_bank_swap(fab_npu_compute_bank_swap),
        .fab_npu_swap_weights    (fab_npu_swap_weights),
        .fab_npu_quant_shift_in  (fab_npu_quant_shift_in),
        .fab_npu_quant_shift_en  (fab_npu_quant_shift_en),
        .fab_npu_act_unsigned    (1'b0),
        .fab_npu_weight_unsigned (1'b0),
        .fab_npu_act_int4_en     (1'b0),
        .fab_npu_psum_in_shift   (2'b00),
        .fab_npu_psum_rdata_mode (2'b00),
        .fab_crossbar_sel        (fab_crossbar_sel),
        .fab_weight_shift_in     (fab_weight_shift_in),
        .fab_weight_shift_en     (fab_weight_shift_en),
        .fab_ext_act_sram_we     (fab_ext_act_sram_we),
        .fab_ext_act_sram_re     ({ARRAY_HEIGHT{1'b1}}),
        .fab_ext_act_sram_addr   (fab_ext_act_sram_addr),
        .fab_ext_act_sram_waddr  (fab_ext_act_sram_addr),
        .fab_ext_act_sram_wdata  (fab_ext_act_sram_wdata),
        .fab_act_sram_rdata      (fab_act_sram_rdata),
        .fab_psum_A_addr         ({1'b0, mux_psum_A_addr}),
        .fab_psum_A_we           (fab_psum_A_we),
        .fab_psum_A_re           (1'b1),
        .fab_psum_A_wdata        (fab_psum_A_wdata),
        .fab_psum_A_read_bank_sel(mux_psum_A_bank),
        .fab_psum_A_rdata        (fab_psum_A_rdata),
        .fab_psum_B_addr         ({1'b0, fab_psum_B_addr}),
        .fab_psum_B_we           (fab_psum_B_we),
        .fab_psum_B_re           (1'b1),
        .fab_psum_B_wdata        (fab_psum_B_wdata),
        .fab_psum_B_read_bank_sel(3'd0),
        .fab_psum_B_rdata        (fab_psum_B_rdata),
        .fab_debug_out_o         (),
        .fab_debug_in_i          (32'd0),
        .fab_usr_irq_i           (fab_usr_irq),
        .fab_slot_soft_rst_n_o   (fab_slot_soft_rst_n)
    );

    // DUT: PSUM-Subpaged Transformer & GEMM Soft-Logic Controller
    npu_xfmr_sequencer #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .WEIGHT_WIDTH    (WEIGHT_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH)
    ) dut (
        .clk_i              (clk),
        .rst_n              (fab_slot_soft_rst_n[0]),
        .s_axil_awaddr      (fab_axil_awaddr),
        .s_axil_awprot      (fab_axil_awprot),
        .s_axil_awvalid     (fab_axil_awvalid),
        .s_axil_awready     (fab_axil_awready),
        .s_axil_wdata       (fab_axil_wdata),
        .s_axil_wstrb       (fab_axil_wstrb),
        .s_axil_wvalid      (fab_axil_wvalid),
        .s_axil_wready      (fab_axil_wready),
        .s_axil_bresp       (fab_axil_bresp),
        .s_axil_bvalid      (fab_axil_bvalid),
        .s_axil_bready      (fab_axil_bready),
        .s_axil_araddr      (fab_axil_araddr),
        .s_axil_arprot      (fab_axil_arprot),
        .s_axil_arvalid     (fab_axil_arvalid),
        .s_axil_arready     (fab_axil_arready),
        .s_axil_rdata       (fab_axil_rdata),
        .s_axil_rresp       (fab_axil_rresp),
        .s_axil_rvalid      (fab_axil_rvalid),
        .s_axil_rready      (fab_axil_rready),
        .m_axi_awaddr       (fab_axi_awaddr),
        .m_axi_awlen        (fab_axi_awlen),
        .m_axi_awvalid      (fab_axi_awvalid),
        .m_axi_awready      (fab_axi_awready),
        .m_axi_wdata        (fab_axi_wdata),
        .m_axi_wstrb        (fab_axi_wstrb),
        .m_axi_wlast        (fab_axi_wlast),
        .m_axi_wvalid       (fab_axi_wvalid),
        .m_axi_wready       (fab_axi_wready),
        .m_axi_bresp        (fab_axi_bresp),
        .m_axi_bvalid       (fab_axi_bvalid),
        .m_axi_bready       (fab_axi_bready),
        .m_axi_araddr       (fab_axi_araddr),
        .m_axi_arlen        (fab_axi_arlen),
        .m_axi_arvalid      (fab_axi_arvalid),
        .m_axi_arready      (fab_axi_arready),
        .m_axi_rdata        (fab_axi_rdata),
        .m_axi_rresp        (fab_axi_rresp),
        .m_axi_rlast        (fab_axi_rlast),
        .m_axi_rvalid       (fab_axi_rvalid),
        .m_axi_rready       (fab_axi_rready),
        .usr_irq_o          (fab_usr_irq),
        .array_en_o         (fab_npu_array_en),
        .psum_systolic_en_o (fab_npu_psum_systolic_en),
        .psum_skew_en_o     (fab_npu_psum_skew_en),
        .psum_lut_en_o      (fab_npu_psum_lut_en),
        .compute_bank_swap_o(fab_npu_compute_bank_swap),
        .crossbar_sel_o     (fab_crossbar_sel),
        .act_sram_addr_o    (fab_ext_act_sram_addr),
        .act_sram_we_o      (fab_ext_act_sram_we),
        .act_sram_wdata_o   (fab_ext_act_sram_wdata),
        .act_sram_rdata_i   (fab_act_sram_rdata),
        .out_act_i          (fab_out_act),
        .weight_shift_in_o  (fab_weight_shift_in),
        .weight_shift_en_o  (fab_weight_shift_en),
        .swap_weights_o     (fab_npu_swap_weights),
        .quant_shift_in_o   (fab_npu_quant_shift_in),
        .quant_shift_en_o   (fab_npu_quant_shift_en),
        .psum_A_addr_o      (fab_psum_A_addr),
        .psum_A_we_o        (fab_psum_A_we),
        .psum_A_wdata_o     (fab_psum_A_wdata),
        .psum_B_addr_o      (fab_psum_B_addr),
        .psum_B_we_o        (fab_psum_B_we),
        .psum_B_wdata_o     (fab_psum_B_wdata)
    );

    // Unmodified Hardened NPU Complex
    npu_wrapper #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .TILE_SIZE       (TILE_SIZE),
        .ACT_HALO_PAD    (ACT_HALO_PAD),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .WEIGHT_WIDTH    (WEIGHT_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH),
        .SCALE_WIDTH     (SCALE_WIDTH)
    ) npu_inst (
        .clk_i               (clk),
        .act_clk_i           (npu_act_clk),
        .array_en            (npu_array_en),
        .psum_systolic_en    (npu_psum_systolic_en),
        .psum_lut_en         (npu_psum_lut_en),
        .act_unsigned        (npu_act_unsigned),
        .weight_unsigned     (npu_weight_unsigned),
        .act_int4_en         (npu_act_int4_en),
        .psum_in_shift       (npu_psum_in_shift),
        .psum_rdata_mode     (npu_psum_rdata_mode),
        .psum_skew_en        (npu_psum_skew_en),
        .compute_bank_swap   (npu_compute_bank_swap),
        .crossbar_sel        (npu_crossbar_sel),
        .weight_shift_in     (npu_weight_shift_in),
        .weight_shift_en     (npu_weight_shift_en),
        .swap_weights        (npu_swap_weights),
        .quant_shift_in      (npu_quant_shift_in),
        .quant_shift_en      (npu_quant_shift_en),
        .psum_A_addr         (npu_psum_A_addr),
        .psum_A_we           (npu_psum_A_we),
        .psum_A_re           (npu_psum_A_re),
        .psum_A_wdata        (npu_psum_A_wdata),
        .psum_A_read_bank_sel(npu_psum_A_read_bank_sel),
        .psum_A_rdata        (npu_psum_A_rdata),
        .psum_B_addr         (npu_psum_B_addr),
        .psum_B_we           (npu_psum_B_we),
        .psum_B_re           (npu_psum_B_re),
        .psum_B_wdata        (npu_psum_B_wdata),
        .psum_B_read_bank_sel(npu_psum_B_read_bank_sel),
        .psum_B_rdata        (npu_psum_B_rdata),
        .ext_act_sram_we     (npu_ext_act_sram_we),
        .ext_act_sram_re     (npu_ext_act_sram_re),
        .ext_act_sram_addr   (npu_ext_act_sram_addr),
        .ext_act_sram_waddr  (npu_ext_act_sram_waddr),
        .ext_act_sram_wdata  (npu_ext_act_sram_wdata),
        .act_sram_rdata      (npu_act_sram_rdata)
    );

    // =========================================================================
    // AXI4-Lite Master Driver Tasks
    // =========================================================================
    task automatic axil_write(input logic [9:0] addr, input logic [31:0] data);
        @(posedge clk);
        s_axil_awaddr  <= addr;
        s_axil_awprot  <= 3'd0;
        s_axil_awvalid <= 1'b1;
        s_axil_wdata   <= data;
        s_axil_wstrb   <= 4'hF;
        s_axil_wvalid  <= 1'b1;
        s_axil_bready  <= 1'b1;

        while (!(s_axil_awready && s_axil_wready)) @(posedge clk);
        @(posedge clk);
        s_axil_awvalid <= 1'b0;
        s_axil_wvalid  <= 1'b0;

        while (!s_axil_bvalid) @(posedge clk);
        @(posedge clk);
        s_axil_bready  <= 1'b0;
    endtask

    task automatic wait_for_done();
        @(posedge clk);
        while (soc_usr_irq[0] !== 1'b1) @(posedge clk);
    endtask

    function automatic logic [31:0] make_ctrl(
        input bit       start,
        input bit       start_drain,
        input bit       auto_drain,
        input bit       acc_cont,
        input bit       skip_act_load,
        input bit       lut_en,
        input bit       causal_mask_en,
        input bit [2:0] n_blks_m1,
        input bit [3:0] k_passes_m1
    );
        return {16'd0, k_passes_m1, 1'b0, n_blks_m1, 1'b0,
                causal_mask_en, lut_en, skip_act_load, acc_cont, auto_drain, start_drain, start};
    endfunction

    function automatic logic [31:0] make_ctrl_ext(
        input bit       start,
        input bit       start_drain,
        input bit       auto_drain,
        input bit       acc_cont,
        input bit       skip_act_load,
        input bit       lut_en,
        input bit       causal_mask_en,
        input bit       zero_bias,
        input bit [2:0] n_blks_m1,
        input bit [6:0] k_passes_m1,
        input bit [2:0] k_valid_hi
    );
        return {9'd0, k_valid_hi, 1'b0, k_passes_m1, 1'b0, n_blks_m1,
                zero_bias, causal_mask_en, lut_en, skip_act_load, acc_cont, auto_drain, start_drain, start};
    endfunction

    // =========================================================================
    // System AXI4 RAM Packing & Verification Helpers ([ceil(Cols/4)][M_stride][4])
    // =========================================================================
    function automatic int calc_m_stride(input int m_dim);
        return ((m_dim + 31) / 32) * 32;
    endfunction

    function automatic logic signed [7:0] read_ram_mat_byte(
        input int base_addr,
        input int m_dim,
        input int row_idx,
        input int col_idx
    );
        int m_stride, strip_idx, lane_idx, word_addr;
        logic [31:0] w_val;
        m_stride  = calc_m_stride(m_dim);
        strip_idx = col_idx / 4;
        lane_idx  = col_idx % 4;
        word_addr = (base_addr >> 2) + strip_idx * m_stride + row_idx;
        w_val     = sys_ram_inst.mem[word_addr];
        case (lane_idx)
            0: return $signed(w_val[7:0]);
            1: return $signed(w_val[15:8]);
            2: return $signed(w_val[23:16]);
            3: return $signed(w_val[31:24]);
        endcase
    endfunction

    // Module-scope staging buffers for Icarus Verilog compatibility (no unpacked task array ports)
    logic [7:0]         stg_lut  [0 : 255];
    logic [31:0]        stg_qcfg [0 : 255];
    logic signed [31:0] stg_bias [0 : 255];
    logic signed [7:0]  stg_a    [0 : 16383];
    logic signed [7:0]  stg_b    [0 : 98303];

    task automatic write_lut_to_ram(input int base_addr);
        for (int w = 0; w < 64; w++) begin
            sys_ram_inst.mem[(base_addr >> 2) + w] = {
                stg_lut[w * 4 + 3],
                stg_lut[w * 4 + 2],
                stg_lut[w * 4 + 1],
                stg_lut[w * 4 + 0]
            };
        end
    endtask

    // Packs quantizer config in shift-chain order ([7..0] per 8-col sub-block)
    task automatic write_qcfg_to_ram(input int base_addr, input int n_dim);
        int num_blks;
        num_blks = (n_dim + 7) / 8;
        for (int blk = 0; blk < num_blks; blk++) begin
            for (int b = 0; b < 8; b++) begin
                int col;
                col = blk * 8 + (7 - b);
                sys_ram_inst.mem[(base_addr >> 2) + blk * 8 + b] = (col < n_dim) ? stg_qcfg[col] : 32'd0;
            end
        end
    endtask

    task automatic write_bias_to_ram(input int base_addr, input int n_dim);
        int num_blks;
        num_blks = (n_dim + 7) / 8;
        for (int c = 0; c < num_blks * 8; c++) begin
            sys_ram_inst.mem[(base_addr >> 2) + c] = (c < n_dim) ? stg_bias[c] : 32'sd0;
        end
    endtask

    task automatic write_mat_a_to_ram(input int base_addr, input int m_dim, input int k_dim);
        int m_stride, num_strips;
        m_stride   = calc_m_stride(m_dim);
        num_strips = (k_dim + 3) / 4;
        for (int s = 0; s < num_strips; s++) begin
            for (int r = 0; r < m_stride; r++) begin
                logic [7:0] b0, b1, b2, b3;
                if (r < m_dim) begin
                    b0 = ((s * 4 + 0) < k_dim) ? stg_a[r * k_dim + s * 4 + 0] : 8'd0;
                    b1 = ((s * 4 + 1) < k_dim) ? stg_a[r * k_dim + s * 4 + 1] : 8'd0;
                    b2 = ((s * 4 + 2) < k_dim) ? stg_a[r * k_dim + s * 4 + 2] : 8'd0;
                    b3 = ((s * 4 + 3) < k_dim) ? stg_a[r * k_dim + s * 4 + 3] : 8'd0;
                end else begin
                    b0 = 8'hAA; b1 = 8'hAA; b2 = 8'hAA; b3 = 8'hAA;
                end
                sys_ram_inst.mem[(base_addr >> 2) + s * m_stride + r] = {b3, b2, b1, b0};
            end
        end
    endtask

    // Packs weight tile B[k_start .. k_start+k_len-1, n_start .. n_start+n_blks*8-1]
    // into 16-word blocks ordered by (k_pass, n_blk) returning next byte address
    function automatic int write_weight_tile_to_ram(
        input int byte_addr,
        input int k_total,
        input int n_total,
        input int k_start,
        input int k_len,
        input int n_start,
        input int n_blks
    );
        int num_passes, w_ptr;
        num_passes = (k_len + 7) / 8;
        w_ptr      = byte_addr >> 2;
        for (int p = 0; p < num_passes; p++) begin
            for (int nb = 0; nb < n_blks; nb++) begin
                for (int beat = 0; beat < 8; beat++) begin
                    int col;
                    logic [7:0] w0, w1, w2, w3;
                    col = n_start + nb * 8 + (7 - beat);
                    for (int half = 0; half < 2; half++) begin
                        int r0, r1, r2, r3;
                        r0 = k_start + p * 8 + half * 4 + 0;
                        r1 = k_start + p * 8 + half * 4 + 1;
                        r2 = k_start + p * 8 + half * 4 + 2;
                        r3 = k_start + p * 8 + half * 4 + 3;
                        w0 = (r0 < (k_start + k_len) && r0 < k_total && col < n_total) ? stg_b[r0 * n_total + col] : 8'sd0;
                        w1 = (r1 < (k_start + k_len) && r1 < k_total && col < n_total) ? stg_b[r1 * n_total + col] : 8'sd0;
                        w2 = (r2 < (k_start + k_len) && r2 < k_total && col < n_total) ? stg_b[r2 * n_total + col] : 8'sd0;
                        w3 = (r3 < (k_start + k_len) && r3 < k_total && col < n_total) ? stg_b[r3 * n_total + col] : 8'sd0;
                        sys_ram_inst.mem[w_ptr + half * 8 + beat] = {w3, w2, w1, w0};
                    end
                end
                w_ptr += 16;
            end
        end
        return w_ptr << 2;
    endfunction

    task automatic resolve_mem_dir(input string sample_file, output string mem_dir);
        int fd;
        int found;
        found = 0;

        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
            if (mem_dir.len() > 0 && mem_dir[mem_dir.len()-1] != "/" && mem_dir[mem_dir.len()-1] != "\\")
                mem_dir = $sformatf("%s/", mem_dir);
            fd = $fopen($sformatf("%s%s", mem_dir, sample_file), "r");
            if (fd != 0) begin $fclose(fd); found = 1; end
        end

        if (!found) begin
            mem_dir = "TEST/GoldenReference/";
            fd = $fopen($sformatf("%s%s", mem_dir, sample_file), "r");
            if (fd != 0) begin $fclose(fd); found = 1; end
        end

        if (!found) begin
            $fatal(1, "Required test vector file '%s' was NOT found!", sample_file);
        end
    endtask

    // Golden Reference Arrays
    logic [7:0]        lut_gelu_mem [0:255];
    logic [7:0]        lut_exp_mem  [0:255];

    logic signed [7:0]  s1_a        [0 : 64*128 - 1];
    logic signed [7:0]  s1_b        [0 : 128*128 - 1];
    logic signed [31:0] s1_bias     [0 : 127];
    logic [31:0]        s1_qcfg     [0 : 127];
    logic signed [31:0] s1_psum     [0 : 64*128 - 1];
    logic signed [7:0]  s1_gold_lin [0 : 64*128 - 1];
    logic signed [7:0]  s1_gold_gelu[0 : 64*128 - 1];

    logic signed [7:0]  s2_a        [0 : 32*200 - 1];
    logic signed [7:0]  s2_b        [0 : 200*64 - 1];
    logic signed [31:0] s2_bias     [0 : 63];
    logic [31:0]        s2_qcfg     [0 : 63];
    logic signed [31:0] s2_psum     [0 : 32*64 - 1];
    logic signed [7:0]  s2_gold_gelu[0 : 32*64 - 1];

    logic signed [7:0]  s3_x        [0 : 32*64 - 1];
    logic signed [7:0]  s3_wq       [0 : 64*64 - 1];
    logic signed [31:0] s3_bq       [0 : 63];
    logic [31:0]        s3_qqcfg    [0 : 63];
    logic signed [7:0]  s3_q_gold   [0 : 32*64 - 1];

    logic signed [7:0]  s3_kt       [0 : 64*32 - 1];
    logic signed [31:0] s3_bs       [0 : 31];
    logic [31:0]        s3_sqcfg    [0 : 31];
    logic signed [7:0]  s3_p_gold   [0 : 32*32 - 1];

    logic signed [7:0]  s3_v        [0 : 32*64 - 1];
    logic signed [31:0] s3_bv       [0 : 63];
    logic [31:0]        s3_vqcfg    [0 : 63];
    logic signed [7:0]  s3_a_gold   [0 : 32*64 - 1];

    logic signed [7:0]  s3_w1       [0 : 64*128 - 1];
    logic signed [31:0] s3_b1       [0 : 127];
    logic [31:0]        s3_f1qcfg   [0 : 127];
    logic signed [7:0]  s3_f1_gold  [0 : 32*128 - 1];

    logic signed [7:0]  s3_w2       [0 : 128*64 - 1];
    logic signed [31:0] s3_b2       [0 : 63];
    logic [31:0]        s3_f2qcfg   [0 : 63];
    logic signed [7:0]  s3_f2_gold  [0 : 32*64 - 1];

    // Simulation Watchdog
    initial begin
        #10_000_000;
        $fatal(1, "Simulation Watchdog Timeout!");
    end

    initial begin
        string mem_dir;
        int total_errors;
        int w_next_addr;

        total_errors = 0;
        prof_active  = 1'b0;

        $display("\n=========================================================================================");
        $display("   CrocoScale SoC — PSUM-SUBPAGED TRANSFORMER & GEMM SOFT-LOGIC VERIFICATION SUITE      ");
        $display("=========================================================================================");

        resolve_mem_dir("xfmr_lut_gelu.mem", mem_dir);
        $display("[INFO] Resolved memory directory: '%s'", mem_dir);

        $readmemh({mem_dir, "xfmr_lut_gelu.mem"},    lut_gelu_mem);
        $readmemh({mem_dir, "xfmr_lut_exp.mem"},     lut_exp_mem);

        $readmemh({mem_dir, "xfmr_s1_a.mem"},        s1_a);
        $readmemh({mem_dir, "xfmr_s1_b.mem"},        s1_b);
        $readmemh({mem_dir, "xfmr_s1_bias.mem"},     s1_bias);
        $readmemh({mem_dir, "xfmr_s1_qcfg.mem"},     s1_qcfg);
        $readmemh({mem_dir, "xfmr_s1_psum.mem"},     s1_psum);
        $readmemh({mem_dir, "xfmr_s1_out_lin.mem"},  s1_gold_lin);
        $readmemh({mem_dir, "xfmr_s1_out_gelu.mem"}, s1_gold_gelu);

        $readmemh({mem_dir, "xfmr_s2_a.mem"},        s2_a);
        $readmemh({mem_dir, "xfmr_s2_b.mem"},        s2_b);
        $readmemh({mem_dir, "xfmr_s2_bias.mem"},     s2_bias);
        $readmemh({mem_dir, "xfmr_s2_qcfg.mem"},     s2_qcfg);
        $readmemh({mem_dir, "xfmr_s2_psum.mem"},     s2_psum);
        $readmemh({mem_dir, "xfmr_s2_out_gelu.mem"}, s2_gold_gelu);

        $readmemh({mem_dir, "xfmr_s3_x.mem"},        s3_x);
        $readmemh({mem_dir, "xfmr_s3_wq.mem"},       s3_wq);
        $readmemh({mem_dir, "xfmr_s3_bq.mem"},       s3_bq);
        $readmemh({mem_dir, "xfmr_s3_qqcfg.mem"},    s3_qqcfg);
        $readmemh({mem_dir, "xfmr_s3_q_gold.mem"},   s3_q_gold);
        $readmemh({mem_dir, "xfmr_s3_kt.mem"},       s3_kt);
        $readmemh({mem_dir, "xfmr_s3_bs.mem"},       s3_bs);
        $readmemh({mem_dir, "xfmr_s3_sqcfg.mem"},    s3_sqcfg);
        $readmemh({mem_dir, "xfmr_s3_p_gold.mem"},   s3_p_gold);
        $readmemh({mem_dir, "xfmr_s3_v.mem"},        s3_v);
        $readmemh({mem_dir, "xfmr_s3_bv.mem"},       s3_bv);
        $readmemh({mem_dir, "xfmr_s3_vqcfg.mem"},    s3_vqcfg);
        $readmemh({mem_dir, "xfmr_s3_a_gold.mem"},   s3_a_gold);
        $readmemh({mem_dir, "xfmr_s3_w1.mem"},       s3_w1);
        $readmemh({mem_dir, "xfmr_s3_b1.mem"},       s3_b1);
        $readmemh({mem_dir, "xfmr_s3_f1qcfg.mem"},   s3_f1qcfg);
        $readmemh({mem_dir, "xfmr_s3_f1_gold.mem"},  s3_f1_gold);
        $readmemh({mem_dir, "xfmr_s3_w2.mem"},       s3_w2);
        $readmemh({mem_dir, "xfmr_s3_b2.mem"},       s3_b2);
        $readmemh({mem_dir, "xfmr_s3_f2qcfg.mem"},   s3_f2qcfg);
        $readmemh({mem_dir, "xfmr_s3_f2_gold.mem"},  s3_f2_gold);

        // Initialize Bus & Reset
        rst_n          = 1'b0;
        s_axil_awaddr  = 10'd0;
        s_axil_awprot  = 3'd0;
        s_axil_awvalid = 1'b0;
        s_axil_wdata   = 32'd0;
        s_axil_wstrb   = 4'd0;
        s_axil_wvalid  = 1'b0;
        s_axil_bready  = 1'b0;
        s_axil_araddr  = 10'd0;
        s_axil_arprot  = 3'd0;
        s_axil_arvalid = 1'b0;
        s_axil_rready  = 1'b0;
        tb_peek_en     = 1'b0;
        tb_peek_addr   = 8'd0;
        tb_peek_bank   = 3'd0;

        for (int i = 0; i < 256; i++) stg_lut[i] = lut_gelu_mem[i];
        write_lut_to_ram(RAM_LUT_GELU);
        for (int i = 0; i < 256; i++) stg_lut[i] = lut_exp_mem[i];
        write_lut_to_ram(RAM_LUT_EXP);

        repeat (8) @(negedge clk);
        rst_n = 1'b1;
        repeat (8) @(negedge clk);

        // =====================================================================
        // SUITE 1: Multi-Tile GEMM (M=64, K=128, N=128; 2x2 Tiles + A Reuse)
        // =====================================================================
        $display("\n--- [SUITE 1] Multi-Tile Sub-Paged GEMM (64x128x128) + Per-Channel Requant + GELU ---");
        begin
            int s1_psum_err, s1_lin_err, s1_gelu_err;
            int w_tile0_addr, w_tile1_addr;
            real in_comp_eff, e2e_eff, avg_bw;

            s1_psum_err = 0;
            s1_lin_err  = 0;
            s1_gelu_err = 0;

            for (int i = 0; i < 64*128;  i++) stg_a[i]    = s1_a[i];
            for (int i = 0; i < 128*128; i++) stg_b[i]    = s1_b[i];
            for (int i = 0; i < 128;     i++) stg_bias[i] = s1_bias[i];
            for (int i = 0; i < 128;     i++) stg_qcfg[i] = s1_qcfg[i];

            write_mat_a_to_ram(RAM_ACT_BASE, 64, 128);
            w_tile0_addr = RAM_WEIGHT_BASE;
            w_tile1_addr = write_weight_tile_to_ram(w_tile0_addr, 128, 128, 0, 128,  0, 8);
            w_next_addr  = write_weight_tile_to_ram(w_tile1_addr, 128, 128, 0, 128, 64, 8);
            write_bias_to_ram(RAM_BIAS_BASE,  128);
            write_qcfg_to_ram(RAM_QUANT_BASE, 128);

            axil_write(REG_DIM_MN,    {16'd128, 16'd64});
            axil_write(REG_ACT_BASE,  RAM_ACT_BASE);
            axil_write(REG_BIAS_BASE, RAM_BIAS_BASE);
            axil_write(REG_QUANT_BASE,RAM_QUANT_BASE);
            axil_write(REG_LUT_BASE,  RAM_LUT_GELU);

            // Profile clean auto-drained GELU run across all 4 tiles (reusing A on tn=1!)
            prof_total_cycles   = 0;
            prof_compute_cycles = 0;
            prof_axi_rd_beats   = 0;
            prof_axi_wr_beats   = 0;
            axil_write(REG_OUT_BASE, RAM_OUT_GELU);
            prof_active = 1'b1;

            for (int tm = 0; tm < 2; tm++) begin
                for (int tn = 0; tn < 2; tn++) begin
                    axil_write(REG_WEIGHT_BASE, (tn == 0) ? w_tile0_addr : w_tile1_addr);
                    axil_write(REG_DIM_KTILE,   {8'(tn), 8'(tm), 8'd0, 8'd128});
                    // On tn==1, set skip_act_load=1 to reuse pinned 32x128 A tile in Activation SRAM
                    axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b0, (tn == 1), 1'b1, 1'b0, 3'd7, 4'd15));
                    wait_for_done();
                end
            end
            prof_active = 1'b0;

            in_comp_eff = (real'(64 * 128 * 128 / 64) / real'(prof_compute_cycles)) * 100.0;
            e2e_eff     = (real'(64 * 128 * 128 / 64) / real'(prof_total_cycles))   * 100.0;
            avg_bw      = real'((prof_axi_rd_beats + prof_axi_wr_beats) * 4) / real'(prof_total_cycles);

            $display("  [PROFILE 64x128x128 GELU] Ideal: %0d cyc | Compute: %0d cyc (%5.2f%%) | E2E: %0d cyc (%5.2f%%) | Avg AXI BW: %4.2f B/cyc",
                     (64 * 128 * 128) / 64, prof_compute_cycles, in_comp_eff, prof_total_cycles, e2e_eff, avg_bw);

            // Also verify raw 32-bit PSUM + Linear Drain across all 4 tiles
            axil_write(REG_OUT_BASE, RAM_OUT_LIN);
            for (int tm = 0; tm < 2; tm++) begin
                for (int tn = 0; tn < 2; tn++) begin
                    axil_write(REG_WEIGHT_BASE, (tn == 0) ? w_tile0_addr : w_tile1_addr);
                    axil_write(REG_DIM_KTILE,   {8'(tn), 8'(tm), 8'd0, 8'd128});
                    axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b0, 1'b0, (tn == 1), 1'b0, 1'b0, 3'd7, 4'd15));
                    wait_for_done();

                    tb_peek_en = 1'b1;
                    for (int nb = 0; nb < 8; nb++) begin
                        for (int r_loc = 0; r_loc < 32; r_loc++) begin
                            for (int c_loc = 0; c_loc < 8; c_loc++) begin
                                int rg, cg;
                                logic signed [31:0] exp_p, got_p;
                                rg = tm * 32 + r_loc;
                                cg = tn * 64 + nb * 8 + c_loc;
                                exp_p = s1_psum[rg * 128 + cg];
                                tb_peek_addr = {3'(nb), 5'(r_loc)};
                                tb_peek_bank = 3'(c_loc);
                                repeat (3) @(posedge clk);
                                @(negedge clk);
                                got_p = fab_psum_A_rdata;
                                if (got_p !== exp_p) begin
                                    if (s1_psum_err < 5)
                                        $display("     [ERR S1 PSUM] R=%0d C=%0d | Exp=%0d Got=%0d", rg, cg, exp_p, got_p);
                                    s1_psum_err++;
                                end
                            end
                        end
                    end
                    tb_peek_en = 1'b0;

                    // Trigger Linear Drain (start_drain=1, lut_en=0)
                    axil_write(REG_CTRL, make_ctrl(1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 3'd7, 4'd15));
                    wait_for_done();
                end
            end

            for (int r = 0; r < 64; r++) begin
                for (int c = 0; c < 128; c++) begin
                    logic signed [7:0] got_l, exp_l, got_g, exp_g;
                    got_l = read_ram_mat_byte(RAM_OUT_LIN,  64, r, c);
                    exp_l = s1_gold_lin[r * 128 + c];
                    got_g = read_ram_mat_byte(RAM_OUT_GELU, 64, r, c);
                    exp_g = s1_gold_gelu[r * 128 + c];
                    if (got_l !== exp_l) begin
                        if (s1_lin_err < 5)
                            $display("     [ERR S1 LIN] R=%0d C=%0d | Exp=%0d Got=%0d", r, c, exp_l, got_l);
                        s1_lin_err++;
                    end
                    if (got_g !== exp_g) begin
                        if (s1_gelu_err < 5)
                            $display("     [ERR S1 GELU] R=%0d C=%0d | Exp=%0d Got=%0d", r, c, exp_g, got_g);
                        s1_gelu_err++;
                    end
                end
            end

            if (s1_psum_err == 0 && s1_lin_err == 0 && s1_gelu_err == 0)
                $display("  -> [PASS] Suite 1 (PSUM 8192/8192, Linear 8192/8192, GELU 8192/8192): 100%% bit-exact!");
            else begin
                $display("  -> [FAIL] Suite 1 Errors: PSUM=%0d LIN=%0d GELU=%0d", s1_psum_err, s1_lin_err, s1_gelu_err);
                total_errors += s1_psum_err + s1_lin_err + s1_gelu_err;
            end
        end

        // =====================================================================
        // SUITE 2: Multi-K-Chunk Accumulation (32x200x64: 128 + 72 Odd Passes)
        // =====================================================================
        $display("\n--- [SUITE 2] Multi-K-Chunk Scaling (32x200x64: Chunk0=128 + Chunk1=72 [ACC_CONT=1]) ---");
        begin
            int s2_psum_err, s2_gelu_err;
            int w_c0_addr, w_c1_addr;
            s2_psum_err = 0;
            s2_gelu_err = 0;

            for (int i = 0; i < 32*200; i++) stg_a[i]    = s2_a[i];
            for (int i = 0; i < 200*64; i++) stg_b[i]    = s2_b[i];
            for (int i = 0; i < 64;     i++) stg_bias[i] = s2_bias[i];
            for (int i = 0; i < 64;     i++) stg_qcfg[i] = s2_qcfg[i];

            write_mat_a_to_ram(RAM_ACT_BASE, 32, 200);
            w_c0_addr   = RAM_WEIGHT_BASE;
            w_c1_addr   = write_weight_tile_to_ram(w_c0_addr, 200, 64,   0, 128, 0, 8);
            w_next_addr = write_weight_tile_to_ram(w_c1_addr, 200, 64, 128,  72, 0, 8);
            write_bias_to_ram(RAM_BIAS_BASE,  64);
            write_qcfg_to_ram(RAM_QUANT_BASE, 64);

            axil_write(REG_DIM_MN,     {16'd64, 16'd32});
            axil_write(REG_ACT_BASE,   RAM_ACT_BASE);
            axil_write(REG_OUT_BASE,   RAM_OUT_GELU);
            axil_write(REG_BIAS_BASE,  RAM_BIAS_BASE);
            axil_write(REG_QUANT_BASE, RAM_QUANT_BASE);
            axil_write(REG_LUT_BASE,   RAM_LUT_GELU);

            // Chunk 0 (k=0..127, 16 passes): auto_drain=0, acc_cont=0
            axil_write(REG_WEIGHT_BASE, w_c0_addr);
            axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd0, 8'd128});
            axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 1'b0, 3'd7, 4'd15));
            wait_for_done();

            // Chunk 1 (k=128..199, 9 passes -> odd! k_chunk_idx=1, acc_cont=1, auto_drain=1, lut_en=1)
            axil_write(REG_WEIGHT_BASE, w_c1_addr);
            axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd1, 8'd72});
            axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b1, 1'b0, 1'b1, 1'b0, 3'd7, 4'd8));
            wait_for_done();

            tb_peek_en = 1'b1;
            for (int nb = 0; nb < 8; nb++) begin
                for (int r = 0; r < 32; r++) begin
                    for (int c = 0; c < 8; c++) begin
                        int cg;
                        logic signed [31:0] got_p, exp_p;
                        cg = nb * 8 + c;
                        exp_p = s2_psum[r * 64 + cg];
                        tb_peek_addr = {3'(nb), 5'(r)};
                        tb_peek_bank = 3'(c);
                        repeat (3) @(posedge clk);
                        @(negedge clk);
                        got_p = fab_psum_A_rdata;
                        if (got_p !== exp_p) s2_psum_err++;
                    end
                end
            end
            tb_peek_en = 1'b0;

            for (int r = 0; r < 32; r++) begin
                for (int c = 0; c < 64; c++) begin
                    if (read_ram_mat_byte(RAM_OUT_GELU, 32, r, c) !== s2_gold_gelu[r * 64 + c])
                        s2_gelu_err++;
                end
            end

            if (s2_psum_err == 0 && s2_gelu_err == 0)
                $display("  -> [PASS] Suite 2 (32x200x64 Multi-Chunk PSUM 2048/2048 & GELU 2048/2048): 100%% bit-exact!");
            else begin
                $display("  -> [FAIL] Suite 2 Errors: PSUM=%0d GELU=%0d", s2_psum_err, s2_gelu_err);
                total_errors += s2_psum_err + s2_gelu_err;
            end
        end

        // =====================================================================
        // SUITE 3: 5-Stage Chained Autoregressive Transformer Block (Zero-Copy)
        // =====================================================================
        $display("\n--- [SUITE 3] Zero-Copy 5-Stage Autoregressive Transformer Block (T=32, d=64, ffn=128) ---");
        begin
            int w_q_addr, w_kt_addr, w_v_addr, w_1a_addr, w_1b_addr, w_2_addr;
            int err_q, err_p, err_a, err_f1, err_f2;
            err_q = 0; err_p = 0; err_a = 0; err_f1 = 0; err_f2 = 0;

            // Load ONLY initial token embeddings X and static model parameters into RAM
            for (int i = 0; i < 32*64; i++) stg_a[i] = s3_x[i];
            write_mat_a_to_ram(RAM_ACT_BASE, 32, 64);

            w_q_addr    = RAM_WEIGHT_BASE;
            for (int i = 0; i < 64*64;  i++) stg_b[i] = s3_wq[i];
            w_kt_addr   = write_weight_tile_to_ram(w_q_addr,   64,  64, 0,  64,  0, 8);
            for (int i = 0; i < 64*32;  i++) stg_b[i] = s3_kt[i];
            w_v_addr    = write_weight_tile_to_ram(w_kt_addr,  64,  32, 0,  64,  0, 4);
            for (int i = 0; i < 32*64;  i++) stg_b[i] = s3_v[i];
            w_1a_addr   = write_weight_tile_to_ram(w_v_addr,   32,  64, 0,  32,  0, 8);
            for (int i = 0; i < 64*128; i++) stg_b[i] = s3_w1[i];
            w_1b_addr   = write_weight_tile_to_ram(w_1a_addr,  64, 128, 0,  64,  0, 8);
            w_2_addr    = write_weight_tile_to_ram(w_1b_addr,  64, 128, 0,  64, 64, 8);
            for (int i = 0; i < 128*64; i++) stg_b[i] = s3_w2[i];
            w_next_addr = write_weight_tile_to_ram(w_2_addr,  128,  64, 0, 128,  0, 8);

            // Stage A: Q = Requant(X @ W_Q + b_Q) -> RAM_BUF_Q [32x64]
            for (int i = 0; i < 64; i++) begin stg_bias[i] = s3_bq[i]; stg_qcfg[i] = s3_qqcfg[i]; end
            write_bias_to_ram(RAM_BIAS_BASE,  64);
            write_qcfg_to_ram(RAM_QUANT_BASE, 64);
            axil_write(REG_DIM_MN,      {16'd64, 16'd32});
            axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd0, 8'd64});
            axil_write(REG_ACT_BASE,    RAM_ACT_BASE);
            axil_write(REG_WEIGHT_BASE, w_q_addr);
            axil_write(REG_OUT_BASE,    RAM_BUF_Q);
            axil_write(REG_BIAS_BASE,   RAM_BIAS_BASE);
            axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE);
            axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 3'd7, 4'd7));
            wait_for_done();

            // Stage B: P = CausalMask(ExpLUT(Q @ K^T + b_S)) -> RAM_BUF_P [32x32] (reads RAM_BUF_Q directly!)
            for (int i = 0; i < 32; i++) begin stg_bias[i] = s3_bs[i]; stg_qcfg[i] = s3_sqcfg[i]; end
            write_bias_to_ram(RAM_BIAS_BASE + 32'h200,  32);
            write_qcfg_to_ram(RAM_QUANT_BASE + 32'h200, 32);
            axil_write(REG_DIM_MN,      {16'd32, 16'd32});
            axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd0, 8'd64});
            axil_write(REG_ACT_BASE,    RAM_BUF_Q);
            axil_write(REG_WEIGHT_BASE, w_kt_addr);
            axil_write(REG_OUT_BASE,    RAM_BUF_P);
            axil_write(REG_BIAS_BASE,   RAM_BIAS_BASE + 32'h200);
            axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE + 32'h200);
            axil_write(REG_LUT_BASE,    RAM_LUT_EXP);
            axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b1, 1'b1, 3'd3, 4'd7));
            wait_for_done();

            // Stage C: Attn = Requant(P @ V + b_V) -> RAM_BUF_ATTN [32x64] (reads RAM_BUF_P directly!)
            for (int i = 0; i < 64; i++) begin stg_bias[i] = s3_bv[i]; stg_qcfg[i] = s3_vqcfg[i]; end
            write_bias_to_ram(RAM_BIAS_BASE + 32'h400,  64);
            write_qcfg_to_ram(RAM_QUANT_BASE + 32'h400, 64);
            axil_write(REG_DIM_MN,      {16'd64, 16'd32});
            axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd0, 8'd32});
            axil_write(REG_ACT_BASE,    RAM_BUF_P);
            axil_write(REG_WEIGHT_BASE, w_v_addr);
            axil_write(REG_OUT_BASE,    RAM_BUF_ATTN);
            axil_write(REG_BIAS_BASE,   RAM_BIAS_BASE + 32'h400);
            axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE + 32'h400);
            axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 3'd7, 4'd3));
            wait_for_done();

            // Stage D: FFN1 = GELU_LUT(Attn @ W_1 + b_1) -> RAM_BUF_FFN1 [32x128] (2 N-tiles, A-reuse on tn=1!)
            for (int i = 0; i < 128; i++) begin stg_bias[i] = s3_b1[i]; stg_qcfg[i] = s3_f1qcfg[i]; end
            write_bias_to_ram(RAM_BIAS_BASE + 32'h600,  128);
            write_qcfg_to_ram(RAM_QUANT_BASE + 32'h600, 128);
            axil_write(REG_DIM_MN,      {16'd128, 16'd32});
            axil_write(REG_ACT_BASE,    RAM_BUF_ATTN);
            axil_write(REG_OUT_BASE,    RAM_BUF_FFN1);
            axil_write(REG_BIAS_BASE,   RAM_BIAS_BASE + 32'h600);
            axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE + 32'h600);
            axil_write(REG_LUT_BASE,    RAM_LUT_GELU);
            for (int tn = 0; tn < 2; tn++) begin
                axil_write(REG_WEIGHT_BASE, (tn == 0) ? w_1a_addr : w_1b_addr);
                axil_write(REG_DIM_KTILE,   {8'(tn), 8'd0, 8'd0, 8'd64});
                axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b0, (tn == 1), 1'b1, 1'b0, 3'd7, 4'd7));
                wait_for_done();
            end

            // Stage E: FFN2 = Requant(FFN1 @ W_2 + b_2) -> RAM_BUF_FFN2 [32x64] (reads RAM_BUF_FFN1 directly!)
            for (int i = 0; i < 64; i++) begin stg_bias[i] = s3_b2[i]; stg_qcfg[i] = s3_f2qcfg[i]; end
            write_bias_to_ram(RAM_BIAS_BASE + 32'hA00,  64);
            write_qcfg_to_ram(RAM_QUANT_BASE + 32'hA00, 64);
            axil_write(REG_DIM_MN,      {16'd64, 16'd32});
            axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd0, 8'd128});
            axil_write(REG_ACT_BASE,    RAM_BUF_FFN1);
            axil_write(REG_WEIGHT_BASE, w_2_addr);
            axil_write(REG_OUT_BASE,    RAM_BUF_FFN2);
            axil_write(REG_BIAS_BASE,   RAM_BIAS_BASE + 32'hA00);
            axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE + 32'hA00);
            axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 3'd7, 4'd15));
            wait_for_done();

            // Verify every intermediate & final tensor in System AXI4 RAM
            for (int r = 0; r < 32; r++) begin
                for (int c = 0; c < 64; c++) begin
                    if (read_ram_mat_byte(RAM_BUF_Q,    32, r, c) !== s3_q_gold[r * 64 + c])  err_q++;
                    if (read_ram_mat_byte(RAM_BUF_ATTN, 32, r, c) !== s3_a_gold[r * 64 + c])  err_a++;
                    if (read_ram_mat_byte(RAM_BUF_FFN2, 32, r, c) !== s3_f2_gold[r * 64 + c]) err_f2++;
                end
                for (int c = 0; c < 32; c++) begin
                    if (read_ram_mat_byte(RAM_BUF_P,    32, r, c) !== s3_p_gold[r * 32 + c])  err_p++;
                end
                for (int c = 0; c < 128; c++) begin
                    if (read_ram_mat_byte(RAM_BUF_FFN1, 32, r, c) !== s3_f1_gold[r * 128 + c]) err_f1++;
                end
            end

            if (err_q == 0 && err_p == 0 && err_a == 0 && err_f1 == 0 && err_f2 == 0)
                $display("  -> [PASS] Suite 3 (Q -> Causal-Exp(QK^T) -> PV -> GELU-FFN1 -> FFN2): 100%% bit-exact!");
            else begin
                $display("  -> [FAIL] Suite 3 Errors: Q=%0d P=%0d Attn=%0d FFN1=%0d FFN2=%0d",
                         err_q, err_p, err_a, err_f1, err_f2);
                total_errors += err_q + err_p + err_a + err_f1 + err_f2;
            end
        end

        // =====================================================================
        // SUITE 4: Arbitrary Non-Multiple Matrix Dimensions (M=19, K=37, N=42)
        // =====================================================================
        $display("\n--- [SUITE 4] Arbitrary Non-Multiple Matrix Dimensions (M=19, K=37, N=42) ---");
        begin
            logic signed [7:0]  arb_a    [0 : 19*37 - 1];
            logic signed [7:0]  arb_b    [0 : 37*42 - 1];
            logic signed [31:0] arb_bias [0 : 41];
            logic [31:0]        arb_qcfg [0 : 41];
            int arb_err;
            arb_err = 0;

            for (int i = 0; i < 19*37; i++) arb_a[i]    = 8'($signed((i * 7 + 3) % 21 - 10));
            for (int i = 0; i < 37*42; i++) arb_b[i]    = 8'($signed((i * 5 + 1) % 19 - 9));
            for (int c = 0; c < 42;    c++) arb_bias[c] = 32'($signed((c * 13) - 250));
            for (int c = 0; c < 42;    c++) arb_qcfg[c] = (32'd16384) | (32'd15 << 16);

            // Poison output RAM region to confirm partial strip 10 lanes (cols 42..43) are zero-masked
            for (int w = 0; w < 12 * 32; w++) begin
                sys_ram_inst.mem[(RAM_OUT_LIN >> 2) + w] = 32'hDEAD_BEEF;
            end

            for (int i = 0; i < 19*37; i++) stg_a[i]    = arb_a[i];
            for (int i = 0; i < 37*42; i++) stg_b[i]    = arb_b[i];
            for (int c = 0; c < 42;    c++) stg_bias[c] = arb_bias[c];
            for (int c = 0; c < 42;    c++) stg_qcfg[c] = arb_qcfg[c];

            write_mat_a_to_ram(RAM_ACT_BASE, 19, 37);
            w_next_addr = write_weight_tile_to_ram(RAM_WEIGHT_BASE, 37, 42, 0, 37, 0, 6);
            write_bias_to_ram(RAM_BIAS_BASE,  42);
            write_qcfg_to_ram(RAM_QUANT_BASE, 42);

            axil_write(REG_DIM_MN,      {16'd42, 16'd19});
            axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd0, 8'd37});
            axil_write(REG_ACT_BASE,    RAM_ACT_BASE);
            axil_write(REG_WEIGHT_BASE, RAM_WEIGHT_BASE);
            axil_write(REG_OUT_BASE,    RAM_OUT_LIN);
            axil_write(REG_BIAS_BASE,   RAM_BIAS_BASE);
            axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE);
            // 6 n_blks (n_blks_m1=5), 5 k_passes (k_passes_m1=4), auto_drain=1
            axil_write(REG_CTRL, make_ctrl(1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 3'd5, 4'd4));
            wait_for_done();

            for (int r = 0; r < 19; r++) begin
                for (int c = 0; c < 44; c++) begin
                    logic signed [7:0] got_v, exp_v;
                    got_v = read_ram_mat_byte(RAM_OUT_LIN, 19, r, c);
                    if (c < 42) begin
                        longint acc, prod, rnd, sh_v;
                        acc = arb_bias[c];
                        for (int k = 0; k < 37; k++) begin
                            acc += longint'(arb_a[r * 37 + k]) * longint'(arb_b[k * 42 + c]);
                        end
                        prod = acc * 16384;
                        rnd  = (1 << 14) - ((prod < 0) ? 1 : 0);
                        sh_v = (prod + rnd) >>> 15;
                        if (sh_v > 127)       exp_v = 8'sd127;
                        else if (sh_v < -128) exp_v = -8'sd128;
                        else                  exp_v = 8'(sh_v);
                    end else begin
                        exp_v = 8'sd0;
                    end
                    if (got_v !== exp_v) begin
                        if (arb_err < 5)
                            $display("     [ERR S4 ARB] R=%0d C=%0d | Exp=%0d Got=%0d", r, c, exp_v, got_v);
                        arb_err++;
                    end
                end
            end

            if (arb_err == 0)
                $display("  -> [PASS] Suite 4 (19x37x42 Arbitrary-Dim + Partial-Strip Zero-Masking): 100%% bit-exact!");
            else begin
                $display("  -> [FAIL] Suite 4 Errors: %0d", arb_err);
                total_errors += arb_err;
            end
        end

        // =====================================================================
        // SUITE 5: Single-Token Decode (1x384x256) & Half-Tile Batch (11x256x64)
        // =====================================================================
        $display("\n--- [SUITE 5] Fast Half-Tile (S=16) Single-Token Decode (1x384x256) & Small-Batch (11x256x64) ---");
        begin
            logic signed [7:0] dec_a    [0 : 383];
            logic signed [7:0] dec_b    [0 : 384*256 - 1];
            logic [31:0]       dec_qcfg [0 : 255];
            logic signed [7:0] sb_a     [0 : 11*256 - 1];
            logic signed [7:0] sb_b     [0 : 256*64 - 1];
            int dec_w_addr [0 : 3];
            int dec_err, sb_err;
            longint dec_tot_cyc, dec_comp_cyc, dec_rd_beats, dec_wr_beats;
            longint sb_tot_cyc,  sb_comp_cyc,  sb_rd_beats,  sb_wr_beats;
            real dec_roofline_pct, dec_bw, sb_e2e_eff, sb_bw;

            dec_err = 0;
            sb_err  = 0;

            for (int i = 0; i < 384;     i++) dec_a[i]    = 8'($signed((i * 9 + 5) % 29 - 14));
            for (int i = 0; i < 384*256; i++) dec_b[i]    = 8'($signed((i * 3 + 7) % 23 - 11));
            for (int c = 0; c < 256;     c++) dec_qcfg[c] = (32'd12288) | (32'd16 << 16);

            // Poison bias & output memory to verify ZERO_BIAS=1 clears PSUM internally without reading RAM_BIAS_BASE
            for (int c = 0; c < 256; c++) sys_ram_inst.mem[(RAM_BIAS_BASE >> 2) + c] = 32'h7FFF_FFFF;
            for (int w = 0; w < 64 * 32; w++) sys_ram_inst.mem[(RAM_OUT_LIN >> 2) + w] = 32'hDEAD_BEEF;

            for (int i = 0; i < 384;     i++) stg_a[i]    = dec_a[i];
            for (int i = 0; i < 384*256; i++) stg_b[i]    = dec_b[i];
            for (int c = 0; c < 256;     c++) stg_qcfg[c] = dec_qcfg[c];

            write_mat_a_to_ram(RAM_ACT_BASE, 1, 384);
            dec_w_addr[0] = RAM_WEIGHT_BASE;
            for (int tn = 0; tn < 4; tn++) begin
                int nxt;
                nxt = write_weight_tile_to_ram(dec_w_addr[tn], 384, 256, 0, 384, tn * 64, 8);
                if (tn < 3) dec_w_addr[tn + 1] = nxt;
            end
            write_qcfg_to_ram(RAM_QUANT_BASE, 256);

            axil_write(REG_DIM_MN,     {16'd256, 16'd1});
            axil_write(REG_ACT_BASE,   RAM_ACT_BASE);
            axil_write(REG_OUT_BASE,   RAM_OUT_LIN);
            axil_write(REG_BIAS_BASE,  RAM_BIAS_BASE);
            axil_write(REG_QUANT_BASE, RAM_QUANT_BASE);

            prof_total_cycles   = 0;
            prof_compute_cycles = 0;
            prof_axi_rd_beats   = 0;
            prof_axi_wr_beats   = 0;
            prof_active         = 1'b1;

            // Single-call K=384 (k_passes_m1=47, k_valid=384 -> hi=1, lo=128), S=16 half-tile, ZERO_BIAS=1, A-pinned on tn>0!
            for (int tn = 0; tn < 4; tn++) begin
                axil_write(REG_WEIGHT_BASE, dec_w_addr[tn]);
                axil_write(REG_DIM_KTILE,   {8'(tn), 8'd0, 8'd0, 8'd128});
                axil_write(REG_CTRL, make_ctrl_ext(1'b1, 1'b0, 1'b1, 1'b0, (tn > 0), 1'b0, 1'b0, 1'b1, 3'd7, 7'd47, 3'd1));
                wait_for_done();
            end
            prof_active  = 1'b0;

            dec_tot_cyc  = prof_total_cycles;
            dec_comp_cyc = prof_compute_cycles;
            dec_rd_beats = prof_axi_rd_beats;
            dec_wr_beats = prof_axi_wr_beats;

            for (int c = 0; c < 256; c++) begin
                logic signed [7:0] got_v, exp_v;
                longint acc, prod, rnd, sh_v;
                got_v = read_ram_mat_byte(RAM_OUT_LIN, 1, 0, c);
                acc   = 0;
                for (int k = 0; k < 384; k++) begin
                    acc += longint'(dec_a[k]) * longint'(dec_b[k * 256 + c]);
                end
                prod = acc * 12288;
                rnd  = (1 << 15) - ((prod < 0) ? 1 : 0);
                sh_v = (prod + rnd) >>> 16;
                if (sh_v > 127)       exp_v = 8'sd127;
                else if (sh_v < -128) exp_v = -8'sd128;
                else                  exp_v = 8'(sh_v);
                if (got_v !== exp_v) begin
                    if (dec_err < 5)
                        $display("     [ERR S5 DEC] C=%0d | Exp=%0d Got=%0d", c, exp_v, got_v);
                    dec_err++;
                end
            end

            // Sub-test 5B: M=11, K=256, N=64 (Tests act_m_mode=2 [9..16 rows, K<=256] + half_m_mode=1)
            for (int i = 0; i < 11*256; i++) sb_a[i] = 8'($signed((i * 11 + 2) % 25 - 12));
            for (int i = 0; i < 256*64; i++) sb_b[i] = 8'($signed((i * 7 + 4) % 19 - 9));
            for (int i = 0; i < 11*256; i++) stg_a[i] = sb_a[i];
            for (int i = 0; i < 256*64; i++) stg_b[i] = sb_b[i];

            write_mat_a_to_ram(RAM_ACT_BASE, 11, 256);
            w_next_addr = write_weight_tile_to_ram(RAM_WEIGHT_BASE, 256, 64, 0, 256, 0, 8);

            axil_write(REG_DIM_MN,      {16'd64, 16'd11});
            axil_write(REG_ACT_BASE,    RAM_ACT_BASE);
            axil_write(REG_WEIGHT_BASE, RAM_WEIGHT_BASE);
            axil_write(REG_OUT_BASE,    RAM_OUT_LIN);
            axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE);

            prof_total_cycles   = 0;
            prof_compute_cycles = 0;
            prof_axi_rd_beats   = 0;
            prof_axi_wr_beats   = 0;
            prof_active         = 1'b1;

            // K=256 (k_passes_m1=31, k_valid=256 -> hi=1, lo=0), ZERO_BIAS=1
            axil_write(REG_DIM_KTILE, {8'd0, 8'd0, 8'd0, 8'd0});
            axil_write(REG_CTRL, make_ctrl_ext(1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 3'd7, 7'd31, 3'd1));
            wait_for_done();
            prof_active = 1'b0;

            sb_tot_cyc  = prof_total_cycles;
            sb_comp_cyc = prof_compute_cycles;
            sb_rd_beats = prof_axi_rd_beats;
            sb_wr_beats = prof_axi_wr_beats;

            for (int r = 0; r < 11; r++) begin
                for (int c = 0; c < 64; c++) begin
                    logic signed [7:0] got_v, exp_v;
                    longint acc, prod, rnd, sh_v;
                    got_v = read_ram_mat_byte(RAM_OUT_LIN, 11, r, c);
                    acc   = 0;
                    for (int k = 0; k < 256; k++) begin
                        acc += longint'(sb_a[r * 256 + k]) * longint'(sb_b[k * 64 + c]);
                    end
                    prod = acc * 12288;
                    rnd  = (1 << 15) - ((prod < 0) ? 1 : 0);
                    sh_v = (prod + rnd) >>> 16;
                    if (sh_v > 127)       exp_v = 8'sd127;
                    else if (sh_v < -128) exp_v = -8'sd128;
                    else                  exp_v = 8'(sh_v);
                    if (got_v !== exp_v) sb_err++;
                end
            end

            dec_roofline_pct = (real'(384 * 256 / 4) / real'(dec_tot_cyc)) * 100.0;
            dec_bw           = real'((dec_rd_beats + dec_wr_beats) * 4) / real'(dec_tot_cyc);
            sb_e2e_eff       = (real'(11 * 256 * 64 / 64) / real'(sb_tot_cyc)) * 100.0;
            sb_bw            = real'((sb_rd_beats + sb_wr_beats) * 4) / real'(sb_tot_cyc);

            $display("  [PROFILE 1x384x256 DECODE] Weight Roofline Min: %0d cyc | E2E: %0d cyc (%5.2f%% of AXI Roofline) | Avg AXI BW: %4.2f B/cyc",
                     (384 * 256) / 4, dec_tot_cyc, dec_roofline_pct, dec_bw);
            $display("  [PROFILE 11x256x64 S=16  ] Ideal MAC Cyc: %0d | Compute: %0d cyc | E2E: %0d cyc (%5.2f%% MAC Util) | Avg AXI BW: %4.2f B/cyc",
                     (11 * 256 * 64) / 64, sb_comp_cyc, sb_tot_cyc, sb_e2e_eff, sb_bw);

            // Sub-test 5C: Autonomous Tile-N (auto_tn_en=1) + Contiguous M=1 (compact_m1_en=1) on 1x384x213
            begin
                int auto_err;
                longint auto_tot_cyc;
                int w_cur;
                auto_err = 0;

                // Write contiguous [1, 384] input (96 words) at RAM_ACT_BASE
                for (int s = 0; s < 96; s++) begin
                    sys_ram_inst.mem[(RAM_ACT_BASE >> 2) + s] = {
                        dec_a[s*4 + 3], dec_a[s*4 + 2], dec_a[s*4 + 1], dec_a[s*4 + 0]
                    };
                end
                // Pack 1x384x256 weights for N=213 (tiles 0..2 have 8 blks, tile 3 has rem_n=21 -> 3 blks!)
                for (int i = 0; i < 384*256; i++) stg_b[i] = dec_b[i];
                for (int c = 0; c < 256;     c++) stg_qcfg[c] = dec_qcfg[c];
                w_cur = RAM_WEIGHT_BASE;
                for (int tn = 0; tn < 4; tn++) begin
                    int n_blks_tn;
                    n_blks_tn = (tn < 3) ? 8 : 3;
                    w_cur = write_weight_tile_to_ram(w_cur, 384, 256, 0, 384, tn * 64, n_blks_tn);
                end
                write_qcfg_to_ram(RAM_QUANT_BASE, 256);
                for (int w = 0; w < 128; w++) sys_ram_inst.mem[(RAM_OUT_GELU >> 2) + w] = 32'hDEAD_BEEF;

                axil_write(REG_DIM_MN,      {16'd213, 16'd1});
                axil_write(REG_ACT_BASE,    RAM_ACT_BASE);
                axil_write(REG_WEIGHT_BASE, RAM_WEIGHT_BASE);
                axil_write(REG_OUT_BASE,    RAM_OUT_GELU);
                axil_write(REG_QUANT_BASE,  RAM_QUANT_BASE);
                axil_write(REG_DIM_KTILE,   {8'd0, 8'd0, 8'd0, 8'd128});

                prof_total_cycles = 0;
                prof_active       = 1'b1;
                // Single trigger: bit[23]=compact_m1_en, bit[11]=auto_tn_en!
                axil_write(REG_CTRL, make_ctrl_ext(1'b1, 1'b0, 1'b1, 1'b0, 1'b0, 1'b0, 1'b0, 1'b1, 3'd7, 7'd47, 3'd1)
                                     | (32'd1 << 11) | (32'd1 << 23));
                wait_for_done();
                prof_active  = 1'b0;
                auto_tot_cyc = prof_total_cycles;

                for (int c = 0; c < 213; c++) begin
                    logic [31:0] out_w;
                    logic signed [7:0] got_v, exp_v;
                    longint acc, prod, rnd, sh_v;
                    out_w = sys_ram_inst.mem[(RAM_OUT_GELU >> 2) + (c >> 2)];
                    got_v = $signed(out_w[(c & 3)*8 +: 8]);
                    acc   = 0;
                    for (int k = 0; k < 384; k++) begin
                        acc += longint'(dec_a[k]) * longint'(dec_b[k * 256 + c]);
                    end
                    prod = acc * 12288;
                    rnd  = (1 << 15) - ((prod < 0) ? 1 : 0);
                    sh_v = (prod + rnd) >>> 16;
                    if (sh_v > 127)       exp_v = 8'sd127;
                    else if (sh_v < -128) exp_v = -8'sd128;
                    else                  exp_v = 8'(sh_v);
                    if (got_v !== exp_v) begin
                        if (auto_err < 5)
                            $display("     [ERR S5C AUTO] C=%0d | Exp=%0d Got=%0d", c, exp_v, got_v);
                        auto_err++;
                    end
                end
                $display("  [PROFILE 1x384x213 AUTO_TN+COMPACT_M1] 1-Trigger E2E: %0d cyc | Errors: %0d/213",
                         auto_tot_cyc, auto_err);
                dec_err += auto_err;
            end

            if (dec_err == 0 && sb_err == 0)
                $display("  -> [PASS] Suite 5 (1x384x256 Decode 256/256 & 11x256x64 Half-Tile 704/704): 100%% bit-exact!");
            else begin
                $display("  -> [FAIL] Suite 5 Errors: DEC=%0d SB=%0d", dec_err, sb_err);
                total_errors += dec_err + sb_err;
            end
        end

        $display("\n=========================================================================================");
        if (total_errors == 0) begin
            $display(" >>> ALL TRANSFORMER & SUB-PAGED GEMM SUITES PASSED (100%% BIT-EXACT OVER AXI) <<< ");
            $display("=========================================================================================\n");
        end else begin
            $fatal(1, "Transformer Verification FAILED with %0d total errors!", total_errors);
        end

        $finish;
    end

endmodule
