// =============================================================================
// File: TEST/SoftLogic/transformer/system/tb_npu_xfmr_gpt_chat.sv
// Module: tb_npu_xfmr_gpt_chat
// Project: CrocoScale SoC -- Pretrained 15.7M LLM Chatbot System Verification
//
// Description:
//   End-to-end unpruned 8-layer pretrained Llama chatbot inference testbench
//   (Veyra2-Mango-15M-Instruct, Apache-2.0, 15,735,168 parameters) running on
//   the full efpga_subsystem_top (with eFPGA_top_xfmr_harness / npu_xfmr_sequencer)
//   over the shared SoC AXI4 interconnect within the 24 MB System AXI4 RAM
//   envelope (< 0x0180_0000).
//
//   Hardware & Driver Acceleration Features Exercised:
//     - Adaptive S=16 half-tile stepping & K<=1024 single-call SRAM packing
//     - Cross-tile & cross-projection Activation SRAM pinning (SKIP_ACT_LOAD)
//     - Zero-AXI-beat internal PSUM bias clearing (ZERO_BIAS)
//     - Tagged 256-byte SiLU LUT caching & single-burst Quantizer tile prefetch
//     - Direct O(1) incremental KV-cache weight-tile updates during M=1 Decode
//     - Cycle-accurate Prefill & Decode MAC Utilization and AXI4 Roofline report
//
//   Strict AXI-Only Verification Contract:
//     - Zero direct hierarchical accesses to sys_ram_inst.mem or internal NPU
//       buffers. Every byte uploaded, normalized, packed, or verified by the
//       emulated NeoRV32 CPU (Crossbar Slave S0) traverses u_axi_interconnect
//       via AXI4 bursts and AXI4-Lite MMIO CSR transactions.
// =============================================================================

