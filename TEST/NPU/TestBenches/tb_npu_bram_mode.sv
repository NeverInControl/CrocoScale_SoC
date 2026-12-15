// =============================================================================
// File: TEST/NPU/TestBenches/tb_npu_bram_mode.sv
// Module: tb_npu_bram_mode
// Project: CrocoScale SoC -- NPU SRAMs as General-Purpose Fabric BlockRAMs TB
//
// Description:
//   Verifies using all 24 NPU SRAM banks (8x 1024x8 Activation SRAMs and
//   16x 512x32 PSUM SRAMs = 40 KB total) purely as general-purpose eFPGA
//   BlockRAMs while the systolic engine remains permanently powered down
//   (array_en = 0, psum_systolic_en = 0, psum_skew_en = 0, clk_compute flat):
//     - 1P Activation SRAMs: full 8 x 1024B read/write sweep, per-bank re=0
//       output-hold while addresses change, and read suppression during writes.
//     - 2P Activation SRAMs (ACT_DUAL_PORT=1, native 512x8 1R1W): full
//       unrestricted simultaneous 1R1W sweep across all 512 addresses, plus
//       re=0 Port-A output freeze while Port B overwrites the same address.
//     - 16x 512x32 PSUM SRAMs across psum_rdata_mode 00 (independent North
//       Bank A & South Bank B simultaneous R/W + smart bank-select re decode),
//       01 (64-bit Dual-Read A while writing Bank B), and 10 (64-bit Dual-Read
//       B while writing Bank A).
//     - End-to-end BlockRAM operation through efpga_boundary_harness covering
//       registered (+2-cycle), bypassed (+1-cycle), READ_LOCK (STATIC_RE=10),
//       ALWAYS_RE (STATIC_RE=11), and WRITE_LOCK bitstream configurations.
// =============================================================================