`timescale 1ns / 1ps

module tb_npu_xfmr_gpt_chat;

    parameter bit    FABRIC_SIM    = 1'b0;
    parameter string BITSTREAM_HEX = "SOFT_LOGIC/build/transformer/transformer.hex";

    // Shared SoC Crossbar & System AXI4 RAM Parameters (< 24 MB active footprint)
    localparam int S_COUNT      = 2;
    localparam int M_COUNT      = 3;
    localparam int AXI_ID_WIDTH = 8;
    localparam int M_ID_WIDTH   = AXI_ID_WIDTH;
    parameter  int RAM_ADDR_W   = 25;
    localparam int WEIGHT_SPLIT = 8;

    // Pretrained Veyra2-Mango-15M-Instruct Dimensions
    localparam int NUM_LAYERS   = 8;
    localparam int D_MODEL      = 384;
    localparam int N_HEADS      = 6;
    localparam int N_KV         = 2;
    localparam int HEAD_DIM     = 64;
    localparam int D_QKV        = 640;
    localparam int D_FFN        = 1024;
    localparam int VOCAB_SIZE   = 8192;
    localparam int MAX_SEQ      = 192;

    localparam int TOTAL_WEIGHT_WORDS = 3932160;
    localparam int TOTAL_BIAS_WORDS   = 8192;
    localparam int TOTAL_LUT_WORDS    = 512;
    localparam int TOTAL_QUANT_WORDS  = 49152;
    localparam int TOTAL_EMBED_WORDS  = 1572864;
    localparam int TOTAL_CPU_WORDS    = 39296;
    localparam int TOTAL_VOCAB_WORDS  = 65536;

    // SoC Crossbar Region Map
    localparam logic [31:0] RAM_BASE_ADDR  = 32'h0000_0000;
    localparam logic [31:0] MGR_BASE_ADDR  = 32'h1000_0000;
    localparam logic [31:0] CTRL_BASE_ADDR = 32'h2000_0000;

    localparam logic [M_COUNT*32-1:0] CROSSBAR_BASE_ADDRS  = {CTRL_BASE_ADDR, MGR_BASE_ADDR, RAM_BASE_ADDR};
    localparam logic [M_COUNT*32-1:0] CROSSBAR_ADDR_WIDTHS = {32'd16, 32'd16, 32'(RAM_ADDR_W)};

    // Global eFPGA Manager Registers
    localparam logic [31:0] MGR_SLOT0_CTRL   = 32'h0000_1004;

    // Transformer Soft-Logic CSR Offsets (Slot 0 Control @ 0x2000_0000)
    localparam logic [31:0] REG_CTRL         = 32'h0000_0000;
    localparam logic [31:0] REG_DIM_MN       = 32'h0000_0004;
    localparam logic [31:0] REG_DIM_KTILE    = 32'h0000_0008;
    localparam logic [31:0] REG_ACT_BASE     = 32'h0000_000C;
    localparam logic [31:0] REG_WEIGHT_BASE  = 32'h0000_0010;
    localparam logic [31:0] REG_OUT_BASE     = 32'h0000_0014;
    localparam logic [31:0] REG_BIAS_BASE    = 32'h0000_0018;
    localparam logic [31:0] REG_QUANT_BASE   = 32'h0000_001C;
    localparam logic [31:0] REG_LUT_BASE     = 32'h0000_0020;

    // System AXI4 RAM Memory Map (Strictly < 24 MB = 0x0180_0000)
    localparam logic [31:0] ACT_XN_BASE       = 32'h0000_0000;
    localparam logic [31:0] ACT_QKV_BASE      = 32'h0001_0000;
    localparam logic [31:0] ACT_QH_BASE       = 32'h0002_8000;
    localparam logic [31:0] ACT_SCORE_BASE    = 32'h0002_C000;
    localparam logic [31:0] ACT_PROB_BASE     = 32'h0003_4000;
    localparam logic [31:0] ACT_CTXH_BASE     = 32'h0003_C000;
    localparam logic [31:0] ACT_CTX_BASE      = 32'h0004_0000;
    localparam logic [31:0] ACT_O_BASE        = 32'h0005_0000;
    localparam logic [31:0] ACT_GATE_BASE     = 32'h0006_0000;
    localparam logic [31:0] ACT_UP_BASE       = 32'h0008_0000;
    localparam logic [31:0] ACT_GU_BASE       = 32'h000A_0000;
    localparam logic [31:0] ACT_DOWN_BASE     = 32'h000C_0000;
    localparam logic [31:0] ACT_LOGITS_BASE   = 32'h000D_0000;

    // Persistent Pre-Packed Per-(Layer, KV_Head) NPU Weight Caches (16 slots x 12 KB = 192 KB each)
    localparam logic [31:0] DYN_KT_CACHE_BASE = 32'h0016_0000;
    localparam logic [31:0] DYN_V_CACHE_BASE  = 32'h0019_0000;
    localparam logic [31:0] KV_SLOT_STRIDE    = 32'h0000_3000;

    localparam logic [31:0] BIAS_BASE_ADDR    = 32'h0022_0000;
    localparam logic [31:0] LUT_BASE_ADDR     = 32'h0022_8000;
    localparam logic [31:0] QUANT_BASE_ADDR   = 32'h0023_0000;
    localparam logic [31:0] WEIGHT_BASE_ADDR  = 32'h0026_0000;
    localparam logic [31:0] EMBED_BASE_ADDR   = 32'h0116_0000;
    localparam logic [31:0] CPU_PARAM_BASE    = 32'h0176_0000;
    localparam logic [31:0] RESIDUAL_BASE     = 32'h0179_0000;

    // Per-Layer Byte Strides & Intra-Layer Offsets
    localparam logic [31:0] LAYER_W_STRIDE    = 32'h0018_0000;
    localparam logic [31:0] W_QKV_OFF         = 32'h0000_0000;
    localparam logic [31:0] W_O_OFF           = 32'h0003_C000;
    localparam logic [31:0] W_GATE_OFF        = 32'h0006_0000;
    localparam logic [31:0] W_UP_OFF          = 32'h000C_0000;
    localparam logic [31:0] W_DOWN_OFF        = 32'h0012_0000;
    localparam logic [31:0] LM_HEAD_W_BASE    = WEIGHT_BASE_ADDR + 32'h00C0_0000;

    localparam logic [31:0] LAYER_Q_STRIDE    = 32'h0000_5000;
    localparam logic [31:0] Q_QKV_OFF         = 32'h0000_0000;
    localparam logic [31:0] Q_SC_OFF_BASE     = 32'h0000_0A00;
    localparam logic [31:0] Q_PV_OFF_BASE     = 32'h0000_1C00;
    localparam logic [31:0] Q_O_OFF           = 32'h0000_2200;
    localparam logic [31:0] Q_GATE_OFF        = 32'h0000_2800;
    localparam logic [31:0] Q_UP_OFF          = 32'h0000_3800;
    localparam logic [31:0] Q_DOWN_OFF        = 32'h0000_4800;
    localparam logic [31:0] LM_HEAD_Q_BASE    = QUANT_BASE_ADDR + 32'h0002_8000;

    localparam logic [31:0] LAYER_CPU_STRIDE  = 32'h0000_2800;
    localparam logic [31:0] CPU_LN1_OFF       = 32'h0000_0000;
    localparam logic [31:0] CPU_LN2_OFF       = 32'h0000_0600;
    localparam logic [31:0] CPU_OSCALE_OFF    = 32'h0000_0C00;
    localparam logic [31:0] CPU_DSCALE_OFF    = 32'h0000_1200;
    localparam logic [31:0] CPU_GUCFG_OFF     = 32'h0000_1800;
    localparam logic [31:0] CPU_LNF_BASE      = CPU_PARAM_BASE + 32'h0001_4000;
    localparam logic [31:0] CPU_ROPE_BASE     = CPU_LNF_BASE   + 32'h0000_0600;
    localparam logic [31:0] CPU_EXP_BASE      = CPU_ROPE_BASE  + 32'h0000_6000;

    logic clk;
    logic rst_n;
    wire  rst = ~rst_n;

    initial clk = 1'b0;
    always #5 clk = ~clk;

    // Passive Top-Level AXI & Cycle Telemetry Counters
    longint unsigned total_cycles;
    longint unsigned npu_busy_cycles;
    longint unsigned npu_axi_rd_beats;
    longint unsigned npu_axi_wr_beats;
    longint unsigned cpu_axi_rd_beats;
    longint unsigned cpu_axi_wr_beats;
    logic            telemetry_en;
    logic            telemetry_clr;

    // Exact Workload Accounting Counters (Accumulated per GEMM Dispatch)
    longint unsigned stat_useful_macs;
    longint unsigned stat_array_cycles;
    longint unsigned stat_weight_bytes;
    longint unsigned stat_npu_calls;

    // Crossbar Slave Signals (S0: Emulated NeoRV32 CPU, S1: eFPGA DMA Master)
    wire  [S_COUNT*AXI_ID_WIDTH-1:0] s_axi_awid;
    wire  [S_COUNT*32-1:0]           s_axi_awaddr;
    wire  [S_COUNT*8-1:0]            s_axi_awlen;
    wire  [S_COUNT*3-1:0]            s_axi_awsize;
    wire  [S_COUNT*2-1:0]            s_axi_awburst;
    wire  [S_COUNT-1:0]              s_axi_awlock;
    wire  [S_COUNT*4-1:0]            s_axi_awcache;
    wire  [S_COUNT*3-1:0]            s_axi_awprot;
    wire  [S_COUNT-1:0]              s_axi_awvalid;
    wire  [S_COUNT-1:0]              s_axi_awready;
    wire  [S_COUNT*32-1:0]           s_axi_wdata;
    wire  [S_COUNT*4-1:0]            s_axi_wstrb;
    wire  [S_COUNT-1:0]              s_axi_wlast;
    wire  [S_COUNT-1:0]              s_axi_wvalid;
    wire  [S_COUNT-1:0]              s_axi_wready;
    wire  [S_COUNT*AXI_ID_WIDTH-1:0] s_axi_bid;
    wire  [S_COUNT*2-1:0]            s_axi_bresp;
    wire  [S_COUNT-1:0]              s_axi_bvalid;
    wire  [S_COUNT-1:0]              s_axi_bready;
    wire  [S_COUNT*AXI_ID_WIDTH-1:0] s_axi_arid;
    wire  [S_COUNT*32-1:0]           s_axi_araddr;
    wire  [S_COUNT*8-1:0]            s_axi_arlen;
    wire  [S_COUNT*3-1:0]            s_axi_arsize;
    wire  [S_COUNT*2-1:0]            s_axi_arburst;
    wire  [S_COUNT-1:0]              s_axi_arlock;
    wire  [S_COUNT*4-1:0]            s_axi_arcache;
    wire  [S_COUNT*3-1:0]            s_axi_arprot;
    wire  [S_COUNT-1:0]              s_axi_arvalid;
    wire  [S_COUNT-1:0]              s_axi_arready;
    wire  [S_COUNT*AXI_ID_WIDTH-1:0] s_axi_rid;
    wire  [S_COUNT*32-1:0]           s_axi_rdata;
    wire  [S_COUNT*2-1:0]            s_axi_rresp;
    wire  [S_COUNT-1:0]              s_axi_rlast;
    wire  [S_COUNT-1:0]              s_axi_rvalid;
    wire  [S_COUNT-1:0]              s_axi_rready;

    // Crossbar Master Signals (M0: System RAM, M1: Manager, M2: Slot 0 Control)
    wire [M_COUNT*M_ID_WIDTH-1:0]    m_axi_awid;
    wire [M_COUNT*32-1:0]            m_axi_awaddr;
    wire [M_COUNT*8-1:0]             m_axi_awlen;
    wire [M_COUNT*3-1:0]             m_axi_awsize;
    wire [M_COUNT*2-1:0]             m_axi_awburst;
    wire [M_COUNT-1:0]               m_axi_awlock;
    wire [M_COUNT*4-1:0]             m_axi_awcache;
    wire [M_COUNT*3-1:0]             m_axi_awprot;
    wire [M_COUNT*4-1:0]             m_axi_awqos;
    wire [M_COUNT*4-1:0]             m_axi_awregion;
    wire [M_COUNT-1:0]               m_axi_awvalid;
    wire [M_COUNT-1:0]               m_axi_awready;
    wire [M_COUNT*32-1:0]            m_axi_wdata;
    wire [M_COUNT*4-1:0]             m_axi_wstrb;
    wire [M_COUNT-1:0]               m_axi_wlast;
    wire [M_COUNT-1:0]               m_axi_wvalid;
    wire [M_COUNT-1:0]               m_axi_wready;
    wire [M_COUNT*M_ID_WIDTH-1:0]    m_axi_bid;
    wire [M_COUNT*2-1:0]             m_axi_bresp;
    wire [M_COUNT-1:0]               m_axi_bvalid;
    wire [M_COUNT-1:0]               m_axi_bready;
    wire [M_COUNT*M_ID_WIDTH-1:0]    m_axi_arid;
    wire [M_COUNT*32-1:0]            m_axi_araddr;
    wire [M_COUNT*8-1:0]             m_axi_arlen;
    wire [M_COUNT*3-1:0]             m_axi_arsize;
    wire [M_COUNT*2-1:0]             m_axi_arburst;
    wire [M_COUNT-1:0]               m_axi_arlock;
    wire [M_COUNT*4-1:0]             m_axi_arcache;
    wire [M_COUNT*3-1:0]             m_axi_arprot;
    wire [M_COUNT*4-1:0]             m_axi_arqos;
    wire [M_COUNT*4-1:0]             m_axi_arregion;
    wire [M_COUNT-1:0]               m_axi_arvalid;
    wire [M_COUNT-1:0]               m_axi_arready;
    wire [M_COUNT*M_ID_WIDTH-1:0]    m_axi_rid;
    wire [M_COUNT*32-1:0]            m_axi_rdata;
    wire [M_COUNT*2-1:0]             m_axi_rresp;
    wire [M_COUNT-1:0]               m_axi_rlast;
    wire [M_COUNT-1:0]               m_axi_rvalid;
    wire [M_COUNT-1:0]               m_axi_rready;

    // Emulated NeoRV32 CPU Master Signals (Crossbar Slave S0)
    logic [AXI_ID_WIDTH-1:0] tb_axi_awid;
    logic [31:0]             tb_axi_awaddr;
    logic [7:0]              tb_axi_awlen;
    logic [2:0]              tb_axi_awsize;
    logic [1:0]              tb_axi_awburst;
    logic                    tb_axi_awlock;
    logic [3:0]              tb_axi_awcache;
    logic [2:0]              tb_axi_awprot;
    logic                    tb_axi_awvalid;
    wire                     tb_axi_awready = s_axi_awready[0];
    logic [31:0]             tb_axi_wdata;
    logic [3:0]              tb_axi_wstrb;
    logic                    tb_axi_wlast;
    logic                    tb_axi_wvalid;
    wire                     tb_axi_wready  = s_axi_wready[0];
    wire  [AXI_ID_WIDTH-1:0] tb_axi_bid     = s_axi_bid[0*AXI_ID_WIDTH +: AXI_ID_WIDTH];
    wire  [1:0]              tb_axi_bresp   = s_axi_bresp[0*2 +: 2];
    wire                     tb_axi_bvalid  = s_axi_bvalid[0];
    logic                    tb_axi_bready;
    logic [AXI_ID_WIDTH-1:0] tb_axi_arid;
    logic [31:0]             tb_axi_araddr;
    logic [7:0]              tb_axi_arlen;
    logic [2:0]              tb_axi_arsize;
    logic [1:0]              tb_axi_arburst;
    logic                    tb_axi_arlock;
    logic [3:0]              tb_axi_arcache;
    logic [2:0]              tb_axi_arprot;
    logic                    tb_axi_arvalid;
    wire                     tb_axi_arready = s_axi_arready[0];
    wire  [AXI_ID_WIDTH-1:0] tb_axi_rid     = s_axi_rid[0*AXI_ID_WIDTH +: AXI_ID_WIDTH];
    wire  [31:0]             tb_axi_rdata   = s_axi_rdata[0*32 +: 32];
    wire  [1:0]              tb_axi_rresp   = s_axi_rresp[0*2 +: 2];
    wire                     tb_axi_rlast   = s_axi_rlast[0];
    wire                     tb_axi_rvalid  = s_axi_rvalid[0];
    logic                    tb_axi_rready;

    wire unused_tb_ok = &{1'b0, tb_axi_bid, tb_axi_rid, tb_axi_rlast, m_axi_awqos, m_axi_awregion, m_axi_arqos, m_axi_arregion};

    assign s_axi_awid   [0*AXI_ID_WIDTH +: AXI_ID_WIDTH] = tb_axi_awid;
    assign s_axi_awaddr [0*32 +: 32]                     = tb_axi_awaddr;
    assign s_axi_awlen  [0*8 +: 8]                       = tb_axi_awlen;
    assign s_axi_awsize [0*3 +: 3]                       = tb_axi_awsize;
    assign s_axi_awburst[0*2 +: 2]                       = tb_axi_awburst;
    assign s_axi_awlock [0]                              = tb_axi_awlock;
    assign s_axi_awcache[0*4 +: 4]                       = tb_axi_awcache;
    assign s_axi_awprot [0*3 +: 3]                       = tb_axi_awprot;
    assign s_axi_awvalid[0]                              = tb_axi_awvalid;
    assign s_axi_wdata  [0*32 +: 32]                     = tb_axi_wdata;
    assign s_axi_wstrb  [0*4 +: 4]                       = tb_axi_wstrb;
    assign s_axi_wlast  [0]                              = tb_axi_wlast;
    assign s_axi_wvalid [0]                              = tb_axi_wvalid;
    assign s_axi_bready [0]                              = tb_axi_bready;
    assign s_axi_arid   [0*AXI_ID_WIDTH +: AXI_ID_WIDTH] = tb_axi_arid;
    assign s_axi_araddr [0*32 +: 32]                     = tb_axi_araddr;
    assign s_axi_arlen  [0*8 +: 8]                       = tb_axi_arlen;
    assign s_axi_arsize [0*3 +: 3]                       = tb_axi_arsize;
    assign s_axi_arburst[0*2 +: 2]                       = tb_axi_arburst;
    assign s_axi_arlock [0]                              = tb_axi_arlock;
    assign s_axi_arcache[0*4 +: 4]                       = tb_axi_arcache;
    assign s_axi_arprot [0*3 +: 3]                       = tb_axi_arprot;
    assign s_axi_arvalid[0]                              = tb_axi_arvalid;
    assign s_axi_rready [0]                              = tb_axi_rready;

    // Shared SoC AXI4 Interconnect
    axi_interconnect #(
        .S_COUNT        (S_COUNT),
        .M_COUNT        (M_COUNT),
        .DATA_WIDTH     (32),
        .ADDR_WIDTH     (32),
        .ID_WIDTH       (AXI_ID_WIDTH),
        .M_REGIONS      (1),
        .M_BASE_ADDR    (CROSSBAR_BASE_ADDRS),
        .M_ADDR_WIDTH   (CROSSBAR_ADDR_WIDTHS),
        .M_CONNECT_READ ({M_COUNT{{S_COUNT{1'b1}}}}),
        .M_CONNECT_WRITE({M_COUNT{{S_COUNT{1'b1}}}})
    ) u_axi_interconnect (
        .clk           (clk),
        .rst           (rst),
        .s_axi_awid    (s_axi_awid),    .s_axi_awaddr  (s_axi_awaddr),
        .s_axi_awlen   (s_axi_awlen),   .s_axi_awsize  (s_axi_awsize),
        .s_axi_awburst (s_axi_awburst), .s_axi_awlock  (s_axi_awlock),
        .s_axi_awcache (s_axi_awcache), .s_axi_awprot  (s_axi_awprot),
        .s_axi_awqos   ('0),            .s_axi_awuser  ('0),
        .s_axi_awvalid (s_axi_awvalid), .s_axi_awready (s_axi_awready),
        .s_axi_wdata   (s_axi_wdata),   .s_axi_wstrb   (s_axi_wstrb),
        .s_axi_wlast   (s_axi_wlast),   .s_axi_wuser   ('0),
        .s_axi_wvalid  (s_axi_wvalid),  .s_axi_wready  (s_axi_wready),
        .s_axi_bid     (s_axi_bid),     .s_axi_bresp   (s_axi_bresp),
        .s_axi_buser   (),              .s_axi_bvalid  (s_axi_bvalid),
        .s_axi_bready  (s_axi_bready),
        .s_axi_arid    (s_axi_arid),    .s_axi_araddr  (s_axi_araddr),
        .s_axi_arlen   (s_axi_arlen),   .s_axi_arsize  (s_axi_arsize),
        .s_axi_arburst (s_axi_arburst), .s_axi_arlock  (s_axi_arlock),
        .s_axi_arcache (s_axi_arcache), .s_axi_arprot  (s_axi_arprot),
        .s_axi_arqos   ('0),            .s_axi_aruser  ('0),
        .s_axi_arvalid (s_axi_arvalid), .s_axi_arready (s_axi_arready),
        .s_axi_rid     (s_axi_rid),     .s_axi_rdata   (s_axi_rdata),
        .s_axi_rresp   (s_axi_rresp),   .s_axi_rlast   (s_axi_rlast),
        .s_axi_ruser   (),              .s_axi_rvalid  (s_axi_rvalid),
        .s_axi_rready  (s_axi_rready),

        .m_axi_awid    (m_axi_awid),    .m_axi_awaddr  (m_axi_awaddr),
        .m_axi_awlen   (m_axi_awlen),   .m_axi_awsize  (m_axi_awsize),
        .m_axi_awburst (m_axi_awburst), .m_axi_awlock  (m_axi_awlock),
        .m_axi_awcache (m_axi_awcache), .m_axi_awprot  (m_axi_awprot),
        .m_axi_awqos   (m_axi_awqos),   .m_axi_awregion(m_axi_awregion),
        .m_axi_awuser  (),
        .m_axi_awvalid (m_axi_awvalid), .m_axi_awready (m_axi_awready),
        .m_axi_wdata   (m_axi_wdata),   .m_axi_wstrb   (m_axi_wstrb),
        .m_axi_wlast   (m_axi_wlast),   .m_axi_wuser   (),
        .m_axi_wvalid  (m_axi_wvalid),  .m_axi_wready  (m_axi_wready),
        .m_axi_bid     (m_axi_bid),     .m_axi_bresp   (m_axi_bresp),
        .m_axi_buser   ('0),            .m_axi_bvalid  (m_axi_bvalid),
        .m_axi_bready  (m_axi_bready),
        .m_axi_arid    (m_axi_arid),    .m_axi_araddr  (m_axi_araddr),
        .m_axi_arlen   (m_axi_arlen),   .m_axi_arsize  (m_axi_arsize),
        .m_axi_arburst (m_axi_arburst), .m_axi_arlock  (m_axi_arlock),
        .m_axi_arcache (m_axi_arcache), .m_axi_arprot  (m_axi_arprot),
        .m_axi_arqos   (m_axi_arqos),   .m_axi_arregion(m_axi_arregion),
        .m_axi_aruser  (),
        .m_axi_arvalid (m_axi_arvalid), .m_axi_arready (m_axi_arready),
        .m_axi_rid     (m_axi_rid),     .m_axi_rdata   (m_axi_rdata),
        .m_axi_rresp   (m_axi_rresp),   .m_axi_rlast   (m_axi_rlast),
        .m_axi_ruser   ('0),            .m_axi_rvalid  (m_axi_rvalid),
        .m_axi_rready  (m_axi_rready)
    );

    // Crossbar Master M0: System AXI4 RAM (< 24 MB active envelope)
    axi_ram #(
        .DATA_WIDTH     (32),
        .ADDR_WIDTH     (RAM_ADDR_W),
        .ID_WIDTH       (M_ID_WIDTH),
        .PIPELINE_OUTPUT(0)
    ) sys_ram_inst (
        .clk           (clk),
        .rst           (rst),
        .s_axi_awid    (m_axi_awid   [0*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_awaddr  (m_axi_awaddr [0*32 +: RAM_ADDR_W]),
        .s_axi_awlen   (m_axi_awlen  [0*8 +: 8]),
        .s_axi_awsize  (m_axi_awsize [0*3 +: 3]),
        .s_axi_awburst (m_axi_awburst[0*2 +: 2]),
        .s_axi_awlock  (m_axi_awlock [0]),
        .s_axi_awcache (m_axi_awcache[0*4 +: 4]),
        .s_axi_awprot  (m_axi_awprot [0*3 +: 3]),
        .s_axi_awvalid (m_axi_awvalid[0]),
        .s_axi_awready (m_axi_awready[0]),
        .s_axi_wdata   (m_axi_wdata  [0*32 +: 32]),
        .s_axi_wstrb   (m_axi_wstrb  [0*4 +: 4]),
        .s_axi_wlast   (m_axi_wlast  [0]),
        .s_axi_wvalid  (m_axi_wvalid [0]),
        .s_axi_wready  (m_axi_wready [0]),
        .s_axi_bid     (m_axi_bid    [0*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_bresp   (m_axi_bresp  [0*2 +: 2]),
        .s_axi_bvalid  (m_axi_bvalid [0]),
        .s_axi_bready  (m_axi_bready [0]),
        .s_axi_arid    (m_axi_arid   [0*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_araddr  (m_axi_araddr [0*32 +: RAM_ADDR_W]),
        .s_axi_arlen   (m_axi_arlen  [0*8 +: 8]),
        .s_axi_arsize  (m_axi_arsize [0*3 +: 3]),
        .s_axi_arburst (m_axi_arburst[0*2 +: 2]),
        .s_axi_arlock  (m_axi_arlock [0]),
        .s_axi_arcache (m_axi_arcache[0*4 +: 4]),
        .s_axi_arprot  (m_axi_arprot [0*3 +: 3]),
        .s_axi_arvalid (m_axi_arvalid[0]),
        .s_axi_arready (m_axi_arready[0]),
        .s_axi_rid     (m_axi_rid    [0*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_rdata   (m_axi_rdata  [0*32 +: 32]),
        .s_axi_rresp   (m_axi_rresp  [0*2 +: 2]),
        .s_axi_rlast   (m_axi_rlast  [0]),
        .s_axi_rvalid  (m_axi_rvalid [0]),
        .s_axi_rready  (m_axi_rready [0])
    );

    // Crossbar Masters M1 & M2: AXI4-to-AXI4-Lite Bridges
    wire [31:0] axil_mgr_awaddr,  axil_ctrl_awaddr;
    wire [2:0]  axil_mgr_awprot,  axil_ctrl_awprot;
    wire        axil_mgr_awvalid, axil_ctrl_awvalid;
    wire        axil_mgr_awready, axil_ctrl_awready;
    wire [31:0] axil_mgr_wdata,   axil_ctrl_wdata;
    wire [3:0]  axil_mgr_wstrb,   axil_ctrl_wstrb;
    wire        axil_mgr_wvalid,  axil_ctrl_wvalid;
    wire        axil_mgr_wready,  axil_ctrl_wready;
    wire [1:0]  axil_mgr_bresp,   axil_ctrl_bresp;
    wire        axil_mgr_bvalid,  axil_ctrl_bvalid;
    wire        axil_mgr_bready,  axil_ctrl_bready;
    wire [31:0] axil_mgr_araddr,  axil_ctrl_araddr;
    wire [2:0]  axil_mgr_arprot,  axil_ctrl_arprot;
    wire        axil_mgr_arvalid, axil_ctrl_arvalid;
    wire        axil_mgr_arready, axil_ctrl_arready;
    wire [31:0] axil_mgr_rdata,   axil_ctrl_rdata;
    wire [1:0]  axil_mgr_rresp,   axil_ctrl_rresp;
    wire        axil_mgr_rvalid,  axil_ctrl_rvalid;
    wire        axil_mgr_rready,  axil_ctrl_rready;

    axi_axil_adapter #(
        .ADDR_WIDTH     (32),
        .AXI_DATA_WIDTH (32),
        .AXIL_DATA_WIDTH(32),
        .AXI_ID_WIDTH   (M_ID_WIDTH)
    ) u_mgr_bridge (
        .clk           (clk),
        .rst           (rst),
        .s_axi_awid    (m_axi_awid   [1*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_awaddr  (m_axi_awaddr [1*32 +: 32]),
        .s_axi_awlen   (m_axi_awlen  [1*8 +: 8]),
        .s_axi_awsize  (m_axi_awsize [1*3 +: 3]),
        .s_axi_awburst (m_axi_awburst[1*2 +: 2]),
        .s_axi_awlock  (m_axi_awlock [1]),
        .s_axi_awcache (m_axi_awcache[1*4 +: 4]),
        .s_axi_awprot  (m_axi_awprot [1*3 +: 3]),
        .s_axi_awvalid (m_axi_awvalid[1]),
        .s_axi_awready (m_axi_awready[1]),
        .s_axi_wdata   (m_axi_wdata  [1*32 +: 32]),
        .s_axi_wstrb   (m_axi_wstrb  [1*4 +: 4]),
        .s_axi_wlast   (m_axi_wlast  [1]),
        .s_axi_wvalid  (m_axi_wvalid [1]),
        .s_axi_wready  (m_axi_wready [1]),
        .s_axi_bid     (m_axi_bid    [1*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_bresp   (m_axi_bresp  [1*2 +: 2]),
        .s_axi_bvalid  (m_axi_bvalid [1]),
        .s_axi_bready  (m_axi_bready [1]),
        .s_axi_arid    (m_axi_arid   [1*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_araddr  (m_axi_araddr [1*32 +: 32]),
        .s_axi_arlen   (m_axi_arlen  [1*8 +: 8]),
        .s_axi_arsize  (m_axi_arsize [1*3 +: 3]),
        .s_axi_arburst (m_axi_arburst[1*2 +: 2]),
        .s_axi_arlock  (m_axi_arlock [1]),
        .s_axi_arcache (m_axi_arcache[1*4 +: 4]),
        .s_axi_arprot  (m_axi_arprot [1*3 +: 3]),
        .s_axi_arvalid (m_axi_arvalid[1]),
        .s_axi_arready (m_axi_arready[1]),
        .s_axi_rid     (m_axi_rid    [1*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_rdata   (m_axi_rdata  [1*32 +: 32]),
        .s_axi_rresp   (m_axi_rresp  [1*2 +: 2]),
        .s_axi_rlast   (m_axi_rlast  [1]),
        .s_axi_rvalid  (m_axi_rvalid [1]),
        .s_axi_rready  (m_axi_rready [1]),
        .m_axil_awaddr (axil_mgr_awaddr),
        .m_axil_awprot (axil_mgr_awprot),
        .m_axil_awvalid(axil_mgr_awvalid),
        .m_axil_awready(axil_mgr_awready),
        .m_axil_wdata  (axil_mgr_wdata),
        .m_axil_wstrb  (axil_mgr_wstrb),
        .m_axil_wvalid (axil_mgr_wvalid),
        .m_axil_wready (axil_mgr_wready),
        .m_axil_bresp  (axil_mgr_bresp),
        .m_axil_bvalid (axil_mgr_bvalid),
        .m_axil_bready (axil_mgr_bready),
        .m_axil_araddr (axil_mgr_araddr),
        .m_axil_arprot (axil_mgr_arprot),
        .m_axil_arvalid(axil_mgr_arvalid),
        .m_axil_arready(axil_mgr_arready),
        .m_axil_rdata  (axil_mgr_rdata),
        .m_axil_rresp  (axil_mgr_rresp),
        .m_axil_rvalid (axil_mgr_rvalid),
        .m_axil_rready (axil_mgr_rready)
    );

    axi_axil_adapter #(
        .ADDR_WIDTH     (32),
        .AXI_DATA_WIDTH (32),
        .AXIL_DATA_WIDTH(32),
        .AXI_ID_WIDTH   (M_ID_WIDTH)
    ) u_ctrl_bridge (
        .clk           (clk),
        .rst           (rst),
        .s_axi_awid    (m_axi_awid   [2*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_awaddr  (m_axi_awaddr [2*32 +: 32]),
        .s_axi_awlen   (m_axi_awlen  [2*8 +: 8]),
        .s_axi_awsize  (m_axi_awsize [2*3 +: 3]),
        .s_axi_awburst (m_axi_awburst[2*2 +: 2]),
        .s_axi_awlock  (m_axi_awlock [2]),
        .s_axi_awcache (m_axi_awcache[2*4 +: 4]),
        .s_axi_awprot  (m_axi_awprot [2*3 +: 3]),
        .s_axi_awvalid (m_axi_awvalid[2]),
        .s_axi_awready (m_axi_awready[2]),
        .s_axi_wdata   (m_axi_wdata  [2*32 +: 32]),
        .s_axi_wstrb   (m_axi_wstrb  [2*4 +: 4]),
        .s_axi_wlast   (m_axi_wlast  [2]),
        .s_axi_wvalid  (m_axi_wvalid [2]),
        .s_axi_wready  (m_axi_wready [2]),
        .s_axi_bid     (m_axi_bid    [2*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_bresp   (m_axi_bresp  [2*2 +: 2]),
        .s_axi_bvalid  (m_axi_bvalid [2]),
        .s_axi_bready  (m_axi_bready [2]),
        .s_axi_arid    (m_axi_arid   [2*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_araddr  (m_axi_araddr [2*32 +: 32]),
        .s_axi_arlen   (m_axi_arlen  [2*8 +: 8]),
        .s_axi_arsize  (m_axi_arsize [2*3 +: 3]),
        .s_axi_arburst (m_axi_arburst[2*2 +: 2]),
        .s_axi_arlock  (m_axi_arlock [2]),
        .s_axi_arcache (m_axi_arcache[2*4 +: 4]),
        .s_axi_arprot  (m_axi_arprot [2*3 +: 3]),
        .s_axi_arvalid (m_axi_arvalid[2]),
        .s_axi_arready (m_axi_arready[2]),
        .s_axi_rid     (m_axi_rid    [2*M_ID_WIDTH +: M_ID_WIDTH]),
        .s_axi_rdata   (m_axi_rdata  [2*32 +: 32]),
        .s_axi_rresp   (m_axi_rresp  [2*2 +: 2]),
        .s_axi_rlast   (m_axi_rlast  [2]),
        .s_axi_rvalid  (m_axi_rvalid [2]),
        .s_axi_rready  (m_axi_rready [2]),
        .m_axil_awaddr (axil_ctrl_awaddr),
        .m_axil_awprot (axil_ctrl_awprot),
        .m_axil_awvalid(axil_ctrl_awvalid),
        .m_axil_awready(axil_ctrl_awready),
        .m_axil_wdata  (axil_ctrl_wdata),
        .m_axil_wstrb  (axil_ctrl_wstrb),
        .m_axil_wvalid (axil_ctrl_wvalid),
        .m_axil_wready (axil_ctrl_wready),
        .m_axil_bresp  (axil_ctrl_bresp),
        .m_axil_bvalid (axil_ctrl_bvalid),
        .m_axil_bready (axil_ctrl_bready),
        .m_axil_araddr (axil_ctrl_araddr),
        .m_axil_arprot (axil_ctrl_arprot),
        .m_axil_arvalid(axil_ctrl_arvalid),
        .m_axil_arready(axil_ctrl_arready),
        .m_axil_rdata  (axil_ctrl_rdata),
        .m_axil_rresp  (axil_ctrl_rresp),
        .m_axil_rvalid (axil_ctrl_rvalid),
        .m_axil_rready (axil_ctrl_rready)
    );

    // Full eFPGA Subsystem Top (Connector + Manager + NPU + eFPGA_top_xfmr_harness)
    wire [3:0] soc_usr_irq;
    wire       soc_fault_irq;
    wire       unused_irq_ok = &{1'b0, soc_usr_irq[3:1], soc_fault_irq};

    efpga_subsystem_top #(
        .NUM_SLOTS   (1),
        .AXI_ID_WIDTH(AXI_ID_WIDTH),
        .WEIGHT_SPLIT(WEIGHT_SPLIT)
    ) u_efpga_subsystem (
        .clk_i                   (clk),
        .rst_efpga_connector_n_i (rst_n),
        .rst_efpga_fabric_n_i    (rst_n),
        .rst_efpga_slot_n_i      ({4{rst_n}}),
        .rst_efpga_npu_n_i       (rst_n),
        .s_axil_mgr_awaddr       (axil_mgr_awaddr),
        .s_axil_mgr_awprot       (axil_mgr_awprot),
        .s_axil_mgr_awvalid      (axil_mgr_awvalid),
        .s_axil_mgr_awready      (axil_mgr_awready),
        .s_axil_mgr_wdata        (axil_mgr_wdata),
        .s_axil_mgr_wstrb        (axil_mgr_wstrb),
        .s_axil_mgr_wvalid       (axil_mgr_wvalid),
        .s_axil_mgr_wready       (axil_mgr_wready),
        .s_axil_mgr_bresp        (axil_mgr_bresp),
        .s_axil_mgr_bvalid       (axil_mgr_bvalid),
        .s_axil_mgr_bready       (axil_mgr_bready),
        .s_axil_mgr_araddr       (axil_mgr_araddr),
        .s_axil_mgr_arprot       (axil_mgr_arprot),
        .s_axil_mgr_arvalid      (axil_mgr_arvalid),
        .s_axil_mgr_arready      (axil_mgr_arready),
        .s_axil_mgr_rdata        (axil_mgr_rdata),
        .s_axil_mgr_rresp        (axil_mgr_rresp),
        .s_axil_mgr_rvalid       (axil_mgr_rvalid),
        .s_axil_mgr_rready       (axil_mgr_rready),

        .s_axil_ctrl_awaddr      (axil_ctrl_awaddr),
        .s_axil_ctrl_awprot      (axil_ctrl_awprot),
        .s_axil_ctrl_awvalid     (axil_ctrl_awvalid),
        .s_axil_ctrl_awready      (axil_ctrl_awready),
        .s_axil_ctrl_wdata       (axil_ctrl_wdata),
        .s_axil_ctrl_wstrb       (axil_ctrl_wstrb),
        .s_axil_ctrl_wvalid      (axil_ctrl_wvalid),
        .s_axil_ctrl_wready      (axil_ctrl_wready),
        .s_axil_ctrl_bresp       (axil_ctrl_bresp),
        .s_axil_ctrl_bvalid      (axil_ctrl_bvalid),
        .s_axil_ctrl_bready      (axil_ctrl_bready),
        .s_axil_ctrl_araddr      (axil_ctrl_araddr),
        .s_axil_ctrl_arprot      (axil_ctrl_arprot),
        .s_axil_ctrl_arvalid     (axil_ctrl_arvalid),
        .s_axil_ctrl_arready     (axil_ctrl_arready),
        .s_axil_ctrl_rdata       (axil_ctrl_rdata),
        .s_axil_ctrl_rresp       (axil_ctrl_rresp),
        .s_axil_ctrl_rvalid      (axil_ctrl_rvalid),
        .s_axil_ctrl_rready      (axil_ctrl_rready),

        .m_axi_dma_awid          (s_axi_awid   [1*AXI_ID_WIDTH +: AXI_ID_WIDTH]),
        .m_axi_dma_awaddr        (s_axi_awaddr [1*32 +: 32]),
        .m_axi_dma_awlen         (s_axi_awlen  [1*8 +: 8]),
        .m_axi_dma_awsize        (s_axi_awsize [1*3 +: 3]),
        .m_axi_dma_awburst       (s_axi_awburst[1*2 +: 2]),
        .m_axi_dma_awlock        (s_axi_awlock [1]),
        .m_axi_dma_awcache       (s_axi_awcache[1*4 +: 4]),
        .m_axi_dma_awprot        (s_axi_awprot [1*3 +: 3]),
        .m_axi_dma_awvalid       (s_axi_awvalid[1]),
        .m_axi_dma_awready       (s_axi_awready[1]),
        .m_axi_dma_wdata         (s_axi_wdata  [1*32 +: 32]),
        .m_axi_dma_wstrb         (s_axi_wstrb  [1*4 +: 4]),
        .m_axi_dma_wlast         (s_axi_wlast  [1]),
        .m_axi_dma_wvalid        (s_axi_wvalid [1]),
        .m_axi_dma_wready        (s_axi_wready [1]),
        .m_axi_dma_bid           (s_axi_bid    [1*AXI_ID_WIDTH +: AXI_ID_WIDTH]),
        .m_axi_dma_bresp         (s_axi_bresp  [1*2 +: 2]),
        .m_axi_dma_bvalid        (s_axi_bvalid [1]),
        .m_axi_dma_bready        (s_axi_bready [1]),
        .m_axi_dma_arid          (s_axi_arid   [1*AXI_ID_WIDTH +: AXI_ID_WIDTH]),
        .m_axi_dma_araddr        (s_axi_araddr [1*32 +: 32]),
        .m_axi_dma_arlen         (s_axi_arlen  [1*8 +: 8]),
        .m_axi_dma_arsize        (s_axi_arsize [1*3 +: 3]),
        .m_axi_dma_arburst       (s_axi_arburst[1*2 +: 2]),
        .m_axi_dma_arlock        (s_axi_arlock [1]),
        .m_axi_dma_arcache       (s_axi_arcache[1*4 +: 4]),
        .m_axi_dma_arprot        (s_axi_arprot [1*3 +: 3]),
        .m_axi_dma_arvalid       (s_axi_arvalid[1]),
        .m_axi_dma_arready       (s_axi_arready[1]),
        .m_axi_dma_rid           (s_axi_rid    [1*AXI_ID_WIDTH +: AXI_ID_WIDTH]),
        .m_axi_dma_rdata         (s_axi_rdata  [1*32 +: 32]),
        .m_axi_dma_rresp         (s_axi_rresp  [1*2 +: 2]),
        .m_axi_dma_rlast         (s_axi_rlast  [1]),
        .m_axi_dma_rvalid        (s_axi_rvalid [1]),
        .m_axi_dma_rready        (s_axi_rready [1]),

        .pmod_io_i               (8'h00),
        .pmod_io_o               (),
        .pmod_io_oe_o            (),
        .efpga_cfg_sclk_i        (1'b0),
        .efpga_cfg_sdata_i       (1'b0),
        .efpga_usr_irq_o         (soc_usr_irq),
        .efpga_fault_irq_o       (soc_fault_irq)
    );

    // Passive AXI Beat & Cycle Telemetry Monitor across Crossbar Slaves S0 (CPU) & S1 (NPU DMA)
    always_ff @(posedge clk) begin
        if (!rst_n || telemetry_clr) begin
            total_cycles     <= 64'd0;
            npu_busy_cycles  <= 64'd0;
            npu_axi_rd_beats <= 64'd0;
            npu_axi_wr_beats <= 64'd0;
            cpu_axi_rd_beats <= 64'd0;
            cpu_axi_wr_beats <= 64'd0;
        end else if (telemetry_en) begin
            total_cycles <= total_cycles + 64'd1;
            if (soc_usr_irq[0] === 1'b0) begin
                npu_busy_cycles <= npu_busy_cycles + 64'd1;
            end
            if (s_axi_rvalid[1] && s_axi_rready[1]) begin
                npu_axi_rd_beats <= npu_axi_rd_beats + 64'd1;
            end
            if (s_axi_wvalid[1] && s_axi_wready[1]) begin
                npu_axi_wr_beats <= npu_axi_wr_beats + 64'd1;
            end
            if (s_axi_rvalid[0] && s_axi_rready[0] && (s_axi_araddr[0*32 +: 32] < MGR_BASE_ADDR)) begin
                cpu_axi_rd_beats <= cpu_axi_rd_beats + 64'd1;
            end
            if (s_axi_wvalid[0] && s_axi_wready[0] && (s_axi_awaddr[0*32 +: 32] < MGR_BASE_ADDR)) begin
                cpu_axi_wr_beats <= cpu_axi_wr_beats + 64'd1;
            end
        end
    end

    task automatic reset_telemetry_window();
        telemetry_en      = 1'b0;
        telemetry_clr     = 1'b1;
        stat_useful_macs  = 64'd0;
        stat_array_cycles = 64'd0;
        stat_weight_bytes = 64'd0;
        stat_npu_calls    = 64'd0;
        @(posedge clk);
        telemetry_clr     = 1'b0;
        telemetry_en      = 1'b1;
    endtask

    task automatic print_phase_telemetry(input string title, input bit is_decode_mode);
        longint unsigned cpu_cyc, npu_bytes, cpu_bytes, tot_bytes;
        real npu_pct, cpu_pct;
        real mac_in_arr, mac_in_npu, mac_e2e;
        real bw_npu_busy, bw_sys_e2e, roofline_npu, roofline_e2e;

        cpu_cyc   = (total_cycles >= npu_busy_cycles) ? (total_cycles - npu_busy_cycles) : 64'd0;
        npu_bytes = (npu_axi_rd_beats + npu_axi_wr_beats) * 64'd4;
        cpu_bytes = (cpu_axi_rd_beats + cpu_axi_wr_beats) * 64'd4;
        tot_bytes = npu_bytes + cpu_bytes;

        npu_pct      = (total_cycles > 0)     ? (100.0 * real'(npu_busy_cycles) / real'(total_cycles)) : 0.0;
        cpu_pct      = 100.0 - npu_pct;
        mac_in_arr   = (stat_array_cycles > 0)? (100.0 * real'(stat_useful_macs) / (real'(stat_array_cycles) * 64.0)) : 0.0;
        mac_in_npu   = (npu_busy_cycles > 0)  ? (100.0 * real'(stat_useful_macs) / (real'(npu_busy_cycles)   * 64.0)) : 0.0;
        mac_e2e      = (total_cycles > 0)     ? (100.0 * real'(stat_useful_macs) / (real'(total_cycles)      * 64.0)) : 0.0;
        bw_npu_busy  = (npu_busy_cycles > 0)  ? (real'(npu_bytes) / real'(npu_busy_cycles)) : 0.0;
        bw_sys_e2e   = (total_cycles > 0)     ? (real'(tot_bytes) / real'(total_cycles))    : 0.0;
        roofline_npu = (npu_busy_cycles > 0)  ? (100.0 * (real'(stat_weight_bytes) / 4.0) / real'(npu_busy_cycles)) : 0.0;
        roofline_e2e = (total_cycles > 0)     ? (100.0 * (real'(stat_weight_bytes) / 4.0) / real'(total_cycles))    : 0.0;

        $display("\n  +---------------------------------------------------------------------------------------+");
        $display("  | %-85s |", title);
        $display("  +---------------------------------------------------------------------------------------+");
        $display("  | Total SoC Cycles     : %12d cyc  (%.3f s @ 10MHz | %.3f s @ 40MHz | %.4f s @ 100MHz)",
                 total_cycles,
                 real'(total_cycles) / 10_000_000.0,
                 real'(total_cycles) / 40_000_000.0,
                 real'(total_cycles) / 100_000_000.0);
        $display("  | Cycle Breakdown      : NPU Busy = %10d cyc (%5.1f%%) | CPU AXI Glue = %9d cyc (%4.1f%%)",
                 npu_busy_cycles, npu_pct, cpu_cyc, cpu_pct);
        $display("  | NPU Dispatch Count   : %12d tile calls | Useful Math = %.2fM INT8 MACs",
                 stat_npu_calls, real'(stat_useful_macs) / 1_000_000.0);
        $display("  | 8x8 MAC Utilization  : In-Compute = %5.1f%% | In-NPU-Busy = %5.1f%% | End-to-End = %5.1f%%",
                 mac_in_arr, mac_in_npu, mac_e2e);
        $display("  | AXI4 Bus Bandwidth   : NPU Active = %4.2f B/cyc (%5.1f%% of 4B/cyc) | System E2E = %4.2f B/cyc",
                 bw_npu_busy, 25.0 * bw_npu_busy, bw_sys_e2e);
        $display("  | DMA Traffic Volume   : NPU Read = %6.2f MB, Write = %5.2f MB | CPU R/W = %5.2f MB",
                 real'(npu_axi_rd_beats * 4) / (1024.0 * 1024.0),
                 real'(npu_axi_wr_beats * 4) / (1024.0 * 1024.0),
                 real'(cpu_bytes) / (1024.0 * 1024.0));
        if (is_decode_mode) begin
            $display("  | 32b AXI Roofline Eff : NPU-Only = %5.1f%% of Theoretical Min Weight-Fetch | E2E = %5.1f%%",
                     roofline_npu, roofline_e2e);
        end
        $display("  +---------------------------------------------------------------------------------------+");
    endtask

    // =========================================================================
    // Emulated NeoRV32 CPU Master Bus Transactions (Crossbar Slave S0)
    // =========================================================================
    task automatic cpu_axi_write_word(input logic [31:0] addr, input logic [31:0] data);
        @(posedge clk);
        tb_axi_awid    <= 8'h01;
        tb_axi_awaddr  <= addr;
        tb_axi_awlen   <= 8'd0;
        tb_axi_awsize  <= 3'd2;
        tb_axi_awburst <= 2'b01;
        tb_axi_awlock  <= 1'b0;
        tb_axi_awcache <= 4'd0;
        tb_axi_awprot  <= 3'd0;
        tb_axi_awvalid <= 1'b1;

        tb_axi_wdata   <= data;
        tb_axi_wstrb   <= 4'hF;
        tb_axi_wlast   <= 1'b1;
        tb_axi_wvalid  <= 1'b1;
        tb_axi_bready  <= 1'b1;

        begin
            bit aw_done, w_done;
            aw_done = 1'b0;
            w_done  = 1'b0;
            while (!(aw_done && w_done)) begin
                @(posedge clk);
                if (!aw_done && tb_axi_awready) begin
                    tb_axi_awvalid <= 1'b0;
                    aw_done = 1'b1;
                end
                if (!w_done && tb_axi_wready) begin
                    tb_axi_wvalid <= 1'b0;
                    tb_axi_wlast  <= 1'b0;
                    w_done = 1'b1;
                end
            end
        end

        do @(posedge clk); while (!tb_axi_bvalid);
        if (tb_axi_bresp != 2'b00) begin
            $fatal(1, "[CPU AXI WRITE ERR] BRESP=%0b at addr=0x%08x", tb_axi_bresp, addr);
        end
        tb_axi_bready <= 1'b0;
    endtask

    task automatic cpu_axi_read_word(input logic [31:0] addr, output logic [31:0] data);
        @(posedge clk);
        tb_axi_arid    <= 8'h02;
        tb_axi_araddr  <= addr;
        tb_axi_arlen   <= 8'd0;
        tb_axi_arsize  <= 3'd2;
        tb_axi_arburst <= 2'b01;
        tb_axi_arlock  <= 1'b0;
        tb_axi_arcache <= 4'd0;
        tb_axi_arprot  <= 3'd0;
        tb_axi_arvalid <= 1'b1;
        tb_axi_rready  <= 1'b1;

        do @(posedge clk); while (!tb_axi_arready);
        tb_axi_arvalid <= 1'b0;

        do @(posedge clk); while (!tb_axi_rvalid);
        data = tb_axi_rdata;
        if (tb_axi_rresp != 2'b00) begin
            $fatal(1, "[CPU AXI READ ERR] RRESP=%0b at addr=0x%08x", tb_axi_rresp, addr);
        end
        tb_axi_rready <= 1'b0;
    endtask

    logic [31:0] cpu_burst_wbuf [0:255];
    task automatic cpu_axi_write_burst(input logic [31:0] start_addr, input int num_beats);
        @(posedge clk);
        tb_axi_awid    <= 8'h10;
        tb_axi_awaddr  <= start_addr;
        tb_axi_awlen   <= 8'(num_beats - 1);
        tb_axi_awsize  <= 3'd2;
        tb_axi_awburst <= 2'b01;
        tb_axi_awlock  <= 1'b0;
        tb_axi_awcache <= 4'd0;
        tb_axi_awprot  <= 3'd0;
        tb_axi_awvalid <= 1'b1;
        tb_axi_bready  <= 1'b1;

        do @(posedge clk); while (!tb_axi_awready);
        tb_axi_awvalid <= 1'b0;

        for (int b = 0; b < num_beats; b++) begin
            tb_axi_wdata  <= cpu_burst_wbuf[b];
            tb_axi_wstrb  <= 4'hF;
            tb_axi_wlast  <= (b == (num_beats - 1));
            tb_axi_wvalid <= 1'b1;
            do @(posedge clk); while (!tb_axi_wready);
        end
        tb_axi_wvalid <= 1'b0;
        tb_axi_wlast  <= 1'b0;

        do @(posedge clk); while (!tb_axi_bvalid);
        if (tb_axi_bresp != 2'b00) begin
            $fatal(1, "[CPU AXI BURST WRITE ERR] BRESP=%0b at addr=0x%08x", tb_axi_bresp, start_addr);
        end
        tb_axi_bready <= 1'b0;
    endtask

    logic [31:0] cpu_burst_rbuf [0:255];
    task automatic cpu_axi_read_burst(input logic [31:0] start_addr, input int num_beats);
        @(posedge clk);
        tb_axi_arid    <= 8'h20;
        tb_axi_araddr  <= start_addr;
        tb_axi_arlen   <= 8'(num_beats - 1);
        tb_axi_arsize  <= 3'd2;
        tb_axi_arburst <= 2'b01;
        tb_axi_arlock  <= 1'b0;
        tb_axi_arcache <= 4'd0;
        tb_axi_arprot  <= 3'd0;
        tb_axi_arvalid <= 1'b1;
        tb_axi_rready  <= 1'b1;

        do @(posedge clk); while (!tb_axi_arready);
        tb_axi_arvalid <= 1'b0;

        for (int b = 0; b < num_beats; b++) begin
            do @(posedge clk); while (!tb_axi_rvalid);
            cpu_burst_rbuf[b] = tb_axi_rdata;
            if (tb_axi_rresp != 2'b00) begin
                $fatal(1, "[CPU AXI BURST READ ERR] RRESP=%0b at addr=0x%08x", tb_axi_rresp, start_addr);
            end
        end
        tb_axi_rready <= 1'b0;
    endtask

    // 4 KB & 256-beat safe multi-word AXI4 burst transfer wrappers
    logic [31:0] cpu_xfer_wbuf [0:65535];
    logic [31:0] cpu_xfer_rbuf [0:65535];

    task automatic cpu_ram_write_words(input logic [31:0] base_addr, input int total_words);
        int idx, rem, max_4k, chunk;
        logic [31:0] cur_addr;
        idx = 0;
        while (idx < total_words) begin
            cur_addr = base_addr + (idx << 2);
            rem      = total_words - idx;
            max_4k   = 1024 - int'((cur_addr >> 2) & 32'h3FF);
            chunk    = (rem < 256) ? rem : 256;
            if (chunk > max_4k) chunk = max_4k;
            for (int b = 0; b < chunk; b++) cpu_burst_wbuf[b] = cpu_xfer_wbuf[idx + b];
            cpu_axi_write_burst(cur_addr, chunk);
            idx += chunk;
        end
    endtask

    task automatic cpu_ram_read_words(input logic [31:0] base_addr, input int total_words);
        int idx, rem, max_4k, chunk;
        logic [31:0] cur_addr;
        idx = 0;
        while (idx < total_words) begin
            cur_addr = base_addr + (idx << 2);
            rem      = total_words - idx;
            max_4k   = 1024 - int'((cur_addr >> 2) & 32'h3FF);
            chunk    = (rem < 256) ? rem : 256;
            if (chunk > max_4k) chunk = max_4k;
            cpu_axi_read_burst(cur_addr, chunk);
            for (int b = 0; b < chunk; b++) cpu_xfer_rbuf[idx + b] = cpu_burst_rbuf[b];
            idx += chunk;
        end
    endtask

    task automatic cpu_csr_write(input logic [31:0] reg_offset, input logic [31:0] data);
        cpu_axi_write_word(CTRL_BASE_ADDR + reg_offset, data);
    endtask

    task automatic cpu_wait_for_npu_done();
        int wdog;
        wdog = 0;
        @(posedge clk);
        while (soc_usr_irq[0] !== 1'b1) begin
            @(posedge clk);
            wdog++;
            if (wdog > 200000) begin
                $fatal(1, "[NPU TIMEOUT] soc_usr_irq[0]=0 after 200k cycles! fault_irq=%0b awvalid=%0b arvalid=%0b",
                       soc_fault_irq, s_axi_awvalid[1], s_axi_arvalid[1]);
            end
        end
    endtask

    function automatic logic [31:0] make_ctrl(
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
    // Pre-Packed AXI4 Test Vectors & Golden Outputs
    // =========================================================================
    logic [31:0] gpt_weights_mem    [0:TOTAL_WEIGHT_WORDS-1];
    logic [31:0] gpt_bias_mem       [0:TOTAL_BIAS_WORDS-1];
    logic [31:0] gpt_lut_mem        [0:TOTAL_LUT_WORDS-1];
    logic [31:0] gpt_quant_mem      [0:TOTAL_QUANT_WORDS-1];
    logic [31:0] gpt_embed_mem      [0:TOTAL_EMBED_WORDS-1];
    logic [31:0] gpt_cpu_params_mem [0:TOTAL_CPU_WORDS-1];
    logic [31:0] gpt_prompt_mem     [0:MAX_SEQ-1];
    logic [31:0] gpt_meta_mem       [0:7];
    logic [31:0] gpt_vocab_mem      [0:TOTAL_VOCAB_WORDS-1];

    logic [31:0] gold_l0_qkv_mem    [0:30719];
    logic [31:0] gold_l0_down_mem   [0:18431];
    logic [31:0] gold_l7_down_mem   [0:18431];
    logic [31:0] gold_logits_mem    [0:MAX_SEQ*2048-1];
    logic [31:0] gold_gen_toks_mem  [0:MAX_SEQ-1];

    logic [31:0] hw_gen_toks_dump   [0:MAX_SEQ];
    logic [31:0] hw_last_logits_dump[0:2047];

    // =========================================================================
    // Deterministic Zero-Float Integer Math Helpers (Matching NeoRV32 Firmware)
    // =========================================================================
    function automatic int calc_m_stride(input int m_dim);
        return ((m_dim + 31) / 32) * 32;
    endfunction

    function automatic logic signed [7:0] clamp_i8(input longint signed val);
        if (val > 64'sd127)       return 8'sd127;
        else if (val < -64'sd128) return -8'sd128;
        else                      return 8'(val);
    endfunction

    function automatic longint unsigned isqrt64(input longint unsigned n);
        longint unsigned res, bit_mask;
        res      = 64'd0;
        bit_mask = 64'd1 << 62;
        while (bit_mask > n) bit_mask >>= 2;
        while (bit_mask != 64'd0) begin
            if (n >= (res + bit_mask)) begin
                n   -= (res + bit_mask);
                res  = (res >> 1) + bit_mask;
            end else begin
                res >>= 1;
            end
            bit_mask >>= 2;
        end
        return res;
    endfunction

    task automatic print_token_ascii(input int tid);
        logic [31:0] w;
        logic [7:0]  ch;
        bit          done_tok;
        done_tok = 1'b0;
        for (int wi = 0; wi < 8 && !done_tok; wi++) begin
            w = gpt_vocab_mem[tid * 8 + wi];
            for (int bi = 0; bi < 4 && !done_tok; bi++) begin
                ch = w[bi * 8 +: 8];
                if (ch == 8'd0) begin
                    done_tok = 1'b1;
                end else begin
                    $write("%c", ch);
                end
            end
        end
    endtask

    // Stream model parameters & embeddings into 24 MB System AXI4 RAM over S0 bursts
    task automatic cpu_upload_model_to_ram(input bit smoke_only, input int prompt_len);
        int idx, chunk, w_limit, q_limit, l_limit, cpu_limit;

        w_limit   = smoke_only ? 393216 : TOTAL_WEIGHT_WORDS;
        q_limit   = smoke_only ? 5120   : TOTAL_QUANT_WORDS;
        l_limit   = smoke_only ? 64     : TOTAL_LUT_WORDS;
        cpu_limit = smoke_only ? 2560   : TOTAL_CPU_WORDS;

        // Per-layer Bank B SiLU LUTs
        idx = 0;
        while (idx < l_limit) begin
            chunk = ((l_limit - idx) >= 64) ? 64 : (l_limit - idx);
            for (int b = 0; b < chunk; b++) cpu_burst_wbuf[b] = gpt_lut_mem[idx + b];
            cpu_axi_write_burst(LUT_BASE_ADDR + (idx << 2), chunk);
            idx += chunk;
        end

        // Requantizer shift-chain tables
        idx = 0;
        while (idx < q_limit) begin
            chunk = ((q_limit - idx) >= 256) ? 256 : (q_limit - idx);
            for (int b = 0; b < chunk; b++) cpu_burst_wbuf[b] = gpt_quant_mem[idx + b];
            cpu_axi_write_burst(QUANT_BASE_ADDR + (idx << 2), chunk);
            idx += chunk;
        end

        // Pre-packed INT8 weight tiles
        idx = 0;
        while (idx < w_limit) begin
            chunk = ((w_limit - idx) >= 256) ? 256 : (w_limit - idx);
            for (int b = 0; b < chunk; b++) cpu_burst_wbuf[b] = gpt_weights_mem[idx + b];
            cpu_axi_write_burst(WEIGHT_BASE_ADDR + (idx << 2), chunk);
            idx += chunk;
        end

        // CPU RMSNorm / Residual / SwiGLU / RoPE / Softmax integer tables
        for (int i = 0; i < cpu_limit; i++) cpu_xfer_wbuf[i] = gpt_cpu_params_mem[i];
        cpu_ram_write_words(CPU_PARAM_BASE, cpu_limit);
        if (smoke_only) begin
            int dec_tid;
            // Upload final RMSNorm, RoPE & Layer 0 Exp tables, plus 8,192-Vocab LM-Head for Smoke Decode
            for (int i = 0; i < 384; i++)  cpu_xfer_wbuf[i] = gpt_cpu_params_mem[20480 + i];
            cpu_ram_write_words(CPU_LNF_BASE, 384);
            for (int i = 0; i < 6144; i++) cpu_xfer_wbuf[i] = gpt_cpu_params_mem[20480 + 384 + i];
            cpu_ram_write_words(CPU_ROPE_BASE, 6144);
            for (int i = 0; i < 1536; i++) cpu_xfer_wbuf[i] = gpt_cpu_params_mem[20480 + 384 + 6144 + i];
            cpu_ram_write_words(CPU_EXP_BASE, 1536);

            idx = 0;
            while (idx < 8192) begin
                for (int b = 0; b < 256; b++) cpu_burst_wbuf[b] = gpt_quant_mem[40960 + idx + b];
                cpu_axi_write_burst(LM_HEAD_Q_BASE + (idx << 2), 256);
                idx += 256;
            end
            idx = 0;
            while (idx < 786432) begin
                for (int b = 0; b < 256; b++) cpu_burst_wbuf[b] = gpt_weights_mem[3145728 + idx + b];
                cpu_axi_write_burst(LM_HEAD_W_BASE + (idx << 2), 256);
                idx += 256;
            end

            for (int p = 0; p < prompt_len; p++) begin
                int tid;
                tid = int'(gpt_prompt_mem[p]);
                for (int w = 0; w < 192; w++) cpu_xfer_wbuf[w] = gpt_embed_mem[tid * 192 + w];
                cpu_ram_write_words(EMBED_BASE_ADDR + tid * 768, 192);
            end
            dec_tid = int'(gold_gen_toks_mem[0]);
            for (int w = 0; w < 192; w++) cpu_xfer_wbuf[w] = gpt_embed_mem[dec_tid * 192 + w];
            cpu_ram_write_words(EMBED_BASE_ADDR + dec_tid * 768, 192);
        end else begin
            idx = 0;
            while (idx < TOTAL_EMBED_WORDS) begin
                chunk = ((TOTAL_EMBED_WORDS - idx) >= 256) ? 256 : (TOTAL_EMBED_WORDS - idx);
                for (int b = 0; b < chunk; b++) cpu_burst_wbuf[b] = gpt_embed_mem[idx + b];
                cpu_axi_write_burst(EMBED_BASE_ADDR + (idx << 2), chunk);
                idx += chunk;
            end
        end
    endtask

    // Generic Multi-Tile / Single-Call Decode NPU GEMM Dispatcher over Slot 0 CSRs
    task automatic execute_xfmr_gemm(
        input logic [31:0] act_base,
        input logic [31:0] w_base,
        input logic [31:0] out_base,
        input logic [31:0] b_base,
        input logic [31:0] q_base,
        input logic [31:0] lut_base,
        input int          m_dim,
        input int          k_dim,
        input int          n_dim,
        input bit          lut_en,
        input bit          causal_en,
        input bit          act_already_pinned,
        input bit          force_full_n_blks,
        input int          w_kc_stride_bytes,
        input int          w_tn_stride_bytes
    );
        int max_k_chunk, num_tm, num_kc, num_tn;
        if (m_dim <= 4)       max_k_chunk = 1024;
        else if (m_dim <= 8)  max_k_chunk = 512;
        else if (m_dim <= 16) max_k_chunk = 256;
        else                  max_k_chunk = 128;

        num_tm = (m_dim + 31) / 32;
        num_kc = (k_dim + max_k_chunk - 1) / max_k_chunk;
        num_tn = (n_dim + 63) / 64;

        stat_useful_macs += longint'(m_dim) * longint'(k_dim) * longint'(n_dim);

        cpu_csr_write(REG_ACT_BASE,   act_base);
        cpu_csr_write(REG_OUT_BASE,   out_base);
        cpu_csr_write(REG_BIAS_BASE,  b_base);
        cpu_csr_write(REG_QUANT_BASE, q_base);
        cpu_csr_write(REG_LUT_BASE,   lut_base);
        cpu_csr_write(REG_DIM_MN,     {16'(n_dim), 16'(m_dim)});

        for (int tm = 0; tm < num_tm; tm++) begin
            int rem_m_t, val_m_t, s_steps;
            rem_m_t = m_dim - tm * 32;
            val_m_t = (rem_m_t >= 32) ? 32 : rem_m_t;
            s_steps = (val_m_t <= 16) ? 16 : 32;

            for (int tn = 0; tn < num_tn; tn++) begin
                int rem_n, n_cols_tile, n_blks_m1;
                rem_n       = n_dim - tn * 64;
                n_cols_tile = (rem_n >= 64) ? 64 : rem_n;
                n_blks_m1   = force_full_n_blks ? 7 : (((n_cols_tile + 7) / 8) - 1);

                for (int kc = 0; kc < num_kc; kc++) begin
                    int rem_k, k_valid, k_passes_m1, kc_128_idx, eff_passes;
                    bit is_last_kc, skip_act;
                    logic [10:0] kv_u11;
                    logic [31:0] w_sub_addr;

                    rem_k       = k_dim - kc * max_k_chunk;
                    k_valid     = (rem_k >= max_k_chunk) ? max_k_chunk : rem_k;
                    k_passes_m1 = ((k_valid + 7) / 8) - 1;
                    kc_128_idx  = (kc * max_k_chunk) / 128;
                    is_last_kc  = (kc == (num_kc - 1));
                    skip_act    = (num_kc == 1) && ((act_already_pinned && (tm == 0)) || (tn > 0));
                    kv_u11      = 11'(k_valid);
                    w_sub_addr  = w_base + tn * w_tn_stride_bytes + kc_128_idx * w_kc_stride_bytes;

                    eff_passes         = (k_passes_m1 + 1) + (((kc > 0) && ((k_passes_m1 % 2) == 0)) ? 1 : 0);
                    stat_array_cycles += longint'(eff_passes) * longint'((n_blks_m1 + 1) * s_steps + 16);
                    stat_weight_bytes += longint'(k_passes_m1 + 1) * longint'(n_blks_m1 + 1) * 64;
                    stat_npu_calls    += 64'd1;

                    cpu_csr_write(REG_WEIGHT_BASE, w_sub_addr);
                    cpu_csr_write(REG_DIM_KTILE,   {8'(tn), 8'(tm), 8'(kc_128_idx), kv_u11[7:0]});
                    cpu_csr_write(REG_CTRL, make_ctrl(
                        1'b1,
                        1'b0,
                        is_last_kc,
                        (kc > 0),
                        skip_act,
                        lut_en && is_last_kc,
                        causal_en && is_last_kc,
                        1'b1,
                        3'(n_blks_m1),
                        7'(k_passes_m1),
                        kv_u11[10:8]
                    ));
                    cpu_wait_for_npu_done();
                end
            end
        end
    endtask

    // Emulated NeoRV32 CPU Working Scratch Arrays (Local CPU SRAM / Cache)
    int                 smoke_layers;
    int                 batch_tok_ids [0:MAX_SEQ-1];
    logic signed [31:0] cpu_ln_w      [0:D_MODEL-1];
    logic signed [31:0] cpu_res_row   [0:D_MODEL-1];
    logic signed [7:0]  cpu_mat_i8    [0:MAX_SEQ*D_FFN-1];
    logic signed [7:0]  cpu_mat2_i8   [0:MAX_SEQ*D_FFN-1];
    logic signed [7:0]  cpu_q_rope    [0:MAX_SEQ*D_MODEL-1];
    logic signed [7:0]  cpu_k_stage   [0:N_KV*MAX_SEQ*HEAD_DIM-1];
    logic signed [7:0]  cpu_v_stage   [0:N_KV*MAX_SEQ*HEAD_DIM-1];

    // Pack cpu_mat_i8 [m_dim, cols] -> System AXI4 RAM strip layout over S0 bursts
    task automatic cpu_write_strips_to_ram(input logic [31:0] dst_addr, input int m_dim, input int cols);
        int m_stride, num_strips;
        m_stride   = calc_m_stride(m_dim);
        num_strips = (cols + 3) / 4;
        for (int s = 0; s < num_strips; s++) begin
            for (int r = 0; r < m_stride; r++) begin
                logic [7:0] b0, b1, b2, b3;
                if (r < m_dim) begin
                    b0 = ((s * 4 + 0) < cols) ? cpu_mat_i8[r * cols + s * 4 + 0] : 8'd0;
                    b1 = ((s * 4 + 1) < cols) ? cpu_mat_i8[r * cols + s * 4 + 1] : 8'd0;
                    b2 = ((s * 4 + 2) < cols) ? cpu_mat_i8[r * cols + s * 4 + 2] : 8'd0;
                    b3 = ((s * 4 + 3) < cols) ? cpu_mat_i8[r * cols + s * 4 + 3] : 8'd0;
                end else begin
                    b0 = 8'd0; b1 = 8'd0; b2 = 8'd0; b3 = 8'd0;
                end
                cpu_xfer_wbuf[s * m_stride + r] = {b3, b2, b1, b0};
            end
        end
        cpu_ram_write_words(dst_addr, num_strips * m_stride);
    endtask

    // Read System AXI4 RAM strip layout -> cpu_mat_i8 [m_dim, cols] over S0 bursts
    task automatic cpu_read_strips_from_ram(input logic [31:0] src_addr, input int m_dim, input int cols);
        int m_stride, num_strips;
        logic [31:0] w_val;
        m_stride   = calc_m_stride(m_dim);
        num_strips = (cols + 3) / 4;
        cpu_ram_read_words(src_addr, num_strips * m_stride);
        for (int s = 0; s < num_strips; s++) begin
            for (int r = 0; r < m_dim; r++) begin
                w_val = cpu_xfer_rbuf[s * m_stride + r];
                if ((s * 4 + 0) < cols) cpu_mat_i8[r * cols + s * 4 + 0] = $signed(w_val[7:0]);
                if ((s * 4 + 1) < cols) cpu_mat_i8[r * cols + s * 4 + 1] = $signed(w_val[15:8]);
                if ((s * 4 + 2) < cols) cpu_mat_i8[r * cols + s * 4 + 2] = $signed(w_val[23:16]);
                if ((s * 4 + 3) < cols) cpu_mat_i8[r * cols + s * 4 + 3] = $signed(w_val[31:24]);
            end
        end
    endtask

    // Lookup token embeddings from System RAM and initialize Q16 residual stream
    task automatic cpu_embed_tokens_to_residual(input int m_cur);
        for (int r = 0; r < m_cur; r++) begin
            int tid;
            tid = batch_tok_ids[r];
            cpu_ram_read_words(EMBED_BASE_ADDR + tid * 768, 192);
            for (int i = 0; i < 192; i++) begin
                logic signed [15:0] e0, e1;
                e0 = $signed(cpu_xfer_rbuf[i][15:0]);
                e1 = $signed(cpu_xfer_rbuf[i][31:16]);
                cpu_xfer_wbuf[2 * i + 0] = 32'(32'(e0) <<< 4);
                cpu_xfer_wbuf[2 * i + 1] = 32'(32'(e1) <<< 4);
            end
            cpu_ram_write_words(RESIDUAL_BASE + r * 1536, D_MODEL);
        end
    endtask

    // Integer RMSNorm (Q16 residual -> INT8 strips in ACT_XN_BASE)
    task automatic cpu_rms_norm_to_act_xn(input int m_cur, input logic [31:0] ln_w_addr);
        cpu_ram_read_words(ln_w_addr, D_MODEL);
        for (int c = 0; c < D_MODEL; c++) cpu_ln_w[c] = $signed(cpu_xfer_rbuf[c]);

        for (int r = 0; r < m_cur; r++) begin
            longint unsigned sum_sq, mean_sq, rms, u_den, u_half, u_num, u_quo;
            cpu_ram_read_words(RESIDUAL_BASE + r * 1536, D_MODEL);
            sum_sq = 64'd0;
            for (int c = 0; c < D_MODEL; c++) begin
                longint signed xs;
                cpu_res_row[c] = $signed(cpu_xfer_rbuf[c]);
                xs             = longint'(cpu_res_row[c]);
                sum_sq        += xs * xs;
            end
            mean_sq = (sum_sq / 64'd384) + 64'd4295;
            rms     = isqrt64(mean_sq);
            if (rms == 64'd0) rms = 64'd1;
            u_den   = rms << 14;
            u_half  = u_den >> 1;

            for (int c = 0; c < D_MODEL; c++) begin
                longint signed xs, num, q_val;
                xs  = longint'(cpu_res_row[c]);
                num = xs * longint'(cpu_ln_w[c]);
                if (num >= 0) begin
                    u_num = num;
                    u_quo = (u_num + u_half) / u_den;
                    q_val = u_quo;
                end else begin
                    u_num = -num;
                    u_quo = (u_num + u_half) / u_den;
                    q_val = -longint'(u_quo);
                end
                cpu_mat_i8[r * D_MODEL + c] = clamp_i8(q_val);
            end
        end
        cpu_write_strips_to_ram(ACT_XN_BASE, m_cur, D_MODEL);
    endtask

    // Apply Q15 RoPE & Maintain Persistent Pre-Packed K^T / V NPU Weight Tiles in System RAM
    // (Batched pack in Prefill; O(1) single-token incremental update in Decode!)
    task automatic cpu_process_qkv_and_kv_cache(input int layer_id, input int cur_len, input int m_cur);
        logic signed [15:0] cos_row [0:31];
        logic signed [15:0] sin_row [0:31];

        cpu_read_strips_from_ram(ACT_QKV_BASE, m_cur, D_QKV);
        for (int r = 0; r < m_cur; r++) begin
            int p_idx;
            p_idx = cur_len + r;
            cpu_ram_read_words(CPU_ROPE_BASE + p_idx * 128, 32);
            for (int i = 0; i < 32; i++) begin
                cos_row[i] = $signed(cpu_xfer_rbuf[i][15:0]);
                sin_row[i] = $signed(cpu_xfer_rbuf[i][31:16]);
            end

            // Apply RoPE to 6 Q heads
            for (int h = 0; h < N_HEADS; h++) begin
                for (int i = 0; i < 32; i++) begin
                    int x1, x2, r1, r2;
                    x1 = int'(cpu_mat_i8[r * D_QKV + h * 64 + i]);
                    x2 = int'(cpu_mat_i8[r * D_QKV + h * 64 + 32 + i]);
                    r1 = (x1 * int'(cos_row[i]) - x2 * int'(sin_row[i]) + 16384) >>> 15;
                    r2 = (x2 * int'(cos_row[i]) + x1 * int'(sin_row[i]) + 16384) >>> 15;
                    cpu_q_rope[r * D_MODEL + h * 64 + i]      = clamp_i8(longint'(r1));
                    cpu_q_rope[r * D_MODEL + h * 64 + 32 + i] = clamp_i8(longint'(r2));
                end
            end

            // Apply RoPE to 2 K heads and stage K/V rows
            for (int kv_h = 0; kv_h < N_KV; kv_h++) begin
                int stg_base;
                stg_base = (kv_h * MAX_SEQ + r) * 64;
                for (int i = 0; i < 32; i++) begin
                    int x1, x2, r1, r2;
                    x1 = int'(cpu_mat_i8[r * D_QKV + 384 + kv_h * 64 + i]);
                    x2 = int'(cpu_mat_i8[r * D_QKV + 384 + kv_h * 64 + 32 + i]);
                    r1 = (x1 * int'(cos_row[i]) - x2 * int'(sin_row[i]) + 16384) >>> 15;
                    r2 = (x2 * int'(cos_row[i]) + x1 * int'(sin_row[i]) + 16384) >>> 15;
                    cpu_k_stage[stg_base + i]      = clamp_i8(longint'(r1));
                    cpu_k_stage[stg_base + 32 + i] = clamp_i8(longint'(r2));
                end
                for (int d = 0; d < 64; d++) begin
                    cpu_v_stage[stg_base + d] = cpu_mat_i8[r * D_QKV + 512 + kv_h * 64 + d];
                end
            end
        end

        for (int kv_h = 0; kv_h < N_KV; kv_h++) begin
            int kv_slot, stg_h;
            logic [31:0] kt_slot_base, v_slot_base;
            kv_slot      = layer_id * N_KV + kv_h;
            stg_h        = kv_h * MAX_SEQ * 64;
            kt_slot_base = DYN_KT_CACHE_BASE + kv_slot * KV_SLOT_STRIDE;
            v_slot_base  = DYN_V_CACHE_BASE  + kv_slot * KV_SLOT_STRIDE;

            if (cur_len == 0 && m_cur > 1) begin
                // Prefill: Pack initial [64, m_cur] K^T (fixed 8-blk tiles) and [m_cur, 64] V once
                int num_tn_kt, num_passes_v, w_ptr;
                num_tn_kt = (m_cur + 63) / 64;
                w_ptr     = 0;
                for (int tn = 0; tn < num_tn_kt; tn++) begin
                    for (int p = 0; p < 8; p++) begin
                        for (int nb = 0; nb < 8; nb++) begin
                            for (int beat = 0; beat < 8; beat++) begin
                                int col_tok;
                                col_tok = tn * 64 + nb * 8 + (7 - beat);
                                for (int half = 0; half < 2; half++) begin
                                    logic [7:0] b0, b1, b2, b3;
                                    if (col_tok < m_cur) begin
                                        b0 = cpu_k_stage[stg_h + col_tok * 64 + p * 8 + half * 4 + 0];
                                        b1 = cpu_k_stage[stg_h + col_tok * 64 + p * 8 + half * 4 + 1];
                                        b2 = cpu_k_stage[stg_h + col_tok * 64 + p * 8 + half * 4 + 2];
                                        b3 = cpu_k_stage[stg_h + col_tok * 64 + p * 8 + half * 4 + 3];
                                    end else begin
                                        b0 = 8'd0; b1 = 8'd0; b2 = 8'd0; b3 = 8'd0;
                                    end
                                    cpu_xfer_wbuf[w_ptr + half * 8 + beat] = {b3, b2, b1, b0};
                                end
                            end
                            w_ptr += 16;
                        end
                    end
                end
                cpu_ram_write_words(kt_slot_base, w_ptr);

                num_passes_v = (m_cur + 7) / 8;
                w_ptr        = 0;
                for (int p = 0; p < num_passes_v; p++) begin
                    for (int nb = 0; nb < 8; nb++) begin
                        for (int beat = 0; beat < 8; beat++) begin
                            int col_d;
                            col_d = nb * 8 + (7 - beat);
                            for (int half = 0; half < 2; half++) begin
                                int r0, r1, r2, r3;
                                logic [7:0] b0, b1, b2, b3;
                                r0 = p * 8 + half * 4 + 0;
                                r1 = p * 8 + half * 4 + 1;
                                r2 = p * 8 + half * 4 + 2;
                                r3 = p * 8 + half * 4 + 3;
                                b0 = (r0 < m_cur) ? cpu_v_stage[stg_h + r0 * 64 + col_d] : 8'd0;
                                b1 = (r1 < m_cur) ? cpu_v_stage[stg_h + r1 * 64 + col_d] : 8'd0;
                                b2 = (r2 < m_cur) ? cpu_v_stage[stg_h + r2 * 64 + col_d] : 8'd0;
                                b3 = (r3 < m_cur) ? cpu_v_stage[stg_h + r3 * 64 + col_d] : 8'd0;
                                cpu_xfer_wbuf[w_ptr + half * 8 + beat] = {b3, b2, b1, b0};
                            end
                        end
                        w_ptr += 16;
                    end
                end
                cpu_ram_write_words(v_slot_base, w_ptr);
            end else begin
                // O(1) Incremental Decode Update for each appended token r = 0 .. m_cur-1
                for (int r = 0; r < m_cur; r++) begin
                    int p_idx, tn, nb, beat, p_v, half_v, byte_v;
                    logic [31:0] kt_tile_addr, v_pass_addr;

                    p_idx        = cur_len + r;
                    tn           = p_idx / 64;
                    nb           = (p_idx % 64) / 8;
                    beat         = 7 - (p_idx % 8);
                    kt_tile_addr = kt_slot_base + tn * 32'h1000;

                    if ((p_idx % 64) == 0) begin
                        for (int w = 0; w < 1024; w++) cpu_xfer_wbuf[w] = 32'd0;
                        cpu_ram_write_words(kt_tile_addr, 1024);
                    end

                    for (int p = 0; p < 8; p++) begin
                        int blk_word_off;
                        logic [31:0] lo_w, hi_w;
                        blk_word_off = (p * 8 + nb) * 16;
                        lo_w = {
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 3],
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 2],
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 1],
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 0]
                        };
                        hi_w = {
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 7],
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 6],
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 5],
                            cpu_k_stage[stg_h + r * 64 + p * 8 + 4]
                        };
                        cpu_axi_write_word(kt_tile_addr + ((blk_word_off + beat) << 2), lo_w);
                        cpu_axi_write_word(kt_tile_addr + ((blk_word_off + 8 + beat) << 2), hi_w);
                    end

                    p_v         = p_idx / 8;
                    half_v      = (p_idx % 8) / 4;
                    byte_v      = p_idx % 4;
                    v_pass_addr = v_slot_base + p_v * 32'd512;

                    if ((p_idx % 8) == 0) begin
                        for (int w = 0; w < 128; w++) cpu_xfer_wbuf[w] = 32'd0;
                    end else begin
                        cpu_ram_read_words(v_pass_addr, 128);
                        for (int w = 0; w < 128; w++) cpu_xfer_wbuf[w] = cpu_xfer_rbuf[w];
                    end

                    for (int nb_v = 0; nb_v < 8; nb_v++) begin
                        for (int beat_v = 0; beat_v < 8; beat_v++) begin
                            int col_d, w_idx;
                            col_d = nb_v * 8 + (7 - beat_v);
                            w_idx = nb_v * 16 + half_v * 8 + beat_v;
                            cpu_xfer_wbuf[w_idx][byte_v * 8 +: 8] = cpu_v_stage[stg_h + r * 64 + col_d];
                        end
                    end
                    cpu_ram_write_words(v_pass_addr, 128);
                end
            end
        end
    endtask

    // Integer Row-Max Softmax on NPU Causal Scores
    task automatic cpu_softmax_scores_to_prob(
        input int layer_id,
        input int head_id,
        input int m_cur,
        input int t_tot,
        input bit is_prefill
    );
        logic [31:0] exp_tbl [0:255];
        longint unsigned exps_row [0:MAX_SEQ-1];

        cpu_ram_read_words(CPU_EXP_BASE + (layer_id * N_HEADS + head_id) * 1024, 256);
        for (int i = 0; i < 256; i++) exp_tbl[i] = cpu_xfer_rbuf[i];

        cpu_read_strips_from_ram(ACT_SCORE_BASE, m_cur, t_tot);
        for (int r = 0; r < m_cur; r++) begin
            int max_col, rmax;
            longint unsigned esum;
            max_col = is_prefill ? r : (t_tot - 1);

            if (is_prefill) begin
                for (int c = r + 1; c < t_tot; c++) begin
                    if (cpu_mat_i8[r * t_tot + c] !== -8'sd128) begin
                        $fatal(1, "[CAUSAL MASK ERR] L%0d H%0d r=%0d c=%0d got %0d (expected -128)",
                               layer_id, head_id, r, c, cpu_mat_i8[r * t_tot + c]);
                    end
                end
            end

            rmax = -128;
            for (int c = 0; c <= max_col; c++) begin
                int sc_v;
                sc_v = int'(cpu_mat_i8[r * t_tot + c]);
                if (sc_v > rmax) rmax = sc_v;
            end

            esum = 64'd0;
            for (int c = 0; c <= max_col; c++) begin
                int diff;
                diff = rmax - int'(cpu_mat_i8[r * t_tot + c]);
                if (diff < 0)   diff = 0;
                if (diff > 255) diff = 255;
                exps_row[c] = longint'(exp_tbl[diff]);
                esum       += exps_row[c];
            end
            if (esum == 64'd0) esum = 64'd1;

            for (int c = 0; c < t_tot; c++) begin
                if (c <= max_col) begin
                    longint unsigned p_val;
                    p_val = (exps_row[c] * 64'd127 + (esum >> 1)) / esum;
                    cpu_mat_i8[r * t_tot + c] = (p_val > 64'd127) ? 8'sd127 : 8'(p_val);
                end else begin
                    cpu_mat_i8[r * t_tot + c] = 8'sd0;
                end
            end
        end
        cpu_write_strips_to_ram(ACT_PROB_BASE, m_cur, t_tot);
    endtask

    // Residual Accumulate: RESIDUAL += INT8_OUT * scale_q16
    task automatic cpu_residual_add(input logic [31:0] act_out_addr, input logic [31:0] scale_addr, input int m_cur);
        logic signed [31:0] scale_q16 [0:D_MODEL-1];
        cpu_ram_read_words(scale_addr, D_MODEL);
        for (int c = 0; c < D_MODEL; c++) scale_q16[c] = $signed(cpu_xfer_rbuf[c]);

        cpu_read_strips_from_ram(act_out_addr, m_cur, D_MODEL);
        for (int r = 0; r < m_cur; r++) begin
            cpu_ram_read_words(RESIDUAL_BASE + r * 1536, D_MODEL);
            for (int c = 0; c < D_MODEL; c++) begin
                int cur_x, upd;
                cur_x = $signed(cpu_xfer_rbuf[c]);
                upd   = int'(cpu_mat_i8[r * D_MODEL + c]) * int'(scale_q16[c]);
                cpu_xfer_wbuf[c] = 32'(cur_x + upd);
            end
            cpu_ram_write_words(RESIDUAL_BASE + r * 1536, D_MODEL);
        end
    endtask

    // Elementwise SwiGLU Product: ACT_GU_BASE = Requant(ACT_GATE_BASE * ACT_UP_BASE)
    task automatic cpu_swiglu_product(input int layer_id, input int m_cur);
        logic [31:0] gu_cfg [0:D_FFN-1];
        cpu_ram_read_words(CPU_PARAM_BASE + layer_id * LAYER_CPU_STRIDE + CPU_GUCFG_OFF, D_FFN);
        for (int c = 0; c < D_FFN; c++) gu_cfg[c] = cpu_xfer_rbuf[c];

        cpu_read_strips_from_ram(ACT_GATE_BASE, m_cur, D_FFN);
        for (int i = 0; i < m_cur * D_FFN; i++) cpu_mat2_i8[i] = cpu_mat_i8[i];

        cpu_read_strips_from_ram(ACT_UP_BASE, m_cur, D_FFN);
        for (int r = 0; r < m_cur; r++) begin
            for (int c = 0; c < D_FFN; c++) begin
                int m0, sh;
                longint signed prod, round_off, shifted;
                m0   = int'($signed(gu_cfg[c][15:0]));
                sh   = int'(gu_cfg[c][21:16]);
                prod = longint'(cpu_mat2_i8[r * D_FFN + c]) * longint'(cpu_mat_i8[r * D_FFN + c]) * longint'(m0);
                if (sh > 0) begin
                    round_off = (64'sd1 <<< (sh - 1)) - ((prod < 0) ? 64'sd1 : 64'sd0);
                    shifted   = (prod + round_off) >>> sh;
                end else begin
                    shifted   = prod;
                end
                cpu_mat_i8[r * D_FFN + c] = clamp_i8(shifted);
            end
        end
        cpu_write_strips_to_ram(ACT_GU_BASE, m_cur, D_FFN);
    endtask

    // Verify NPU strip buffer in System AXI4 RAM against Golden Reference
    task automatic verify_strip_tensor(
        input string       tag,
        input logic [31:0] ram_addr,
        input int          m_dim,
        input int          cols,
        input int          which_gold
    );
        int m_stride, num_strips, checked, errs;
        logic [31:0] got_w, exp_w;

        m_stride   = calc_m_stride(m_dim);
        num_strips = (cols + 3) / 4;
        checked    = 0;
        errs       = 0;

        cpu_ram_read_words(ram_addr, num_strips * m_stride);
        for (int s = 0; s < num_strips; s++) begin
            for (int r = 0; r < m_dim; r++) begin
                got_w = cpu_xfer_rbuf[s * m_stride + r];
                case (which_gold)
                    0: exp_w = gold_l0_qkv_mem[s * m_stride + r];
                    1: exp_w = gold_l0_down_mem[s * m_stride + r];
                    default: exp_w = gold_l7_down_mem[s * m_stride + r];
                endcase
                for (int b = 0; b < 4; b++) begin
                    if ((s * 4 + b) < cols) begin
                        logic signed [7:0] gb, eb;
                        gb = $signed(got_w[b*8 +: 8]);
                        eb = $signed(exp_w[b*8 +: 8]);
                        checked++;
                        if (gb !== eb) begin
                            if (errs < 5) begin
                                $display("  [MISMATCH %s] row=%0d col=%0d | Exp=%0d | Got=%0d",
                                         tag, r, s * 4 + b, eb, gb);
                            end
                            errs++;
                        end
                    end
                end
            end
        end
        $display("  -> [%s] %s: %0d/%0d bit-exact INT8 values matched (errors: %0d)",
                 (errs == 0) ? "PASS" : "FAIL", tag, checked - errs, checked, errs);
        if (errs != 0) $fatal(1, "%s bit-exact verification FAILED!", tag);
    endtask

    // Execute one full Llama Decoder Layer (Prefill M=prompt_len or Decode M=1)
    task automatic execute_decoder_layer(
        input int layer_id,
        input int cur_len,
        input int m_cur,
        input bit is_prefill
    );
        logic [31:0] w_lbase, q_lbase, cpu_lbase, lut_lbase;
        int t_tot;

        w_lbase   = WEIGHT_BASE_ADDR + layer_id * LAYER_W_STRIDE;
        q_lbase   = QUANT_BASE_ADDR  + layer_id * LAYER_Q_STRIDE;
        cpu_lbase = CPU_PARAM_BASE   + layer_id * LAYER_CPU_STRIDE;
        lut_lbase = LUT_BASE_ADDR    + layer_id * 32'h0000_0100;
        t_tot     = cur_len + m_cur;

        // Pre-Attention RMSNorm -> NPU Fused QKV GEMM [m_cur, 384] @ [384, 640]
        cpu_rms_norm_to_act_xn(m_cur, cpu_lbase + CPU_LN1_OFF);
        execute_xfmr_gemm(
            ACT_XN_BASE, w_lbase + W_QKV_OFF, ACT_QKV_BASE,
            BIAS_BASE_ADDR, q_lbase + Q_QKV_OFF, lut_lbase,
            m_cur, D_MODEL, D_QKV, 1'b0, 1'b0, 1'b0, 1'b0, 8192, 3 * 8192
        );
        if (is_prefill && layer_id == 0) begin
            verify_strip_tensor("Prefill_L0_QKV_640", ACT_QKV_BASE, m_cur, D_QKV, 0);
        end

        // Q15 RoPE & Direct Pre-Packed KV-Cache Update in System AXI4 RAM
        cpu_process_qkv_and_kv_cache(layer_id, cur_len, m_cur);

        // Multi-Head Grouped-Query Causal Attention (6 Q heads sharing 2 KV heads)
        for (int h = 0; h < N_HEADS; h++) begin
            int kv_h, kv_slot;
            logic [31:0] kt_w_addr, v_w_addr;
            kv_h      = h / 3;
            kv_slot   = layer_id * N_KV + kv_h;
            kt_w_addr = DYN_KT_CACHE_BASE + kv_slot * KV_SLOT_STRIDE;
            v_w_addr  = DYN_V_CACHE_BASE  + kv_slot * KV_SLOT_STRIDE;

            // Stage Q_h [m_cur, 64] into ACT_QH_BASE
            for (int r = 0; r < m_cur; r++) begin
                for (int d = 0; d < HEAD_DIM; d++) begin
                    cpu_mat_i8[r * HEAD_DIM + d] = cpu_q_rope[r * D_MODEL + h * HEAD_DIM + d];
                end
            end
            cpu_write_strips_to_ram(ACT_QH_BASE, m_cur, HEAD_DIM);

            // NPU Attention Scores: Q_h [m_cur, 64] @ K_kv^T [64, t_tot] (Hardware Causal Mask in Prefill)
            execute_xfmr_gemm(
                ACT_QH_BASE, kt_w_addr, ACT_SCORE_BASE,
                BIAS_BASE_ADDR, q_lbase + Q_SC_OFF_BASE + h * 32'h0300, lut_lbase,
                m_cur, HEAD_DIM, t_tot, 1'b0, is_prefill, 1'b0, 1'b1, 0, 32'h1000
            );

            // Integer Row-Max Softmax -> NPU Context Aggregation: P_h [m_cur, t_tot] @ V_kv [t_tot, 64]
            cpu_softmax_scores_to_prob(layer_id, h, m_cur, t_tot, is_prefill);
            execute_xfmr_gemm(
                ACT_PROB_BASE, v_w_addr, ACT_CTXH_BASE,
                BIAS_BASE_ADDR, q_lbase + Q_PV_OFF_BASE + h * 32'h0100, lut_lbase,
                m_cur, t_tot, HEAD_DIM, 1'b0, 1'b0, 1'b0, 1'b0, 32'h2000, 0
            );

            // Copy head context strips directly into concatenated ACT_CTX_BASE [m_cur, 384]
            begin
                int m_stride_c;
                m_stride_c = calc_m_stride(m_cur);
                cpu_ram_read_words(ACT_CTXH_BASE, 16 * m_stride_c);
                for (int w = 0; w < 16 * m_stride_c; w++) cpu_xfer_wbuf[w] = cpu_xfer_rbuf[w];
                cpu_ram_write_words(ACT_CTX_BASE + h * 16 * m_stride_c * 4, 16 * m_stride_c);
            end
        end

        // NPU Output Projection [m_cur, 384] @ [384, 384] + Q16 Residual Add
        execute_xfmr_gemm(
            ACT_CTX_BASE, w_lbase + W_O_OFF, ACT_O_BASE,
            BIAS_BASE_ADDR, q_lbase + Q_O_OFF, lut_lbase,
            m_cur, D_MODEL, D_MODEL, 1'b0, 1'b0, 1'b0, 1'b0, 8192, 3 * 8192
        );
        cpu_residual_add(ACT_O_BASE, cpu_lbase + CPU_OSCALE_OFF, m_cur);

        // Post-Attention RMSNorm -> NPU SwiGLU Gate + Bank B SiLU LUT [m_cur, 384] @ [384, 1024]
        cpu_rms_norm_to_act_xn(m_cur, cpu_lbase + CPU_LN2_OFF);
        execute_xfmr_gemm(
            ACT_XN_BASE, w_lbase + W_GATE_OFF, ACT_GATE_BASE,
            BIAS_BASE_ADDR, q_lbase + Q_GATE_OFF, lut_lbase,
            m_cur, D_MODEL, D_FFN, 1'b1, 1'b0, 1'b0, 1'b0, 8192, 3 * 8192
        );

        // NPU SwiGLU Up Projection [m_cur, 384] @ [384, 1024] (Reuses ACT_XN_BASE already pinned in SRAM when m_cur<=4!)
        execute_xfmr_gemm(
            ACT_XN_BASE, w_lbase + W_UP_OFF, ACT_UP_BASE,
            BIAS_BASE_ADDR, q_lbase + Q_UP_OFF, lut_lbase,
            m_cur, D_MODEL, D_FFN, 1'b0, 1'b0, (m_cur <= 4), 1'b0, 8192, 3 * 8192
        );
        cpu_swiglu_product(layer_id, m_cur);

        // NPU SwiGLU Down Projection [m_cur, 1024] @ [1024, 384]
        execute_xfmr_gemm(
            ACT_GU_BASE, w_lbase + W_DOWN_OFF, ACT_DOWN_BASE,
            BIAS_BASE_ADDR, q_lbase + Q_DOWN_OFF, lut_lbase,
            m_cur, D_FFN, D_MODEL, 1'b0, 1'b0, 1'b0, 1'b0, 8192, 8 * 8192
        );
        if (is_prefill && layer_id == 0) begin
            verify_strip_tensor("Prefill_L0_SwiGLU_Down_384", ACT_DOWN_BASE, m_cur, D_MODEL, 1);
        end
        if (is_prefill && layer_id == (NUM_LAYERS - 1)) begin
            verify_strip_tensor("Prefill_L7_SwiGLU_Down_384", ACT_DOWN_BASE, m_cur, D_MODEL, 2);
        end
        cpu_residual_add(ACT_DOWN_BASE, cpu_lbase + CPU_DSCALE_OFF, m_cur);
        if (is_prefill) begin
            $display("  -> [DONE] Prefill Decoder Layer %0d/%0d (%0d tokens, GQA 6Q/2KV + SwiGLU 1024)",
                     layer_id + 1, NUM_LAYERS, m_cur);
        end
    endtask

    task automatic resolve_mem_dir(input string sample_file, output string mem_dir);
        int fd;
        int found;
        found = 0;

        if ($value$plusargs("MEM_DIR=%s", mem_dir)) begin
            if (mem_dir.len() > 0 && mem_dir[mem_dir.len()-1] != "/" && mem_dir[mem_dir.len()-1] != "\\")
                mem_dir = $sformatf("%s/", mem_dir);
            fd = $fopen($sformatf("%s%s", mem_dir, sample_file), "r");
            if (fd != 0) begin
                $fclose(fd);
                found = 1;
            end else begin
                fd = $fopen($sformatf("%sgpt_chat/%s", mem_dir, sample_file), "r");
                if (fd != 0) begin
                    $fclose(fd);
                    mem_dir = $sformatf("%sgpt_chat/", mem_dir);
                    found = 1;
                end
            end
        end

        if (!found) begin
            mem_dir = "TEST/GoldenReference/gpt_chat/";
            fd = $fopen($sformatf("%s%s", mem_dir, sample_file), "r");
            if (fd != 0) begin $fclose(fd); found = 1; end
        end

        if (!found) begin
            $fatal(1, "Required Pretrained LLM vector file '%s' was NOT found!", sample_file);
        end
    endtask

    `include "load_fabric_bitstream.svh"

    // =========================================================================
    // Main Pretrained 15.7M LLM Chatbot Execution & Bit-Exact Verification
    // =========================================================================
    int generated_history [0:MAX_SEQ-1];
    logic signed [7:0] cur_logits_i8 [0:VOCAB_SIZE-1];
    logic signed [7:0] smoke_lm_in   [0:D_MODEL-1];

    initial begin
        string mem_dir;
        int prompt_len, gold_gen_len, max_new_tokens, cur_len, actual_gen_cnt;

        $display("\n=========================================================================================");
        $display("   CrocoScale SoC -- PRETRAINED 15.7M LLM CHATBOT SUITE (VEYRA2-MANGO-15M-INSTRUCT, W8A8)");
        $display("=========================================================================================");

        resolve_mem_dir("gpt_meta.mem", mem_dir);
        $display("[INFO] Resolved Pretrained LLM vector directory: '%s'", mem_dir);

        $readmemh({mem_dir, "gpt_meta.mem"},                gpt_meta_mem);
        $readmemh({mem_dir, "gpt_prompt_axi.mem"},          gpt_prompt_mem);
        $readmemh({mem_dir, "gpt_vocab_ascii.mem"},         gpt_vocab_mem);
        $readmemh({mem_dir, "gpt_bias_axi.mem"},            gpt_bias_mem);
        $readmemh({mem_dir, "gpt_lut_axi.mem"},             gpt_lut_mem);
        $readmemh({mem_dir, "gpt_quant_axi.mem"},           gpt_quant_mem);
        $readmemh({mem_dir, "gpt_weights_axi.mem"},         gpt_weights_mem);
        $readmemh({mem_dir, "gpt_embed_axi.mem"},           gpt_embed_mem);
        $readmemh({mem_dir, "gpt_cpu_params_axi.mem"},      gpt_cpu_params_mem);

        $readmemh({mem_dir, "gpt_gold_prefill_l0_qkv.mem"}, gold_l0_qkv_mem);
        $readmemh({mem_dir, "gpt_gold_prefill_l0_down.mem"},gold_l0_down_mem);
        $readmemh({mem_dir, "gpt_gold_prefill_l7_down.mem"},gold_l7_down_mem);
        $readmemh({mem_dir, "gpt_gold_step_logits.mem"},    gold_logits_mem);
        $readmemh({mem_dir, "gpt_gold_gen_tokens.mem"},     gold_gen_toks_mem);

        prompt_len   = int'(gpt_meta_mem[0]);
        gold_gen_len = int'(gpt_meta_mem[1]);

        max_new_tokens = gold_gen_len;
        if ($value$plusargs("MAX_NEW_TOKENS=%d", max_new_tokens)) begin
            if (max_new_tokens > gold_gen_len) max_new_tokens = gold_gen_len;
        end

        smoke_layers = 0;
        if ($value$plusargs("SMOKE_LAYERS=%d", smoke_layers)) begin
            $display("[MODE] Fast RTL Smoke + Decode Roofline Benchmark Enabled (+SMOKE_LAYERS=%0d)", smoke_layers);
        end

        rst_n          = 1'b0;
        telemetry_en   = 1'b0;
        telemetry_clr  = 1'b0;
        #1;
        tb_axi_awid    = 8'd0;
        tb_axi_awaddr  = 32'd0;
        tb_axi_awlen   = 8'd0;
        tb_axi_awsize  = 3'd2;
        tb_axi_awburst = 2'b01;
        tb_axi_awlock  = 1'b0;
        tb_axi_awcache = 4'd0;
        tb_axi_awprot  = 3'd0;
        tb_axi_awvalid = 1'b0;
        tb_axi_wdata   = 32'd0;
        tb_axi_wstrb   = 4'd0;
        tb_axi_wlast   = 1'b0;
        tb_axi_wvalid  = 1'b0;
        tb_axi_bready  = 1'b0;
        tb_axi_arid    = 8'd0;
        tb_axi_araddr  = 32'd0;
        tb_axi_arlen   = 8'd0;
        tb_axi_arsize  = 3'd2;
        tb_axi_arburst = 2'b01;
        tb_axi_arlock  = 1'b0;
        tb_axi_arcache = 4'd0;
        tb_axi_arprot  = 3'd0;
        tb_axi_arvalid = 1'b0;
        tb_axi_rready  = 1'b0;

        repeat (10) @(negedge clk);
        rst_n = 1'b1;
        repeat (10) @(negedge clk);

        if (FABRIC_SIM) begin
            cpu_load_fabric_bitstream(BITSTREAM_HEX);
        end
        // Un-decouple Slot 0 & enable user IRQs via Global eFPGA Manager
        cpu_axi_write_word(MGR_BASE_ADDR + MGR_SLOT0_CTRL, 32'h0000_0004);
        repeat (4) @(negedge clk);

        $write("\n--- [PROMPT] ChatML Context (%0d BPE tokens) ---\n", prompt_len);
        for (int p = 0; p < prompt_len; p++) begin
            print_token_ascii(int'(gpt_prompt_mem[p]));
        end
        $write("\n------------------------------------------------\n");

        $display("\n--- [INIT] Uploading Pretrained Veyra2-Mango-15M Model (< 24 MB) via S0 AXI4 Bursts ---");
        cpu_upload_model_to_ram(smoke_layers > 0, prompt_len);
        $display("  -> [OK] Model weights, embeddings, SiLU LUTs, quantizer & integer tables uploaded.");

        if (smoke_layers > 0) begin
            longint unsigned l0_dec_tot, l0_dec_npu, lm_tot, lm_npu, proj_tok_tot, proj_tok_npu;
            int lm_errs;

            // --- Part A: Layer-0 Batched Causal Prefill (M = prompt_len) ---
            reset_telemetry_window();
            for (int p = 0; p < prompt_len; p++) batch_tok_ids[p] = int'(gpt_prompt_mem[p]);
            cpu_embed_tokens_to_residual(prompt_len);
            for (int l = 0; l < smoke_layers; l++) begin
                execute_decoder_layer(l, 0, prompt_len, 1'b1);
            end
            telemetry_en = 1'b0;
            print_phase_telemetry("SMOKE PART A -- LAYER-0 CAUSAL PREFILL (91 TOKENS, GQA + SWIGLU)", 1'b0);

            // --- Part B: M=1 Single-Token KV-Cached Decode (1x Layer + 8,192-Vocab LM-Head) ---
            reset_telemetry_window();
            batch_tok_ids[0] = int'(gold_gen_toks_mem[0]);
            cpu_embed_tokens_to_residual(1);
            execute_decoder_layer(0, prompt_len, 1, 1'b0);
            l0_dec_tot = total_cycles;
            l0_dec_npu = npu_busy_cycles;

            cpu_rms_norm_to_act_xn(1, CPU_LNF_BASE);
            for (int c = 0; c < D_MODEL; c++) smoke_lm_in[c] = cpu_mat_i8[c];

            execute_xfmr_gemm(
                ACT_XN_BASE, LM_HEAD_W_BASE, ACT_LOGITS_BASE,
                BIAS_BASE_ADDR, LM_HEAD_Q_BASE, LUT_BASE_ADDR,
                1, D_MODEL, VOCAB_SIZE, 1'b0, 1'b0, 1'b0, 1'b0, 8192, 3 * 8192
            );

            lm_errs = 0;
            for (int s = 0; s < 2048; s++) begin
                logic [31:0] got_lw;
                cpu_axi_read_word(ACT_LOGITS_BASE + (s << 7), got_lw);
                for (int b = 0; b < 4; b++) begin
                    cur_logits_i8[s * 4 + b] = $signed(got_lw[b*8 +: 8]);
                end
            end
            telemetry_en = 1'b0;

            lm_tot = total_cycles - l0_dec_tot;
            lm_npu = npu_busy_cycles - l0_dec_npu;

            // Bit-exact verification of all 8,192 M=1 LM-Head logits
            for (int v = 0; v < VOCAB_SIZE; v++) begin
                int tn, nb, beat, q_idx, m0, sh, zp;
                logic [31:0] qw;
                longint signed acc, prod, rnd, shifted;
                logic signed [7:0] exp_l;

                tn   = v / 64;
                nb   = (v % 64) / 8;
                beat = 7 - (v % 8);
                acc  = 64'sd0;
                for (int k = 0; k < D_MODEL; k++) begin
                    int p_all, half, b_lane, w_idx;
                    logic signed [7:0] wb;
                    p_all  = k / 8;
                    half   = (k % 8) / 4;
                    b_lane = k % 4;
                    w_idx  = 3145728 + (((tn * 48 + p_all) * 8 + nb) * 16) + half * 8 + beat;
                    wb     = $signed(gpt_weights_mem[w_idx][b_lane*8 +: 8]);
                    acc   += longint'(smoke_lm_in[k]) * longint'(wb);
                end
                q_idx = 40960 + (v / 8) * 8 + (7 - (v % 8));
                qw    = gpt_quant_mem[q_idx];
                m0    = int'($signed(qw[15:0]));
                sh    = int'(qw[21:16]);
                zp    = int'($signed(qw[29:22]));
                prod  = acc * longint'(m0);
                if (sh > 0) begin
                    rnd     = (64'sd1 <<< (sh - 1)) - ((prod < 0) ? 64'sd1 : 64'sd0);
                    shifted = (prod + rnd) >>> sh;
                end else begin
                    shifted = prod;
                end
                exp_l = clamp_i8(shifted + longint'(zp));
                if (cur_logits_i8[v] !== exp_l) begin
                    if (lm_errs < 5) begin
                        $display("  [SMOKE LM_HEAD MISMATCH v=%0d] Exp=%0d Got=%0d", v, exp_l, cur_logits_i8[v]);
                    end
                    lm_errs++;
                end
            end
            $display("\n  -> [PASS] M=1 Single-Call LM-Head (1x384x8192, S=16, A-Pinned x128): %0d/8192 bit-exact (errors: %0d)",
                     8192 - lm_errs, lm_errs);
            if (lm_errs != 0) $fatal(1, "M=1 LM-Head bit-exact verification FAILED!");

            print_phase_telemetry("SMOKE PART B -- M=1 DECODE (1x DECODER LAYER + 8192-VOCAB LM-HEAD)", 1'b1);

            proj_tok_tot = 8 * l0_dec_tot + lm_tot;
            proj_tok_npu = 8 * l0_dec_npu + lm_npu;
            $display("\n  [PROJECTED FULL 8-LAYER + LM-HEAD TOKEN GENERATION (FROM MEASURED RTL CYCLES)]");
            $display("    * 1x Decoder Layer (M=1) : %9d cyc (NPU: %9d cyc)", l0_dec_tot, l0_dec_npu);
            $display("    * 1x LM-Head 8192  (M=1) : %9d cyc (NPU: %9d cyc)", lm_tot,     lm_npu);
            $display("    * Full Token (8L + Head) : %9d cyc (NPU: %9d cyc = %5.1f%% of 3.93M-cyc AXI Roofline!)",
                     proj_tok_tot, proj_tok_npu, 100.0 * (15735168.0 / 4.0) / real'(proj_tok_npu));
            $display("    * Live Streaming Speed   : %.2f tok/s @ 10 MHz | %.2f tok/s @ 40 MHz Turbo | %.1f tok/s @ 100 MHz ASIC",
                     10_000_000.0 / real'(proj_tok_tot),
                     40_000_000.0 / real'(proj_tok_tot),
                     100_000_000.0 / real'(proj_tok_tot));

            $display("\n >>> PRETRAINED 15.7M LLM PREFILL + M=1 DECODE SMOKE VERIFICATION PASSED 100%% BIT-EXACT! <<< \n");
            $finish;
        end

        // Full Autoregressive Two-Phase Chatbot Inference (8 Layers + 8,192-Vocab LM-Head)
        cur_len        = 0;
        actual_gen_cnt = 0;

        begin
            bit stop_gen;
            stop_gen = 1'b0;
            for (int step = 0; step < max_new_tokens && !stop_gen; step++) begin
                int m_cur, logit_errs, best_tid, best_score;
                bit is_prefill;

                is_prefill = (step == 0);
                if (is_prefill) begin
                    reset_telemetry_window();
                    m_cur = prompt_len;
                    for (int p = 0; p < prompt_len; p++) batch_tok_ids[p] = int'(gpt_prompt_mem[p]);
                    $display("\n--- [PHASE 1: BATCHED CAUSAL PREFILL] Processing %0d Prompt Tokens Across All 8 Layers ---", m_cur);
                end else begin
                    if (step == 1) begin
                        reset_telemetry_window();
                    end
                    m_cur            = 1;
                    batch_tok_ids[0] = generated_history[step - 1];
                end

                cpu_embed_tokens_to_residual(m_cur);
                for (int l = 0; l < NUM_LAYERS; l++) begin
                    execute_decoder_layer(l, cur_len, m_cur, is_prefill);
                end
                cur_len += m_cur;

                // Final RMSNorm on last row -> NPU 8,192-Vocabulary LM-Head GEMM [1, 384] @ [384, 8192]
                if (m_cur > 1) begin
                    cpu_ram_read_words(RESIDUAL_BASE + (m_cur - 1) * 1536, D_MODEL);
                    for (int c = 0; c < D_MODEL; c++) cpu_xfer_wbuf[c] = cpu_xfer_rbuf[c];
                    cpu_ram_write_words(RESIDUAL_BASE, D_MODEL);
                end
                cpu_rms_norm_to_act_xn(1, CPU_LNF_BASE);
                execute_xfmr_gemm(
                    ACT_XN_BASE, LM_HEAD_W_BASE, ACT_LOGITS_BASE,
                    BIAS_BASE_ADDR, LM_HEAD_Q_BASE, LUT_BASE_ADDR,
                    1, D_MODEL, VOCAB_SIZE, 1'b0, 1'b0, 1'b0, 1'b0, 8192, 3 * 8192
                );

                // Read back all 8,192 INT8 logits over S0 AXI4 (row 0 of each 32-word strip) & verify bit-exact
                logit_errs = 0;
                for (int s = 0; s < 2048; s++) begin
                    logic [31:0] got_lw, exp_lw;
                    cpu_axi_read_word(ACT_LOGITS_BASE + (s << 7), got_lw);
                    exp_lw = gold_logits_mem[step * 2048 + s];
                    hw_last_logits_dump[s] = got_lw;
                    for (int b = 0; b < 4; b++) begin
                        logic signed [7:0] gl, el;
                        gl = $signed(got_lw[b*8 +: 8]);
                        el = $signed(exp_lw[b*8 +: 8]);
                        cur_logits_i8[s * 4 + b] = gl;
                        if (gl !== el) begin
                            if (logit_errs < 5) begin
                                $display("  [LOGIT MISMATCH step=%0d vocab=%0d] Exp=%0d Got=%0d",
                                         step, s * 4 + b, el, gl);
                            end
                            logit_errs++;
                        end
                    end
                end
                if (logit_errs != 0) begin
                    $fatal(1, "Step %0d LM-Head 8,192-logit verification FAILED with %0d mismatches!", step, logit_errs);
                end

                // Deterministic integer repetition penalty & greedy argmax matching Python reference
                best_tid   = 0;
                best_score = -2147483647;
                for (int v = 0; v < VOCAB_SIZE; v++) begin
                    bit seen;
                    int raw_l, adj_score;
                    seen = 1'b0;
                    for (int g = 0; g < actual_gen_cnt; g++) begin
                        if (generated_history[g] == v) seen = 1'b1;
                    end
                    raw_l = int'(cur_logits_i8[v]);
                    if (!seen) begin
                        adj_score = raw_l * 72;
                    end else begin
                        adj_score = (raw_l > 0) ? (raw_l * 64) : (raw_l * 81);
                    end
                    if (adj_score > best_score) begin
                        best_score = adj_score;
                        best_tid   = v;
                    end
                end

                if (best_tid !== int'(gold_gen_toks_mem[step])) begin
                    $fatal(1, "Step %0d Token ID mismatch: Expected %0d, Got %0d!",
                           step, int'(gold_gen_toks_mem[step]), best_tid);
                end

                generated_history[actual_gen_cnt] = best_tid;
                actual_gen_cnt++;

                if (step == 0) begin
                    telemetry_en = 1'b0;
                    print_phase_telemetry("PHASE 1 TELEMETRY -- 8-LAYER BATCHED CAUSAL PREFILL + LM-HEAD", 1'b0);
                    $display("  -> [PASS] Step 0 Prefill + 8,192-Vocab LM-Head Bit-Exact! Streaming Assistant Reply:");
                    $write("\n  [CROCO-BOT] : ");
                end
                if (best_tid != 0 && best_tid != 2) begin
                    print_token_ascii(best_tid);
                end else begin
                    $write(" <|im_end|>\n");
                    stop_gen = 1'b1;
                end
            end
        end
        $write("\n");
        telemetry_en = 1'b0;

        if (actual_gen_cnt > 1) begin
            print_phase_telemetry($sformatf("PHASE 2 TELEMETRY -- %0d AUTOREGRESSIVE DECODE STEPS (M=1)", actual_gen_cnt - 1), 1'b1);
        end

        // Dump hardware-generated token IDs & final-step logits for Step 3 dashboard renderer
        for (int i = 0; i <= MAX_SEQ; i++) hw_gen_toks_dump[i] = 32'd0;
        hw_gen_toks_dump[0] = 32'(actual_gen_cnt);
        for (int i = 0; i < actual_gen_cnt; i++) hw_gen_toks_dump[i + 1] = 32'(generated_history[i]);
        $writememh({mem_dir, "gpt_hw_gen_tokens.mem"}, hw_gen_toks_dump);
        $writememh({mem_dir, "gpt_hw_last_logits_axi.mem"}, hw_last_logits_dump);

        $display("\n >>> ALL %0d GENERATED TOKENS & 8,192-VOCAB LOGITS 100%% BIT-EXACT! <<< \n", actual_gen_cnt);
        $finish;
    end

endmodule