`timescale 1ns / 1ps

module tb_npu_bram_mode;

    localparam int ARRAY_HEIGHT     = 8;
    localparam int ARRAY_WIDTH      = 8;
    localparam int ACTIVATION_WIDTH = 8;
    localparam int WEIGHT_WIDTH     = 8;
    localparam int PSUM_WIDTH       = 32;
    localparam int SCALE_WIDTH      = 16;
    localparam int PSUM_WORDS       = 512;
    localparam int ACT_WORDS_1P     = 1024;
    localparam int ACT_WORDS_2P     = 512;

    logic clk;
    logic rst_n;
    initial clk = 1'b0;
    always #5 clk = ~clk;

    // =========================================================================
    // DUT 1: 1P Activation + 16x PSUM npu_wrapper (Systolic Permanently Off)
    // =========================================================================
    logic [1:0]             b1_rmode;
    logic [8:0]             b1_pa_addr, b1_pb_addr;
    logic [7:0]             b1_pa_we,   b1_pb_we;
    logic                   b1_pa_re,   b1_pb_re;
    logic signed [31:0]     b1_pa_wdata, b1_pb_wdata;
    logic [2:0]             b1_pa_rsel,  b1_pb_rsel;
    wire  signed [31:0]     b1_pa_rdata, b1_pb_rdata;
    logic [7:0]             b1_act_we,   b1_act_re;
    logic [7:0][9:0]        b1_act_addr;
    logic signed [7:0][7:0] b1_act_wdata;
    wire  signed [7:0][7:0] b1_act_rdata;

    npu_wrapper #(
        .ENABLE_INT4_MAC(1'b1),
        .ACT_DUAL_PORT  (1'b0)
    ) u_bram_1p (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .array_en            (1'b0),
        .psum_systolic_en    (1'b0),
        .psum_lut_en         (1'b0),
        .act_unsigned        (1'b0),
        .weight_unsigned     (1'b0),
        .act_int4_en         (1'b0),
        .psum_in_shift       (2'b00),
        .psum_rdata_mode     (b1_rmode),
        .crossbar_sel        ('0),
        .weight_shift_in     ('0),
        .weight_shift_en     (8'h00),
        .swap_weights        (1'b0),
        .quant_shift_in      (30'd0),
        .quant_shift_en      (1'b0),
        .psum_skew_en        (1'b0),
        .compute_bank_swap   (1'b0),
        .psum_A_addr         (b1_pa_addr),
        .psum_A_we           (b1_pa_we),
        .psum_A_re           (b1_pa_re),
        .psum_A_wdata        (b1_pa_wdata),
        .psum_A_read_bank_sel(b1_pa_rsel),
        .psum_A_rdata        (b1_pa_rdata),
        .psum_B_addr         (b1_pb_addr),
        .psum_B_we           (b1_pb_we),
        .psum_B_re           (b1_pb_re),
        .psum_B_wdata        (b1_pb_wdata),
        .psum_B_read_bank_sel(b1_pb_rsel),
        .psum_B_rdata        (b1_pb_rdata),
        .ext_act_sram_we     (b1_act_we),
        .ext_act_sram_re     (b1_act_re),
        .ext_act_sram_addr   (b1_act_addr),
        .ext_act_sram_waddr  ('0),
        .ext_act_sram_wdata  (b1_act_wdata),
        .act_sram_rdata      (b1_act_rdata)
    );

    // =========================================================================
    // DUT 2: 2P Activation npu_wrapper (ACT_DUAL_PORT = 1, 8 x 512x8 1R1W)
    // =========================================================================
    logic [7:0]             b2_act_we,   b2_act_re;
    logic [7:0][8:0]        b2_act_raddr, b2_act_waddr;
    logic signed [7:0][7:0] b2_act_wdata;
    wire  signed [7:0][7:0] b2_act_rdata;

    npu_wrapper #(
        .ENABLE_INT4_MAC(1'b0),
        .ACT_DUAL_PORT  (1'b1)
    ) u_bram_2p (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .array_en            (1'b0),
        .psum_systolic_en    (1'b0),
        .psum_lut_en         (1'b0),
        .act_unsigned        (1'b0),
        .weight_unsigned     (1'b0),
        .act_int4_en         (1'b0),
        .psum_in_shift       (2'b00),
        .psum_rdata_mode     (2'b00),
        .crossbar_sel        ('0),
        .weight_shift_in     ('0),
        .weight_shift_en     (8'h00),
        .swap_weights        (1'b0),
        .quant_shift_in      (30'd0),
        .quant_shift_en      (1'b0),
        .psum_skew_en        (1'b0),
        .compute_bank_swap   (1'b0),
        .psum_A_addr         (9'd0),
        .psum_A_we           (8'h00),
        .psum_A_re           (1'b0),
        .psum_A_wdata        (32'sd0),
        .psum_A_read_bank_sel(3'd0),
        .psum_A_rdata        (),
        .psum_B_addr         (9'd0),
        .psum_B_we           (8'h00),
        .psum_B_re           (1'b0),
        .psum_B_wdata        (32'sd0),
        .psum_B_read_bank_sel(3'd0),
        .psum_B_rdata        (),
        .ext_act_sram_we     (b2_act_we),
        .ext_act_sram_re     (b2_act_re),
        .ext_act_sram_addr   (b2_act_raddr),
        .ext_act_sram_waddr  (b2_act_waddr),
        .ext_act_sram_wdata  (b2_act_wdata),
        .act_sram_rdata      (b2_act_rdata)
    );

    // =========================================================================
    // DUT 3: Harness + npu_wrapper for End-to-End BEL STATIC_RE & Lock Tests
    //   - Slices 0..1: Default-0 (registered, dynamic RE, unlocked)
    //   - Slices 2..3: BYPASS_IN/OUT_REG=1, dynamic RE
    //   - Slices 4..5: BYPASS_IN/OUT_REG=1, READ_LOCK  (STATIC_RE_EN=1, STATIC_RE_VAL=0)
    //   - Slices 6..7: BYPASS_IN/OUT_REG=1, ALWAYS_RE  (STATIC_RE_EN=1, STATIC_RE_VAL=1)
    //   - Accum A:     BYPASS_IN/OUT_REG=1, READ_LOCK  (STATIC_RE_EN=1, STATIC_RE_VAL=0)
    //   - Accum B:     BYPASS_IN/OUT_REG=1, ALWAYS_RE  (STATIC_RE_EN=1, STATIC_RE_VAL=1), WRITE_LOCK=8'hF0
    // =========================================================================
    localparam bit [10:0] SLICE_CFG_DEFAULT   = 11'b00_0_0000_0000;
    localparam bit [10:0] SLICE_CFG_BYPASS    = 11'b00_1_1000_0000;
    localparam bit [10:0] SLICE_CFG_READ_LOCK = 11'b01_1_1000_0000;
    localparam bit [10:0] SLICE_CFG_ALWAYS_RE = 11'b11_1_1000_0000;

    localparam bit [87:0] MIXED_SLICE_CFG = {
        {2{SLICE_CFG_ALWAYS_RE}},
        {2{SLICE_CFG_READ_LOCK}},
        {2{SLICE_CFG_BYPASS}},
        {2{SLICE_CFG_DEFAULT}}
    };

    logic        [7:0]       hf_act_we, hf_act_re;
    logic        [7:0][9:0]  hf_act_addr;
    logic        [7:0][7:0]  hf_act_wdata;
    wire         [7:0][7:0]  hf_act_rdata;
    logic        [8:0]       hf_pa_addr, hf_pb_addr;
    logic        [7:0]       hf_pa_we,   hf_pb_we;
    logic                    hf_pa_re,   hf_pb_re;
    logic signed [31:0]      hf_pa_wdata, hf_pb_wdata;
    logic        [2:0]       hf_pa_rsel,  hf_pb_rsel;
    wire  signed [31:0]      hf_pa_rdata, hf_pb_rdata;

    wire  [7:0]              hn_act_clk, hn_act_we, hn_act_re;
    wire  [7:0][9:0]         hn_act_addr, hn_act_waddr;
    wire  [7:0][7:0]         hn_act_wdata, hn_act_rdata;
    wire  [8:0]              hn_pa_addr, hn_pb_addr;
    wire  [7:0]              hn_pa_we,   hn_pb_we;
    wire                     hn_pa_re,   hn_pb_re;
    wire  signed [31:0]      hn_pa_wdata, hn_pb_wdata, hn_pa_rdata, hn_pb_rdata;
    wire  [2:0]              hn_pa_rsel,  hn_pb_rsel;

    efpga_boundary_harness #(
        .ACT_DUAL_PORT(1'b0),
        .CFG_SLICE    (MIXED_SLICE_CFG),
        .CFG_ACCUM_A  (12'b01_11_0000_0000),
        .CFG_ACCUM_B  (12'b11_11_1111_0000)
    ) u_bram_harness (
        .clk_i                   (clk),
        .s_axil_awaddr(10'd0), .s_axil_awprot(3'd0), .s_axil_awvalid(1'b0), .s_axil_awready(),
        .s_axil_wdata(32'd0), .s_axil_wstrb(4'd0), .s_axil_wvalid(1'b0), .s_axil_wready(),
        .s_axil_bresp(), .s_axil_bvalid(), .s_axil_bready(1'b0),
        .s_axil_araddr(10'd0), .s_axil_arprot(3'd0), .s_axil_arvalid(1'b0), .s_axil_arready(),
        .s_axil_rdata(), .s_axil_rresp(), .s_axil_rvalid(), .s_axil_rready(1'b0),
        .m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize(), .m_axi_awburst(), .m_axi_awlock(), .m_axi_awcache(),
        .m_axi_awvalid(), .m_axi_awready(1'b0), .m_axi_wdata(), .m_axi_wstrb(), .m_axi_wlast(), .m_axi_wvalid(),
        .m_axi_wready(1'b0), .m_axi_bresp(2'd0), .m_axi_bvalid(1'b0), .m_axi_bready(),
        .m_axi_araddr(), .m_axi_arlen(), .m_axi_arsize(), .m_axi_arburst(), .m_axi_arlock(), .m_axi_arcache(),
        .m_axi_arvalid(), .m_axi_arready(1'b0), .m_axi_rdata(32'd0), .m_axi_rresp(2'd0), .m_axi_rlast(1'b0),
        .m_axi_rvalid(1'b0), .m_axi_rready(),
        .pmod_io_i(8'h00), .pmod_io_o(), .pmod_io_oe_o(),
        .soc_debug_out_i(32'd0), .soc_debug_in_o(), .soc_usr_irq_o(), .soc_slot_soft_rst_n_i(4'hF),
        .npu_act_clk             (hn_act_clk),
        .npu_array_en            (),
        .npu_psum_systolic_en    (),
        .npu_psum_lut_en         (),
        .npu_psum_skew_en        (),
        .npu_compute_bank_swap   (),
        .npu_swap_weights        (),
        .npu_quant_shift_in      (),
        .npu_quant_shift_en      (),
        .npu_act_unsigned        (),
        .npu_weight_unsigned     (),
        .npu_act_int4_en         (),
        .npu_psum_in_shift       (),
        .npu_psum_rdata_mode     (),
        .npu_crossbar_sel        (),
        .npu_weight_shift_in     (),
        .npu_weight_shift_en     (),
        .npu_ext_act_sram_we     (hn_act_we),
        .npu_ext_act_sram_re     (hn_act_re),
        .npu_ext_act_sram_addr   (hn_act_addr),
        .npu_ext_act_sram_waddr  (hn_act_waddr),
        .npu_ext_act_sram_wdata  (hn_act_wdata),
        .npu_act_sram_rdata      (hn_act_rdata),
        .npu_psum_A_addr         (hn_pa_addr),
        .npu_psum_A_we           (hn_pa_we),
        .npu_psum_A_re           (hn_pa_re),
        .npu_psum_A_wdata        (hn_pa_wdata),
        .npu_psum_A_read_bank_sel(hn_pa_rsel),
        .npu_psum_A_rdata        (hn_pa_rdata),
        .npu_psum_B_addr         (hn_pb_addr),
        .npu_psum_B_we           (hn_pb_we),
        .npu_psum_B_re           (hn_pb_re),
        .npu_psum_B_wdata        (hn_pb_wdata),
        .npu_psum_B_read_bank_sel(hn_pb_rsel),
        .npu_psum_B_rdata        (hn_pb_rdata),
        .fab_axil_awaddr(), .fab_axil_awprot(), .fab_axil_awvalid(), .fab_axil_awready(1'b0),
        .fab_axil_wdata(), .fab_axil_wstrb(), .fab_axil_wvalid(), .fab_axil_wready(1'b0),
        .fab_axil_bresp(2'd0), .fab_axil_bvalid(1'b0), .fab_axil_bready(),
        .fab_axil_araddr(), .fab_axil_arprot(), .fab_axil_arvalid(), .fab_axil_arready(1'b0),
        .fab_axil_rdata(32'd0), .fab_axil_rresp(2'd0), .fab_axil_rvalid(1'b0), .fab_axil_rready(),
        .fab_axi_awaddr(32'd0), .fab_axi_awlen(8'd0), .fab_axi_awsize(3'd0), .fab_axi_awburst(2'd0),
        .fab_axi_awlock(1'b0), .fab_axi_awcache(4'd0), .fab_axi_awvalid(1'b0), .fab_axi_awready(),
        .fab_axi_wdata(32'd0), .fab_axi_wstrb(4'd0), .fab_axi_wlast(1'b0), .fab_axi_wvalid(1'b0), .fab_axi_wready(),
        .fab_axi_bresp(), .fab_axi_bvalid(), .fab_axi_bready(1'b0),
        .fab_axi_araddr(32'd0), .fab_axi_arlen(8'd0), .fab_axi_arsize(3'd0), .fab_axi_arburst(2'd0),
        .fab_axi_arlock(1'b0), .fab_axi_arcache(4'd0), .fab_axi_arvalid(1'b0), .fab_axi_arready(),
        .fab_axi_rdata(), .fab_axi_rresp(), .fab_axi_rlast(), .fab_axi_rvalid(), .fab_axi_rready(1'b0),
        .fab_pmod_i(), .fab_pmod_o(8'h00), .fab_pmod_oe(8'h00),
        .fab_npu_array_en        (1'b0),
        .fab_npu_psum_systolic_en(1'b0),
        .fab_npu_psum_lut_en     (1'b0),
        .fab_npu_psum_skew_en    (1'b0),
        .fab_npu_compute_bank_swap(1'b0),
        .fab_npu_swap_weights    (1'b0),
        .fab_npu_quant_shift_in  (30'd0),
        .fab_npu_quant_shift_en  (1'b0),
        .fab_npu_act_unsigned    (1'b0),
        .fab_npu_weight_unsigned (1'b0),
        .fab_npu_act_int4_en     (1'b0),
        .fab_npu_psum_in_shift   (2'b00),
        .fab_npu_psum_rdata_mode (2'b00),
        .fab_crossbar_sel        ('0),
        .fab_weight_shift_in     ('0),
        .fab_weight_shift_en     (8'h00),
        .fab_ext_act_sram_we     (hf_act_we),
        .fab_ext_act_sram_re     (hf_act_re),
        .fab_ext_act_sram_addr   (hf_act_addr),
        .fab_ext_act_sram_waddr  ('0),
        .fab_ext_act_sram_wdata  (hf_act_wdata),
        .fab_act_sram_rdata      (hf_act_rdata),
        .fab_psum_A_addr         (hf_pa_addr),
        .fab_psum_A_we           (hf_pa_we),
        .fab_psum_A_re           (hf_pa_re),
        .fab_psum_A_wdata        (hf_pa_wdata),
        .fab_psum_A_read_bank_sel(hf_pa_rsel),
        .fab_psum_A_rdata        (hf_pa_rdata),
        .fab_psum_B_addr         (hf_pb_addr),
        .fab_psum_B_we           (hf_pb_we),
        .fab_psum_B_re           (hf_pb_re),
        .fab_psum_B_wdata        (hf_pb_wdata),
        .fab_psum_B_read_bank_sel(hf_pb_rsel),
        .fab_psum_B_rdata        (hf_pb_rdata),
        .fab_debug_out_o(), .fab_debug_in_i(32'd0), .fab_usr_irq_i(4'h0), .fab_slot_soft_rst_n_o()
    );

    npu_wrapper #(
        .ENABLE_INT4_MAC(1'b0),
        .ACT_DUAL_PORT  (1'b0)
    ) u_bram_harness_npu (
        .clk_i               (clk),
        .act_clk_i           (hn_act_clk),
        .array_en            (1'b0),
        .psum_systolic_en    (1'b0),
        .psum_lut_en         (1'b0),
        .act_unsigned        (1'b0),
        .weight_unsigned     (1'b0),
        .act_int4_en         (1'b0),
        .psum_in_shift       (2'b00),
        .psum_rdata_mode     (2'b00),
        .crossbar_sel        ('0),
        .weight_shift_in     ('0),
        .weight_shift_en     (8'h00),
        .swap_weights        (1'b0),
        .quant_shift_in      (30'd0),
        .quant_shift_en      (1'b0),
        .psum_skew_en        (1'b0),
        .compute_bank_swap   (1'b0),
        .psum_A_addr         (hn_pa_addr),
        .psum_A_we           (hn_pa_we),
        .psum_A_re           (hn_pa_re),
        .psum_A_wdata        (hn_pa_wdata),
        .psum_A_read_bank_sel(hn_pa_rsel),
        .psum_A_rdata        (hn_pa_rdata),
        .psum_B_addr         (hn_pb_addr),
        .psum_B_we           (hn_pb_we),
        .psum_B_re           (hn_pb_re),
        .psum_B_wdata        (hn_pb_wdata),
        .psum_B_read_bank_sel(hn_pb_rsel),
        .psum_B_rdata        (hn_pb_rdata),
        .ext_act_sram_we     (hn_act_we),
        .ext_act_sram_re     (hn_act_re),
        .ext_act_sram_addr   (hn_act_addr),
        .ext_act_sram_waddr  (hn_act_waddr),
        .ext_act_sram_wdata  (hn_act_wdata),
        .act_sram_rdata      (hn_act_rdata)
    );

    // =========================================================================
    // Permanent Clock-Gate Flatness Monitor (clk_compute MUST stay 0!)
    // =========================================================================
    int clk_compute_toggles = 0;

    always @(posedge u_bram_1p.npu_compute_core.clk_compute) begin
        if (rst_n) clk_compute_toggles++;
    end
    always @(posedge u_bram_2p.npu_compute_core.clk_compute) begin
        if (rst_n) clk_compute_toggles++;
    end
    always @(posedge u_bram_harness_npu.npu_compute_core.clk_compute) begin
        if (rst_n) clk_compute_toggles++;
    end

    function automatic logic [7:0] act_pat(input int bank, input int addr, input logic [7:0] salt);
        return 8'(((addr * 37) ^ (addr >> 3) ^ (bank * 59) ^ salt) & 8'hFF);
    endfunction

    function automatic logic [31:0] psum_pat(input bit is_b, input int col, input int addr, input logic [31:0] salt);
        return (is_b ? 32'hB000_0000 : 32'hA000_0000) ^ (32'(col) << 20) ^ (32'(addr) * 32'h0001_0103) ^ salt;
    endfunction

    int errors = 0;

    initial begin
        rst_n        = 1'b0;
        b1_rmode     = 2'b00;
        b1_pa_addr   = '0;   b1_pb_addr  = '0;
        b1_pa_we     = 8'h00; b1_pb_we   = 8'h00;
        b1_pa_re     = 1'b0;  b1_pb_re   = 1'b0;
        b1_pa_wdata  = '0;    b1_pb_wdata = '0;
        b1_pa_rsel   = 3'd0;  b1_pb_rsel = 3'd0;
        b1_act_we    = 8'h00; b1_act_re  = 8'h00;
        b1_act_addr  = '0;    b1_act_wdata = '0;

        b2_act_we    = 8'h00; b2_act_re    = 8'h00;
        b2_act_raddr = '0;    b2_act_waddr = '0; b2_act_wdata = '0;

        hf_act_we    = 8'h00; hf_act_re   = 8'h00;
        hf_act_addr  = '0;    hf_act_wdata = '0;
        hf_pa_addr   = '0;    hf_pb_addr  = '0;
        hf_pa_we     = 8'h00; hf_pb_we    = 8'h00;
        hf_pa_re     = 1'b0;  hf_pb_re    = 1'b0;
        hf_pa_wdata  = '0;    hf_pb_wdata = '0;
        hf_pa_rsel   = 3'd0;  hf_pb_rsel  = 3'd0;

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        $display("=====================================================================================");
        $display("   NPU V2 STANDALONE BLOCKRAM MODE (40 KB SRAMs, SYSTOLIC CLOCK-GATED OFF)           ");
        $display("=====================================================================================");

        // =====================================================================
        // PHASE 1: 1P Activation SRAMs (8 x 1024x8 = 8 KB)
        // =====================================================================
        $display("[BRAM-TB] Phase 1: Full 8x1024B 1P Act SRAM sweep, per-bank re=0 hold, and write-suppress-read...");
        for (int a = 0; a < ACT_WORDS_1P; a++) begin
            @(negedge clk);
            b1_act_we = 8'hFF;
            b1_act_re = 8'h00;
            for (int b = 0; b < 8; b++) begin
                b1_act_addr[b]  = 10'(a);
                b1_act_wdata[b] = act_pat(b, a, 8'h11);
            end
        end
        @(negedge clk);
        b1_act_we = 8'h00;

        // Read all 1,024 addresses across all 8 banks
        for (int a = 0; a < ACT_WORDS_1P; a++) begin
            @(negedge clk);
            b1_act_re = 8'hFF;
            for (int b = 0; b < 8; b++) b1_act_addr[b] = 10'(a);
            @(posedge clk); #0.2;
            for (int b = 0; b < 8; b++) begin
                if (b1_act_rdata[b] !== act_pat(b, a, 8'h11)) begin
                    if (errors < 10)
                        $display("[FAIL] 1P Act sweep b=%0d a=%0d got=%02x exp=%02x", b, a, b1_act_rdata[b], act_pat(b, a, 8'h11));
                    errors++;
                end
            end
        end

        // Latch address 100 across all 8 banks, then pull re=0 and sweep addresses without disturbing rdata!
        @(negedge clk);
        b1_act_re = 8'hFF;
        for (int b = 0; b < 8; b++) b1_act_addr[b] = 10'd100;
        @(posedge clk); #0.2;

        for (int step = 0; step < 8; step++) begin
            @(negedge clk);
            b1_act_re = 8'h00;
            for (int b = 0; b < 8; b++) b1_act_addr[b] = 10'(200 + step * 97 + b);
            @(posedge clk); #0.2;
            for (int b = 0; b < 8; b++) begin
                if (b1_act_rdata[b] !== act_pat(b, 100, 8'h11)) begin
                    $display("[FAIL] 1P Act re=0 hold failed b=%0d got=%02x exp=%02x", b, b1_act_rdata[b], act_pat(b, 100, 8'h11));
                    errors++;
                end
            end
        end

        // One-hot re updates only the enabled bank; also verify we=1 & re=1 does NOT overwrite rdata on 1P!
        @(negedge clk);
        b1_act_re = 8'b0001_0100; // Only banks 2 and 4 enabled
        for (int b = 0; b < 8; b++) b1_act_addr[b] = 10'd600;
        @(posedge clk); #0.2;
        for (int b = 0; b < 8; b++) begin
            logic [7:0] exp_v;
            exp_v = (b == 2 || b == 4) ? act_pat(b, 600, 8'h11) : act_pat(b, 100, 8'h11);
            if (b1_act_rdata[b] !== exp_v) begin
                $display("[FAIL] 1P Act one-hot re failed b=%0d got=%02x exp=%02x", b, b1_act_rdata[b], exp_v);
                errors++;
            end
        end

        @(negedge clk);
        b1_act_we = 8'hFF;
        b1_act_re = 8'hFF; // Even with re=1, we=1 must suppress read (~we & re == 0) and keep rdata frozen!
        for (int b = 0; b < 8; b++) begin
            b1_act_addr[b]  = 10'd777;
            b1_act_wdata[b] = 8'hE7;
        end
        @(posedge clk); #0.2;
        for (int b = 0; b < 8; b++) begin
            logic [7:0] exp_v;
            exp_v = (b == 2 || b == 4) ? act_pat(b, 600, 8'h11) : act_pat(b, 100, 8'h11);
            if (b1_act_rdata[b] !== exp_v) begin
                $display("[FAIL] 1P Act write-suppress-read failed b=%0d got=%02x exp=%02x", b, b1_act_rdata[b], exp_v);
                errors++;
            end
        end
        @(negedge clk);
        b1_act_we = 8'h00; b1_act_re = 8'h00;
        $display("[BRAM-TB] Phase 1 PASS: 1P Activation BlockRAMs verified!");

        // =====================================================================
        // PHASE 2: 2P Activation SRAMs (ACT_DUAL_PORT=1, 8 x 512x8 = 4 KB 1R1W)
        // =====================================================================
        $display("[BRAM-TB] Phase 2: 2P Act SRAM (8x512x8) unrestricted 1R1W sweep + re=0 Port-A freeze...");
        for (int a = 0; a < ACT_WORDS_2P; a++) begin
            @(negedge clk);
            b2_act_we = 8'hFF;
            b2_act_re = 8'h00;
            for (int b = 0; b < 8; b++) begin
                b2_act_waddr[b] = 9'(a);
                b2_act_wdata[b] = act_pat(b, a, 8'h22);
            end
        end

        // Unrestricted simultaneous 1R1W across all 512 addresses (including adjacent addr and addr^1!):
        for (int a = 0; a < ACT_WORDS_2P; a++) begin
            automatic int wa = (a ^ 9'd1);
            @(negedge clk);
            b2_act_re = 8'hFF;
            b2_act_we = 8'hFF;
            for (int b = 0; b < 8; b++) begin
                b2_act_raddr[b] = 9'(a);
                b2_act_waddr[b] = 9'(wa);
                b2_act_wdata[b] = act_pat(b, wa, 8'h99);
            end
            @(posedge clk); #0.2;
            for (int b = 0; b < 8; b++) begin
                automatic logic [7:0] exp_2p = a[0] ? act_pat(b, a, 8'h99) : act_pat(b, a, 8'h22);
                if (b2_act_rdata[b] !== exp_2p) begin
                    if (errors < 10)
                        $display("[FAIL] 2P 1R1W a=%0d b=%0d got=%02x exp=%02x", a, b, b2_act_rdata[b], exp_2p);
                    errors++;
                end
            end
        end

        // Latch byte @ 9'd377, then drop re=0, change raddr, and overwrite 9'd377 on Port B:
        // Port A rdata MUST remain frozen at old 9'd377 until re is re-asserted!
        @(negedge clk);
        b2_act_we = 8'h00;
        b2_act_re = 8'hFF;
        for (int b = 0; b < 8; b++) b2_act_raddr[b] = 9'd377;
        @(posedge clk); #0.2;
        for (int b = 0; b < 8; b++) begin
            if (b2_act_rdata[b] !== act_pat(b, 377, 8'h99)) begin
                $display("[FAIL] 2P pre-freeze read @377 b=%0d got=%02x", b, b2_act_rdata[b]);
                errors++;
            end
        end

        @(negedge clk);
        b2_act_re = 8'h00;
        b2_act_we = 8'hFF;
        for (int b = 0; b < 8; b++) begin
            b2_act_raddr[b] = 9'd12;
            b2_act_waddr[b] = 9'd377;
            b2_act_wdata[b] = 8'h5A ^ 8'(b);
        end
        @(posedge clk); #0.2;
        for (int b = 0; b < 8; b++) begin
            if (b2_act_rdata[b] !== act_pat(b, 377, 8'h99)) begin
                $display("[FAIL] 2P re=0 Port-A freeze broken during write(377) b=%0d got=%02x", b, b2_act_rdata[b]);
                errors++;
            end
        end

        // Re-enable Port A read on 377 to confirm Port-B write landed cleanly!
        @(negedge clk);
        b2_act_we = 8'h00;
        b2_act_re = 8'hFF;
        for (int b = 0; b < 8; b++) b2_act_raddr[b] = 9'd377;
        @(posedge clk); #0.2;
        for (int b = 0; b < 8; b++) begin
            if (b2_act_rdata[b] !== (8'h5A ^ 8'(b))) begin
                $display("[FAIL] 2P post-stall read(377) b=%0d got=%02x", b, b2_act_rdata[b]);
                errors++;
            end
        end
        @(negedge clk);
        b2_act_re = 8'h00;
        $display("[BRAM-TB] Phase 2 PASS: 2P Activation (8x512x8) 1R1W BlockRAMs & re=0 freeze verified!");

        // =====================================================================
        // PHASE 3: 16x 512x32 PSUM SRAMs (32 KB) Across Modes 00, 01, 10
        // =====================================================================
        $display("[BRAM-TB] Phase 3: Full 16x512x32 PSUM BlockRAM sweep across psum_rdata_mode 00, 01, and 10...");
        for (int a = 0; a < PSUM_WORDS; a++) begin
            for (int c = 0; c < 8; c++) begin
                @(negedge clk);
                b1_pa_addr  = 9'(a);
                b1_pa_wdata = psum_pat(1'b0, c, a, 32'h0);
                b1_pa_we    = (8'h01 << c);
                b1_pa_re    = 1'b0;

                b1_pb_addr  = 9'(a);
                b1_pb_wdata = psum_pat(1'b1, c, a, 32'h0);
                b1_pb_we    = (8'h01 << c);
                b1_pb_re    = 1'b0;
            end
        end
        @(negedge clk);
        b1_pa_we = 8'h00; b1_pb_we = 8'h00;

        // 3A. Mode 00: Smart bank-select re gating check!
        //   Read Bank A[2] @ addr 10, then switch addr=400 and read Bank A[5] (so Bank A[2] gets re=0!),
        //   then drop psum_A_re=0 and switch sel back to 2 -> Bank A[2] MUST still hold addr 10!
        @(negedge clk);
        b1_rmode   = 2'b00;
        b1_pa_addr = 9'd10;
        b1_pa_rsel = 3'd2;
        b1_pa_re   = 1'b1;
        b1_pb_addr = 9'd20;
        b1_pb_rsel = 3'd6;
        b1_pb_re   = 1'b1;
        @(posedge clk); #0.2;
        if (b1_pa_rdata !== psum_pat(1'b0, 2, 10, 32'h0) || b1_pb_rdata !== psum_pat(1'b1, 6, 20, 32'h0)) begin
            $display("[FAIL] PSUM Mode 00 initial read got A=%08x B=%08x", b1_pa_rdata, b1_pb_rdata);
            errors++;
        end

        @(negedge clk);
        b1_pa_addr = 9'd400;
        b1_pa_rsel = 3'd5; // Only Bank A[5] receives re=1; Bank A[2] receives re=0!
        b1_pa_re   = 1'b1;
        b1_pb_addr = 9'd450;
        b1_pb_rsel = 3'd1; // Only Bank B[1] receives re=1; Bank B[6] receives re=0!
        b1_pb_re   = 1'b1;
        #0.2;
        if (u_bram_1p.psum_A_sram_re !== 8'b0010_0000 || u_bram_1p.psum_B_sram_re !== 8'b0000_0010) begin
            $display("[FAIL] PSUM Mode 00 bank-decoded re mismatch! reA=%08b reB=%08b",
                     u_bram_1p.psum_A_sram_re, u_bram_1p.psum_B_sram_re);
            errors++;
        end
        @(posedge clk); #0.2;
        if (b1_pa_rdata !== psum_pat(1'b0, 5, 400, 32'h0) || b1_pb_rdata !== psum_pat(1'b1, 1, 450, 32'h0)) begin
            $display("[FAIL] PSUM Mode 00 second bank read got A=%08x B=%08x", b1_pa_rdata, b1_pb_rdata);
            errors++;
        end

        @(negedge clk);
        b1_pa_re   = 1'b0;
        b1_pb_re   = 1'b0;
        b1_pa_rsel = 3'd2;
        b1_pb_rsel = 3'd6;
        #0.2;
        if (u_bram_1p.psum_A_sram_re !== 8'h00 || u_bram_1p.psum_B_sram_re !== 8'h00) begin
            $display("[FAIL] PSUM Mode 00 re=0 did NOT suppress all bank re lines!");
            errors++;
        end
        @(posedge clk); #0.2;
        // sel_a_q / sel_b_q must freeze when re=0 (holding Bank A[5]@400 and Bank B[1]@450 on rdata)
        if (b1_pa_rdata !== psum_pat(1'b0, 5, 400, 32'h0) || b1_pb_rdata !== psum_pat(1'b1, 1, 450, 32'h0)) begin
            $display("[FAIL] PSUM Mode 00 sel_a_q/sel_b_q did NOT freeze when re=0! got A=%08x B=%08x", b1_pa_rdata, b1_pb_rdata);
            errors++;
        end

        // 3B. Mode 01: 64-bit Single-Address Dual-Read from Bank A while SIMULTANEOUSLY writing Bank B!
        for (int a = 0; a < PSUM_WORDS; a += 17) begin
            for (int pair = 0; pair < 4; pair++) begin
                @(negedge clk);
                b1_rmode    = 2'b01;
                b1_pa_addr  = 9'(a);
                b1_pa_rsel  = 3'(pair * 2);
                b1_pb_rsel  = 3'(pair * 2 + 1);
                b1_pa_re    = 1'b1;
                // Simultaneous write to South Bank B!
                b1_pb_addr  = 9'(a);
                b1_pb_wdata = psum_pat(1'b1, pair, a, 32'hCAFE_0000);
                b1_pb_we    = (8'h01 << pair);
                b1_pb_re    = 1'b0;
                @(posedge clk); #0.2;
                if (b1_pa_rdata !== psum_pat(1'b0, pair * 2, a, 32'h0) ||
                    b1_pb_rdata !== psum_pat(1'b0, pair * 2 + 1, a, 32'h0)) begin
                    if (errors < 10)
                        $display("[FAIL] PSUM Mode 01 Dual-Read A a=%0d pair=%0d got=%08x_%08x", a, pair, b1_pa_rdata, b1_pb_rdata);
                    errors++;
                end
            end
        end
        @(negedge clk);
        b1_pb_we = 8'h00;

        // Verify Mode 01 psum_A_re=0 freezes both dual-read lanes while Bank A addr changes
        @(negedge clk);
        b1_rmode   = 2'b01;
        b1_pa_addr = 9'd300; b1_pa_rsel = 3'd0; b1_pb_rsel = 3'd7; b1_pa_re = 1'b1;
        @(posedge clk); #0.2;
        @(negedge clk);
        b1_pa_addr = 9'd123; b1_pa_re = 1'b0;
        @(posedge clk); #0.2;
        if (b1_pa_rdata !== psum_pat(1'b0, 0, 300, 32'h0) || b1_pb_rdata !== psum_pat(1'b0, 7, 300, 32'h0)) begin
            $display("[FAIL] PSUM Mode 01 psum_A_re=0 failed to hold dual outputs!");
            errors++;
        end

        // 3C. Mode 10: 64-bit Single-Address Dual-Read from Bank B (including newly written rows!) while writing Bank A!
        for (int a = 0; a < PSUM_WORDS; a += 17) begin
            @(negedge clk);
            b1_rmode    = 2'b10;
            b1_pb_addr  = 9'(a);
            b1_pa_rsel  = 3'd1; // Updated during 3B with salt 32'hCAFE_0000!
            b1_pb_rsel  = 3'd6; // Untouched during 3B (salt 32'h0)!
            b1_pb_re    = 1'b1;
            // Simultaneous write to North Bank A!
            b1_pa_addr  = 9'(a);
            b1_pa_wdata = psum_pat(1'b0, 3, a, 32'hBEEF_0000);
            b1_pa_we    = 8'b0000_1000;
            b1_pa_re    = 1'b0;
            @(posedge clk); #0.2;
            if (b1_pa_rdata !== psum_pat(1'b1, 1, a, 32'hCAFE_0000) ||
                b1_pb_rdata !== psum_pat(1'b1, 6, a, 32'h0)) begin
                if (errors < 10)
                    $display("[FAIL] PSUM Mode 10 Dual-Read B a=%0d got=%08x_%08x", a, b1_pa_rdata, b1_pb_rdata);
                errors++;
            end
        end
        @(negedge clk);
        b1_pa_we = 8'h00; b1_pb_re = 1'b0; b1_rmode = 2'b00;

        // 3D. Synchronous 1-Beat/Clock Back-to-Back Multi-Column PSUM Streaming (Zero Bubbles!)
        //     Models true synchronous fabric FFs: capture rdata AT posedge clk, update rsel/addr #0.2 AFTER posedge clk.
        begin
            logic signed [31:0] cap_a, cap_b;

            // (i) Mode 00: 1-word/clk simultaneous streaming (Port A cols 0..7 @ addr 34, Port B cols 7..0 @ addr 51)
            // Note: addr 34 (= 2*17) was updated during 3B/3C on Bank A[3] (BEEF) and Bank B[0..3] (CAFE);
            // use addr 35 (untouched by +=17 loops, pure salt 32'h0 across all 16 banks!).
            for (int cyc = 0; cyc <= 9; cyc++) begin
                @(posedge clk);
                cap_a = b1_pa_rdata;
                cap_b = b1_pb_rdata;
                if (cyc >= 2) begin
                    automatic int ca = cyc - 2;
                    automatic int cb = 7 - (cyc - 2);
                    if (cap_a !== psum_pat(1'b0, ca, 35, 32'h0) || cap_b !== psum_pat(1'b1, cb, 52, 32'h0)) begin
                        $display("[FAIL] PSUM Mode 00 1-beat/clk stream col=%0d got A=%08x (exp %08x) B=%08x (exp %08x)",
                                 ca, cap_a, psum_pat(1'b0, ca, 35, 32'h0), cap_b, psum_pat(1'b1, cb, 52, 32'h0));
                        errors++;
                    end
                end
                #0.2;
                b1_rmode = 2'b00;
                if (cyc < 8) begin
                    b1_pa_addr = 9'd35;
                    b1_pa_rsel = 3'(cyc);
                    b1_pa_re   = 1'b1;
                    b1_pb_addr = 9'd52;
                    b1_pb_rsel = 3'(7 - cyc);
                    b1_pb_re   = 1'b1;
                end else begin
                    b1_pa_re   = 1'b0;
                    b1_pb_re   = 1'b0;
                end
            end

            // (ii) Mode 01 (Dual-Read A, 64b/clk): stream all 8 columns in 4 consecutive clock cycles!
            for (int cyc = 0; cyc <= 5; cyc++) begin
                @(posedge clk);
                cap_a = b1_pa_rdata;
                cap_b = b1_pb_rdata;
                if (cyc >= 2) begin
                    automatic int pr = cyc - 2;
                    if (cap_a !== psum_pat(1'b0, 2*pr, 73, 32'h0) || cap_b !== psum_pat(1'b0, 2*pr + 1, 73, 32'h0)) begin
                        $display("[FAIL] PSUM Mode 01 64b/clk stream pair=%0d got=%08x_%08x", pr, cap_a, cap_b);
                        errors++;
                    end
                end
                #0.2;
                b1_rmode = 2'b01;
                if (cyc < 4) begin
                    b1_pa_addr = 9'd73;
                    b1_pa_rsel = 3'(2 * cyc);
                    b1_pb_rsel = 3'(2 * cyc + 1);
                    b1_pa_re   = 1'b1;
                end else begin
                    b1_pa_re   = 1'b0;
                end
            end

            // (iii) Mode 10 (Dual-Read B, 64b/clk): stream all 8 columns in 4 consecutive clock cycles!
            for (int cyc = 0; cyc <= 5; cyc++) begin
                @(posedge clk);
                cap_a = b1_pa_rdata;
                cap_b = b1_pb_rdata;
                if (cyc >= 2) begin
                    automatic int pr = cyc - 2;
                    if (cap_a !== psum_pat(1'b1, 2*pr, 91, 32'h0) || cap_b !== psum_pat(1'b1, 2*pr + 1, 91, 32'h0)) begin
                        $display("[FAIL] PSUM Mode 10 64b/clk stream pair=%0d got=%08x_%08x", pr, cap_a, cap_b);
                        errors++;
                    end
                end
                #0.2;
                b1_rmode = 2'b10;
                if (cyc < 4) begin
                    b1_pb_addr = 9'd91;
                    b1_pa_rsel = 3'(2 * cyc);
                    b1_pb_rsel = 3'(2 * cyc + 1);
                    b1_pb_re   = 1'b1;
                end else begin
                    b1_pb_re   = 1'b0;
                end
            end

            // (iv) Zero-bubble back-to-back psum_rdata_mode switching (00 -> 01 -> 10 -> 00) at 1 beat/clk
            //      Verifies psum_rdata_mode_q aligns mode transitions cleanly with sel_a_q / sel_b_q.
            for (int cyc = 0; cyc <= 5; cyc++) begin
                @(posedge clk);
                cap_a = b1_pa_rdata;
                cap_b = b1_pb_rdata;
                if (cyc == 2) begin
                    if (cap_a !== psum_pat(1'b0, 1, 37, 32'h0) || cap_b !== psum_pat(1'b1, 4, 53, 32'h0)) begin
                        $display("[FAIL] Zero-bubble mode switch cyc0 (00) got A=%08x B=%08x", cap_a, cap_b);
                        errors++;
                    end
                end else if (cyc == 3) begin
                    if (cap_a !== psum_pat(1'b0, 2, 74, 32'h0) || cap_b !== psum_pat(1'b0, 6, 74, 32'h0)) begin
                        $display("[FAIL] Zero-bubble mode switch cyc1 (01) got A=%08x B=%08x", cap_a, cap_b);
                        errors++;
                    end
                end else if (cyc == 4) begin
                    if (cap_a !== psum_pat(1'b1, 3, 92, 32'h0) || cap_b !== psum_pat(1'b1, 7, 92, 32'h0)) begin
                        $display("[FAIL] Zero-bubble mode switch cyc2 (10) got A=%08x B=%08x", cap_a, cap_b);
                        errors++;
                    end
                end else if (cyc == 5) begin
                    if (cap_a !== psum_pat(1'b0, 0, 111, 32'h0) || cap_b !== psum_pat(1'b1, 5, 112, 32'h0)) begin
                        $display("[FAIL] Zero-bubble mode switch cyc3 (00) got A=%08x B=%08x", cap_a, cap_b);
                        errors++;
                    end
                end
                #0.2;
                case (cyc)
                    0: begin
                        b1_rmode = 2'b00;
                        b1_pa_addr = 9'd37; b1_pa_rsel = 3'd1; b1_pa_re = 1'b1;
                        b1_pb_addr = 9'd53; b1_pb_rsel = 3'd4; b1_pb_re = 1'b1;
                    end
                    1: begin
                        b1_rmode = 2'b01;
                        b1_pa_addr = 9'd74; b1_pa_rsel = 3'd2; b1_pb_rsel = 3'd6; b1_pa_re = 1'b1;
                        b1_pb_re   = 1'b0;
                    end
                    2: begin
                        b1_rmode = 2'b10;
                        b1_pb_addr = 9'd92; b1_pa_rsel = 3'd3; b1_pb_rsel = 3'd7; b1_pb_re = 1'b1;
                        b1_pa_re   = 1'b0;
                    end
                    3: begin
                        b1_rmode = 2'b00;
                        b1_pa_addr = 9'd111; b1_pa_rsel = 3'd0; b1_pa_re = 1'b1;
                        b1_pb_addr = 9'd112; b1_pb_rsel = 3'd5; b1_pb_re = 1'b1;
                    end
                    default: begin
                        b1_rmode = 2'b00;
                        b1_pa_re = 1'b0;
                        b1_pb_re = 1'b0;
                    end
                endcase
            end
        end
        @(negedge clk);
        b1_pa_re = 1'b0; b1_pb_re = 1'b0; b1_rmode = 2'b00;
        $display("[BRAM-TB] Phase 3 PASS: 16x 512x32 PSUM BlockRAMs + 1-beat/clk 32b & 64b multi-column streaming verified!");

        // =====================================================================
        // PHASE 4: End-to-End BEL Harness (Default-0, Bypass, READ_LOCK, ALWAYS_RE, WRITE_LOCK)
        // =====================================================================
        $display("[BRAM-TB] Phase 4: Verifying STATIC_RE_EN/VAL (READ_LOCK & ALWAYS_RE) + WRITE_LOCK through BEL harness...");
        begin
            // Write distinct bytes to addr 10 and addr 20 across all 8 Act slices
            // Note Slices 0..1 are registered (+1 launch), Slices 2..7 are bypassed (0 launch)
            for (int step = 0; step < 2; step++) begin
                automatic logic [9:0] wa = (step == 0) ? 10'd10 : 10'd20;
                @(negedge clk);
                hf_act_we = 8'hFF;
                hf_act_re = 8'h00;
                for (int b = 0; b < 8; b++) begin
                    hf_act_addr[b]  = wa;
                    hf_act_wdata[b] = 8'((step == 0 ? 8'h40 : 8'h80) + b);
                end
                @(negedge clk); // Give registered Slices 0..1 their launch edge too
            end
            @(negedge clk);
            hf_act_we = 8'h00;
            repeat (2) @(negedge clk);

            // First, read addr 10 with hf_act_re = 8'hFF:
            //   - Slices 0..1 (registered, dynamic): read 8'h40+b after +2 cycles
            //   - Slices 2..3 (bypassed, dynamic):   read 8'h40+b after +1 cycle
            //   - Slices 4..5 (bypassed, READ_LOCK): NPU_ACT_RE clamped to 0 -> NEVER read addr 10!
            //   - Slices 6..7 (bypassed, ALWAYS_RE): NPU_ACT_RE clamped to 1 -> read 8'h40+b!
            @(negedge clk);
            hf_act_re = 8'hFF;
            for (int b = 0; b < 8; b++) hf_act_addr[b] = 10'd10;
            repeat (2) @(negedge clk);
            @(posedge clk); #0.2;
            for (int b = 0; b < 8; b++) begin
                if (b == 4 || b == 5) begin
                    if (hn_act_re[b] !== 1'b0 || hf_act_rdata[b] === 8'(8'h40 + b)) begin
                        $display("[FAIL] Slice %0d READ_LOCK did NOT block SRAM read! re=%0b rdata=%02x",
                                 b, hn_act_re[b], hf_act_rdata[b]);
                        errors++;
                    end
                end else begin
                    if (hf_act_rdata[b] !== 8'(8'h40 + b)) begin
                        $display("[FAIL] Slice %0d read(10) got=%02x exp=%02x", b, hf_act_rdata[b], 8'(8'h40 + b));
                        errors++;
                    end
                end
            end

            // Next, point to addr 20 with hf_act_re = 8'h00!
            //   - Slices 0..3 (dynamic RE=0): MUST hold 8'h40+b!
            //   - Slices 6..7 (ALWAYS_RE=1):  MUST read new 8'h80+b even though fabric drove FAB_ACT_RE=0!
            @(negedge clk);
            hf_act_re = 8'h00;
            for (int b = 0; b < 8; b++) hf_act_addr[b] = 10'd20;
            @(posedge clk); #0.2;
            for (int b = 0; b < 4; b++) begin
                if (hf_act_rdata[b] !== 8'(8'h40 + b)) begin
                    $display("[FAIL] Dynamic Slice %0d failed to hold @ re=0! got=%02x", b, hf_act_rdata[b]);
                    errors++;
                end
            end
            for (int b = 6; b < 8; b++) begin
                if (hn_act_re[b] !== 1'b1 || hf_act_rdata[b] !== 8'(8'h80 + b)) begin
                    $display("[FAIL] ALWAYS_RE Slice %0d failed to read @ FAB_ACT_RE=0! got=%02x", b, hf_act_rdata[b]);
                    errors++;
                end
            end

            // Verify Accum A READ_LOCK (STATIC_RE=10) & Accum B ALWAYS_RE (STATIC_RE=11) + WRITE_LOCK=8'hF0:
            //   Write Bank A[0] @ 5 = 32'h1111_2222, Bank B[0] (unlocked) @ 5 = 32'h3333_4444,
            //   and attempt write to Bank B[7] (locked by WRITE_LOCK[7]=1) @ 5 = 32'hDEAD_BEEF!
            @(negedge clk);
            hf_pa_addr = 9'd5; hf_pa_wdata = 32'h1111_2222; hf_pa_we = 8'h01; hf_pa_re = 1'b1;
            hf_pb_addr = 9'd5; hf_pb_wdata = 32'h3333_4444; hf_pb_we = 8'h01; hf_pb_re = 1'b0;
            @(negedge clk);
            hf_pa_we   = 8'h00;
            hf_pb_wdata = 32'hDEAD_BEEF; hf_pb_we = 8'h80; // Lane 7 is WRITE_LOCKed!
            @(negedge clk);
            hf_pb_we   = 8'h00;
            // Read Bank A[0] @ 5 with FAB_RE=1 (blocked by READ_LOCK!) and Bank B[0] @ 5 with FAB_RE=0 (enabled by ALWAYS_RE!)
            hf_pa_addr = 9'd5; hf_pa_rsel = 3'd0; hf_pa_re = 1'b1;
            hf_pb_addr = 9'd5; hf_pb_rsel = 3'd0; hf_pb_re = 1'b0;
            @(posedge clk); #0.2;
            if (hn_pa_re !== 1'b0 || hf_pa_rdata === 32'h1111_2222) begin
                $display("[FAIL] Accum A READ_LOCK failed to clamp NPU_RE=0! hn_pa_re=%0b rdata=%08x", hn_pa_re, hf_pa_rdata);
                errors++;
            end
            if (hn_pb_re !== 1'b1 || hf_pb_rdata !== 32'h3333_4444) begin
                $display("[FAIL] Accum B ALWAYS_RE failed to clamp NPU_RE=1! hn_pb_re=%0b rdata=%08x", hn_pb_re, hf_pb_rdata);
                errors++;
            end
            // Check locked Bank B[7] did NOT accept 32'hDEAD_BEEF
            @(negedge clk);
            hf_pb_rsel = 3'd7;
            @(posedge clk); #0.2;
            if (hf_pb_rdata === 32'hDEAD_BEEF) begin
                $display("[FAIL] Accum B WRITE_LOCK[7] allowed write of DEAD_BEEF!");
                errors++;
            end
        end
        $display("[BRAM-TB] Phase 4 PASS: BEL STATIC_RE (READ_LOCK / ALWAYS_RE) & WRITE_LOCK verified end-to-end!");

        if (clk_compute_toggles != 0) begin
            $display("[FAIL] clk_compute toggled %0d times while array_en == 0!", clk_compute_toggles);
            errors += clk_compute_toggles;
        end else begin
            $display("[BRAM-TB] Clock-Gate Check PASS: 0 clk_compute toggles across entire 40 KB BlockRAM suite!");
        end

        if (errors == 0) begin
            $display("=====================================================================================");
            $display(" >>> ALL NPU V2 BLOCKRAM MODE REGRESSIONS PASSED (0 ERRORS)! <<<                     ");
            $display("=====================================================================================");
        end else begin
            $fatal(1, "tb_npu_bram_mode failed with %0d errors.", errors);
        end
        $finish;
    end

endmodule
