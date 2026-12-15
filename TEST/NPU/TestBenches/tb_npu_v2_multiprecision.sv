`timescale 1ns / 1ps

// =============================================================================
// NPU V2 Exhaustive PE & Multi-Precision Systolic Regression Testbench
//
// Coverage:
//   - Exhaustive 2^19 = 524,288-vector sweep across all 8x8 -> 32b PE operand
//     pairs and modes (S*S, S*U, U*S, U*U in full-width and packed W4A4 modes)
//     for both ENABLE_INT4_MAC=1 and ENABLE_INT4_MAC=0, plus minimum legal
//     accumulator width PSUM_WIDTH=18.
//   - Non-default symmetric and rectangular PE parameterizations:
//     4x4 -> 16b (exhaustive), 16x16 -> 40b, 16x8 -> 32b, and 8x16 -> 32b.
//   - Full 32-bit accumulator boundary utilization (0x7FFF_FFFF, 0x8000_0000,
//     0xFFFF_FFFF) in both 8-bit and packed 4-bit modes on npu_wrapper.
//   - Byte-sliced 16b, 32b, and 64b (exact 132-bit multi-word dot products)
//     across S*S, S*U, U*S, U*U with skewed multi-column psum_in_shift.
//   - Nibble-sliced W4A4 8b, 12b, 16b, 32b, and 64b (K=16 packed dot products)
//     exercising radix-aware half-width psum_in_shift and Cohort-3 alignment.
// =============================================================================
module tb_npu_v2_multiprecision;

    // =========================================================================
    // Arbitrary-Width Single-PE Golden MAC Reference
    // =========================================================================
    function automatic longint signed golden_mac(
        input int          a_w,
        input int          w_w,
        input int          p_w,
        input logic [63:0] a_bits,
        input logic [63:0] w_bits,
        input logic [63:0] p_bits,
        input logic        act_uns,
        input logic        wgt_uns,
        input logic        int4_en
    );
        int ha, hw;
        longint signed a_full, w_full, a_lo, a_hi, w_lo, w_hi, p_val, prod, sum;
        logic [63:0] mask_p;
        begin
            ha = a_w / 2;
            hw = w_w / 2;

            if (p_bits[p_w-1]) p_val = longint'(p_bits | (~64'd0 << p_w));
            else               p_val = longint'(p_bits & ((64'd1 << p_w) - 1));

            if (!int4_en) begin
                if (act_uns) a_full = longint'(a_bits & ((64'd1 << a_w) - 1));
                else         a_full = a_bits[a_w-1] ? longint'(a_bits | (~64'd0 << a_w)) : longint'(a_bits & ((64'd1 << a_w) - 1));

                if (wgt_uns) w_full = longint'(w_bits & ((64'd1 << w_w) - 1));
                else         w_full = w_bits[w_w-1] ? longint'(w_bits | (~64'd0 << w_w)) : longint'(w_bits & ((64'd1 << w_w) - 1));

                prod = a_full * w_full;
            end else begin
                logic [63:0] a_lo_raw, a_hi_raw, w_lo_raw, w_hi_raw;
                a_lo_raw = a_bits & ((64'd1 << ha) - 1);
                a_hi_raw = (a_bits >> ha) & ((64'd1 << ha) - 1);
                w_lo_raw = w_bits & ((64'd1 << hw) - 1);
                w_hi_raw = (w_bits >> hw) & ((64'd1 << hw) - 1);

                if (act_uns) begin
                    a_lo = longint'(a_lo_raw);
                    a_hi = longint'(a_hi_raw);
                end else begin
                    a_lo = a_lo_raw[ha-1] ? longint'(a_lo_raw | (~64'd0 << ha)) : longint'(a_lo_raw);
                    a_hi = a_hi_raw[ha-1] ? longint'(a_hi_raw | (~64'd0 << ha)) : longint'(a_hi_raw);
                end

                if (wgt_uns) begin
                    w_lo = longint'(w_lo_raw);
                    w_hi = longint'(w_hi_raw);
                end else begin
                    w_lo = w_lo_raw[hw-1] ? longint'(w_lo_raw | (~64'd0 << hw)) : longint'(w_lo_raw);
                    w_hi = w_hi_raw[hw-1] ? longint'(w_hi_raw | (~64'd0 << hw)) : longint'(w_hi_raw);
                end

                prod = (a_lo * w_lo) + (a_hi * w_hi);
            end

            sum = p_val + prod;
            mask_p = (p_w == 64) ? ~64'd0 : ((64'd1 << p_w) - 1);
            golden_mac = sum & mask_p;
        end
    endfunction

    // 136-bit arbitrary-precision 64b x 64b signed/unsigned product helper
    function automatic logic [135:0] mul64_136(
        input logic [63:0] a,
        input logic [63:0] b,
        input bit          a_uns,
        input bit          b_uns
    );
        logic [135:0] acc, aa;
        bit neg_a, neg_b;
        logic [63:0] mag_a, mag_b;
        begin
            neg_a = (!a_uns) && a[63];
            neg_b = (!b_uns) && b[63];
            mag_a = neg_a ? (~a + 64'd1) : a;
            mag_b = neg_b ? (~b + 64'd1) : b;
            acc   = 136'd0;
            aa    = {72'd0, mag_a};
            for (int bit_i = 0; bit_i < 64; bit_i++) begin
                if (mag_b[bit_i]) acc = acc + (aa << bit_i);
            end
            if (neg_a ^ neg_b) acc = ~acc + 136'd1;
            mul64_136 = acc;
        end
    endfunction

    logic clk = 1'b0;
    always #1 clk = ~clk;
    logic rst_n;

    // =========================================================================
    // Standalone PE DUTs (8x8->32b int4=1/0, 8x8->18b min-psum, 4x4, 16x16, 16x8, 8x16)
    // =========================================================================
    logic               act_uns_8, wgt_uns_8, int4_en_8, w_shift_en_8, swap_w_8;
    logic signed [7:0]  act_in_8, w_in_8;
    logic signed [31:0] psum_in_8;
    wire  signed [7:0]  act_out_i4_1, act_out_i4_0;
    wire  signed [31:0] psum_out_i4_1, psum_out_i4_0;
    wire  signed [17:0] psum_out_p18;

    pe #(.ACTIVATION_WIDTH(8), .WEIGHT_WIDTH(8), .PSUM_WIDTH(32), .ENABLE_INT4_MAC(1'b1)) u_pe_8x8_i4_1 (
        .clk_i(clk), .clk_compute(clk),
        .act_unsigned(act_uns_8), .weight_unsigned(wgt_uns_8), .act_int4_en(int4_en_8),
        .act_in(act_in_8), .psum_in(psum_in_8), .act_out(act_out_i4_1), .psum_out(psum_out_i4_1),
        .weight_shift_in(w_in_8), .weight_shift_out(), .weight_shift_en(w_shift_en_8), .swap_weights(swap_w_8)
    );

    pe #(.ACTIVATION_WIDTH(8), .WEIGHT_WIDTH(8), .PSUM_WIDTH(32), .ENABLE_INT4_MAC(1'b0)) u_pe_8x8_i4_0 (
        .clk_i(clk), .clk_compute(clk),
        .act_unsigned(act_uns_8), .weight_unsigned(wgt_uns_8), .act_int4_en(int4_en_8),
        .act_in(act_in_8), .psum_in(psum_in_8), .act_out(act_out_i4_0), .psum_out(psum_out_i4_0),
        .weight_shift_in(w_in_8), .weight_shift_out(), .weight_shift_en(w_shift_en_8), .swap_weights(swap_w_8)
    );

    pe #(.ACTIVATION_WIDTH(8), .WEIGHT_WIDTH(8), .PSUM_WIDTH(18), .ENABLE_INT4_MAC(1'b1)) u_pe_8x8_p18 (
        .clk_i(clk), .clk_compute(clk),
        .act_unsigned(act_uns_8), .weight_unsigned(wgt_uns_8), .act_int4_en(int4_en_8),
        .act_in(act_in_8), .psum_in(psum_in_8[17:0]), .act_out(), .psum_out(psum_out_p18),
        .weight_shift_in(w_in_8), .weight_shift_out(), .weight_shift_en(w_shift_en_8), .swap_weights(swap_w_8)
    );

    logic               p_au, p_wu, p_i4, p_wse, p_sw;
    logic signed [3:0]  a_4, w_4;     logic signed [15:0] p_16;  wire signed [15:0] po_4x4;
    logic signed [15:0] a_16, w_16;   logic signed [39:0] p_40;  wire signed [39:0] po_16x16;
    logic signed [15:0] a_16_8;       logic signed [7:0]  w_16_8; logic signed [31:0] p_32a; wire signed [31:0] po_16x8;
    logic signed [7:0]  a_8_16;       logic signed [15:0] w_8_16; logic signed [31:0] p_32b; wire signed [31:0] po_8x16;

    pe #(.ACTIVATION_WIDTH(4), .WEIGHT_WIDTH(4), .PSUM_WIDTH(16), .ENABLE_INT4_MAC(1'b1)) u_pe_4x4 (
        .clk_i(clk), .clk_compute(clk),
        .act_unsigned(p_au), .weight_unsigned(p_wu), .act_int4_en(p_i4),
        .act_in(a_4), .psum_in(p_16), .act_out(), .psum_out(po_4x4),
        .weight_shift_in(w_4), .weight_shift_out(), .weight_shift_en(p_wse), .swap_weights(p_sw)
    );

    pe #(.ACTIVATION_WIDTH(16), .WEIGHT_WIDTH(16), .PSUM_WIDTH(40), .ENABLE_INT4_MAC(1'b1)) u_pe_16x16 (
        .clk_i(clk), .clk_compute(clk),
        .act_unsigned(p_au), .weight_unsigned(p_wu), .act_int4_en(p_i4),
        .act_in(a_16), .psum_in(p_40), .act_out(), .psum_out(po_16x16),
        .weight_shift_in(w_16), .weight_shift_out(), .weight_shift_en(p_wse), .swap_weights(p_sw)
    );

    pe #(.ACTIVATION_WIDTH(16), .WEIGHT_WIDTH(8), .PSUM_WIDTH(32), .ENABLE_INT4_MAC(1'b1)) u_pe_16x8 (
        .clk_i(clk), .clk_compute(clk),
        .act_unsigned(p_au), .weight_unsigned(p_wu), .act_int4_en(p_i4),
        .act_in(a_16_8), .psum_in(p_32a), .act_out(), .psum_out(po_16x8),
        .weight_shift_in(w_16_8), .weight_shift_out(), .weight_shift_en(p_wse), .swap_weights(p_sw)
    );

    pe #(.ACTIVATION_WIDTH(8), .WEIGHT_WIDTH(16), .PSUM_WIDTH(32), .ENABLE_INT4_MAC(1'b1)) u_pe_8x16 (
        .clk_i(clk), .clk_compute(clk),
        .act_unsigned(p_au), .weight_unsigned(p_wu), .act_int4_en(p_i4),
        .act_in(a_8_16), .psum_in(p_32b), .act_out(), .psum_out(po_8x16),
        .weight_shift_in(w_8_16), .weight_shift_out(), .weight_shift_en(p_wse), .swap_weights(p_sw)
    );

    // =========================================================================
    // Full 64-PE npu_wrapper DUT for Multi-Precision & Cohort-3 Verification
    // =========================================================================
    logic                   npu_array_en, npu_psum_sys_en, npu_psum_lut_en;
    logic                   npu_act_uns, npu_wgt_uns, npu_int4_en;
    logic [1:0]             npu_psum_shift;
    logic [1:0]             npu_rdata_mode;
    logic [7:0][3:0]        npu_xbar_sel;
    logic signed [7:0][7:0] npu_w_shift_in;
    logic [7:0]             npu_w_shift_en;
    logic                   npu_swap_w;
    logic [29:0]            npu_q_in;
    logic                   npu_q_en;
    logic                   npu_skew_en, npu_bank_swap;
    logic [8:0]             npu_pa_addr, npu_pb_addr;
    logic [7:0]             npu_pa_we,   npu_pb_we;
    logic signed [31:0]     npu_pa_wdata, npu_pb_wdata;
    logic [2:0]             npu_pa_rsel, npu_pb_rsel;
    wire  signed [31:0]     npu_pa_rdata, npu_pb_rdata;
    logic [7:0]             npu_act_we;
    logic [7:0][9:0]        npu_act_addr;
    logic signed [7:0][7:0] npu_act_wdata;
    wire  signed [7:0][7:0] npu_act_rdata;

    npu_wrapper #(.ENABLE_INT4_MAC(1'b1), .ACT_DUAL_PORT(1'b0)) u_npu (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .array_en            (npu_array_en),
        .psum_systolic_en    (npu_psum_sys_en),
        .psum_lut_en         (npu_psum_lut_en),
        .act_unsigned        (npu_act_uns),
        .weight_unsigned     (npu_wgt_uns),
        .act_int4_en         (npu_int4_en),
        .psum_in_shift       (npu_psum_shift),
        .psum_rdata_mode     (npu_rdata_mode),
        .crossbar_sel        (npu_xbar_sel),
        .weight_shift_in     (npu_w_shift_in),
        .weight_shift_en     (npu_w_shift_en),
        .swap_weights        (npu_swap_w),
        .quant_shift_in      (npu_q_in),
        .quant_shift_en      (npu_q_en),
        .psum_skew_en        (npu_skew_en),
        .compute_bank_swap   (npu_bank_swap),
        .psum_A_addr         (npu_pa_addr),
        .psum_A_we           (npu_pa_we),
        .psum_A_re           (1'b1),
        .psum_A_wdata        (npu_pa_wdata),
        .psum_A_read_bank_sel(npu_pa_rsel),
        .psum_A_rdata        (npu_pa_rdata),
        .psum_B_addr         (npu_pb_addr),
        .psum_B_we           (npu_pb_we),
        .psum_B_re           (1'b1),
        .psum_B_wdata        (npu_pb_wdata),
        .psum_B_read_bank_sel(npu_pb_rsel),
        .psum_B_rdata        (npu_pb_rdata),
        .ext_act_sram_we     (npu_act_we),
        .ext_act_sram_re     (8'hFF),
        .ext_act_sram_addr   (npu_act_addr),
        .ext_act_sram_waddr  ('0),
        .ext_act_sram_wdata  (npu_act_wdata),
        .act_sram_rdata      (npu_act_rdata)
    );

    // =========================================================================
    // Perimeter BEL Harness (1P Default-0 & 2P Bypass/Lock) + 2P npu_wrapper DUT
    // =========================================================================
    logic        [7:0]       h_pmod_i, h_fab_pmod_o, h_fab_pmod_oe;
    wire         [7:0]       h1_pmod_o, h1_pmod_oe, h1_fab_pmod_i;
    wire         [7:0]       h2_pmod_o, h2_pmod_oe, h2_fab_pmod_i;
    wire         [7:0]       h_lock_pmod_oe;
    logic        [3:0][7:0]  h_soc_dbg_out, h_fab_dbg_in;
    logic        [3:0]       h_soc_rst_n,   h_fab_irq;
    wire         [3:0][7:0]  h1_soc_dbg_in, h1_fab_dbg_out;
    wire         [3:0]       h1_soc_irq,    h1_fab_rst_n;
    wire         [3:0][7:0]  h2_soc_dbg_in, h2_fab_dbg_out;
    wire         [3:0]       h2_soc_irq,    h2_fab_rst_n;

    logic                    h_fab_arr_en, h_fab_sys_en, h_fab_lut_en, h_fab_skew_en, h_fab_bswap, h_fab_sw_w;
    logic        [29:0]      h_fab_q_in;
    logic                    h_fab_q_en, h_fab_a_uns, h_fab_w_uns, h_fab_i4_en;
    logic        [1:0]       h_fab_pshift, h_fab_rmode;
    logic        [7:0][3:0]  h_fab_xbar;
    logic signed [7:0][7:0]  h_fab_win;
    logic        [7:0]       h_fab_wse, h_fab_act_we, h_fab_act_re;
    logic        [7:0][9:0]  h_fab_act_raddr_1p, h_fab_act_waddr_1p;
    logic        [7:0][8:0]  h_fab_act_raddr,    h_fab_act_waddr;
    logic        [7:0][7:0]  h_fab_act_wdata;
    logic        [8:0]       h_fab_pa_addr, h_fab_pb_addr;
    logic        [7:0]       h_fab_pa_we,   h_fab_pb_we;
    logic                    h_fab_pa_re,   h_fab_pb_re;
    logic signed [31:0]      h_fab_pa_wdata, h_fab_pb_wdata;
    logic        [2:0]       h_fab_pa_rsel,  h_fab_pb_rsel;

    wire         [7:0]       h1_act_clk;
    wire                     h1_arr_en, h1_sys_en, h1_lut_en, h1_skew_en, h1_bswap, h1_sw_w, h1_q_en;
    wire                     h1_a_uns, h1_w_uns, h1_i4_en;
    wire         [1:0]       h1_pshift, h1_rmode;
    wire         [29:0]      h1_q_in;
    wire         [7:0][3:0]  h1_xbar;
    wire signed  [7:0][7:0]  h1_win;
    wire         [7:0]       h1_wse, h1_act_we, h1_act_re;
    wire         [7:0][9:0]  h1_act_raddr, h1_act_waddr;
    wire         [7:0][7:0]  h1_act_wdata, h1_fab_act_rdata;
    wire         [8:0]       h1_pa_addr, h1_pb_addr;
    wire         [7:0]       h1_pa_we,   h1_pb_we;
    wire                     h1_pa_re,   h1_pb_re;
    wire signed  [31:0]      h1_pa_wdata, h1_pb_wdata, h1_fab_pa_rdata, h1_fab_pb_rdata;
    wire         [2:0]       h1_pa_rsel,  h1_pb_rsel;

    wire         [7:0]       h2_act_clk;
    wire                     h2_arr_en, h2_sys_en, h2_lut_en, h2_skew_en, h2_bswap, h2_sw_w, h2_q_en;
    wire                     h2_a_uns, h2_w_uns, h2_i4_en;
    wire         [1:0]       h2_pshift, h2_rmode;
    wire         [29:0]      h2_q_in;
    wire         [7:0][3:0]  h2_xbar;
    wire signed  [7:0][7:0]  h2_win;
    wire         [7:0]       h2_wse, h2_act_we, h2_act_re;
    wire         [7:0][8:0]  h2_act_raddr, h2_act_waddr;
    wire         [7:0][7:0]  h2_act_wdata, h2_npu_act_rdata, h2_fab_act_rdata;
    wire         [8:0]       h2_pa_addr, h2_pb_addr;
    wire         [7:0]       h2_pa_we,   h2_pb_we;
    wire                     h2_pa_re,   h2_pb_re;
    wire signed  [31:0]      h2_pa_wdata, h2_pb_wdata, h2_npu_pa_rdata, h2_npu_pb_rdata, h2_fab_pa_rdata, h2_fab_pb_rdata;
    wire         [2:0]       h2_pa_rsel,  h2_pb_rsel;

    wire                     hl_q_en, hl_pa_re, hl_pb_re;
    wire         [7:0]       hl_act_we, hl_act_re, hl_wse, hl_pa_we, hl_pb_we;

    // 1P Default-0 Harness (all ConfigBits == 0 -> registered, unlocked, PMOD all-inputs)
    efpga_boundary_harness #(
        .ACT_DUAL_PORT(1'b0)
    ) u_harness_1p_default (
        .clk_i(clk),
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
        .pmod_io_i(h_pmod_i), .pmod_io_o(h1_pmod_o), .pmod_io_oe_o(h1_pmod_oe),
        .soc_debug_out_i(h_soc_dbg_out), .soc_debug_in_o(h1_soc_dbg_in),
        .soc_usr_irq_o(h1_soc_irq), .soc_slot_soft_rst_n_i(h_soc_rst_n),
        .npu_act_clk(h1_act_clk), .npu_array_en(h1_arr_en), .npu_psum_systolic_en(h1_sys_en),
        .npu_psum_lut_en(h1_lut_en), .npu_psum_skew_en(h1_skew_en), .npu_compute_bank_swap(h1_bswap),
        .npu_swap_weights(h1_sw_w), .npu_quant_shift_in(h1_q_in), .npu_quant_shift_en(h1_q_en),
        .npu_act_unsigned(h1_a_uns), .npu_weight_unsigned(h1_w_uns), .npu_act_int4_en(h1_i4_en),
        .npu_psum_in_shift(h1_pshift), .npu_psum_rdata_mode(h1_rmode),
        .npu_crossbar_sel(h1_xbar), .npu_weight_shift_in(h1_win), .npu_weight_shift_en(h1_wse),
        .npu_ext_act_sram_we(h1_act_we), .npu_ext_act_sram_re(h1_act_re), .npu_ext_act_sram_addr(h1_act_raddr), .npu_ext_act_sram_waddr(h1_act_waddr),
        .npu_ext_act_sram_wdata(h1_act_wdata), .npu_act_sram_rdata(h_fab_act_wdata),
        .npu_psum_A_addr(h1_pa_addr), .npu_psum_A_we(h1_pa_we), .npu_psum_A_re(h1_pa_re), .npu_psum_A_wdata(h1_pa_wdata),
        .npu_psum_A_read_bank_sel(h1_pa_rsel), .npu_psum_A_rdata(h_fab_pa_wdata),
        .npu_psum_B_addr(h1_pb_addr), .npu_psum_B_we(h1_pb_we), .npu_psum_B_re(h1_pb_re), .npu_psum_B_wdata(h1_pb_wdata),
        .npu_psum_B_read_bank_sel(h1_pb_rsel), .npu_psum_B_rdata(h_fab_pb_wdata),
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
        .fab_pmod_i(h1_fab_pmod_i), .fab_pmod_o(h_fab_pmod_o), .fab_pmod_oe(h_fab_pmod_oe),
        .fab_npu_array_en(h_fab_arr_en), .fab_npu_psum_systolic_en(h_fab_sys_en), .fab_npu_psum_lut_en(h_fab_lut_en),
        .fab_npu_psum_skew_en(h_fab_skew_en), .fab_npu_compute_bank_swap(h_fab_bswap), .fab_npu_swap_weights(h_fab_sw_w),
        .fab_npu_quant_shift_in(h_fab_q_in), .fab_npu_quant_shift_en(h_fab_q_en),
        .fab_npu_act_unsigned(h_fab_a_uns), .fab_npu_weight_unsigned(h_fab_w_uns), .fab_npu_act_int4_en(h_fab_i4_en),
        .fab_npu_psum_in_shift(h_fab_pshift), .fab_npu_psum_rdata_mode(h_fab_rmode),
        .fab_crossbar_sel(h_fab_xbar), .fab_weight_shift_in(h_fab_win), .fab_weight_shift_en(h_fab_wse),
        .fab_ext_act_sram_we(h_fab_act_we), .fab_ext_act_sram_re(h_fab_act_re), .fab_ext_act_sram_addr(h_fab_act_raddr_1p), .fab_ext_act_sram_waddr(h_fab_act_waddr_1p),
        .fab_ext_act_sram_wdata(h_fab_act_wdata), .fab_act_sram_rdata(h1_fab_act_rdata),
        .fab_psum_A_addr(h_fab_pa_addr), .fab_psum_A_we(h_fab_pa_we), .fab_psum_A_re(h_fab_pa_re), .fab_psum_A_wdata(h_fab_pa_wdata),
        .fab_psum_A_read_bank_sel(h_fab_pa_rsel), .fab_psum_A_rdata(h1_fab_pa_rdata),
        .fab_psum_B_addr(h_fab_pb_addr), .fab_psum_B_we(h_fab_pb_we), .fab_psum_B_re(h_fab_pb_re), .fab_psum_B_wdata(h_fab_pb_wdata),
        .fab_psum_B_read_bank_sel(h_fab_pb_rsel), .fab_psum_B_rdata(h1_fab_pb_rdata),
        .fab_debug_out_o(h1_fab_dbg_out), .fab_debug_in_i(h_fab_dbg_in),
        .fab_usr_irq_i(h_fab_irq), .fab_slot_soft_rst_n_o(h1_fab_rst_n)
    );

    // 2P Bypass Harness (BYPASS_IN_REG=1, BYPASS_OUT_REG=1, DYNAMIC RE, DYNAMIC_OE_EN=1; BYPASS_RST=0/BYPASS_IRQ=0 on slot 0 to verify independence!)
    efpga_boundary_harness #(
        .ACT_DUAL_PORT(1'b1),
        .CFG_SLICE    ({8{11'b00_1_1000_0000}}),
        .CFG_ACCUM_A  (12'b00_11_0000_0000),
        .CFG_ACCUM_B  (12'b00_11_0000_0000),
        .CFG_NPU_CTRL (12'b1000_0000_0000),
        .CFG_DEBUG    ({6'b11_1100, 6'b11_1100, 6'b11_1100, 6'b11_0000}),
        .CFG_PMOD     (13'b0_0_00000000_1_1_1)
    ) u_harness_2p_bypass (
        .clk_i(clk),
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
        .pmod_io_i(h_pmod_i), .pmod_io_o(h2_pmod_o), .pmod_io_oe_o(h2_pmod_oe),
        .soc_debug_out_i(h_soc_dbg_out), .soc_debug_in_o(h2_soc_dbg_in),
        .soc_usr_irq_o(h2_soc_irq), .soc_slot_soft_rst_n_i(h_soc_rst_n),
        .npu_act_clk(h2_act_clk), .npu_array_en(h2_arr_en), .npu_psum_systolic_en(h2_sys_en),
        .npu_psum_lut_en(h2_lut_en), .npu_psum_skew_en(h2_skew_en), .npu_compute_bank_swap(h2_bswap),
        .npu_swap_weights(h2_sw_w), .npu_quant_shift_in(h2_q_in), .npu_quant_shift_en(h2_q_en),
        .npu_act_unsigned(h2_a_uns), .npu_weight_unsigned(h2_w_uns), .npu_act_int4_en(h2_i4_en),
        .npu_psum_in_shift(h2_pshift), .npu_psum_rdata_mode(h2_rmode),
        .npu_crossbar_sel(h2_xbar), .npu_weight_shift_in(h2_win), .npu_weight_shift_en(h2_wse),
        .npu_ext_act_sram_we(h2_act_we), .npu_ext_act_sram_re(h2_act_re), .npu_ext_act_sram_addr(h2_act_raddr), .npu_ext_act_sram_waddr(h2_act_waddr),
        .npu_ext_act_sram_wdata(h2_act_wdata), .npu_act_sram_rdata(h2_npu_act_rdata),
        .npu_psum_A_addr(h2_pa_addr), .npu_psum_A_we(h2_pa_we), .npu_psum_A_re(h2_pa_re), .npu_psum_A_wdata(h2_pa_wdata),
        .npu_psum_A_read_bank_sel(h2_pa_rsel), .npu_psum_A_rdata(h2_npu_pa_rdata),
        .npu_psum_B_addr(h2_pb_addr), .npu_psum_B_we(h2_pb_we), .npu_psum_B_re(h2_pb_re), .npu_psum_B_wdata(h2_pb_wdata),
        .npu_psum_B_read_bank_sel(h2_pb_rsel), .npu_psum_B_rdata(h2_npu_pb_rdata),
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
        .fab_pmod_i(h2_fab_pmod_i), .fab_pmod_o(h_fab_pmod_o), .fab_pmod_oe(h_fab_pmod_oe),
        .fab_npu_array_en(h_fab_arr_en), .fab_npu_psum_systolic_en(h_fab_sys_en), .fab_npu_psum_lut_en(h_fab_lut_en),
        .fab_npu_psum_skew_en(h_fab_skew_en), .fab_npu_compute_bank_swap(h_fab_bswap), .fab_npu_swap_weights(h_fab_sw_w),
        .fab_npu_quant_shift_in(h_fab_q_in), .fab_npu_quant_shift_en(h_fab_q_en),
        .fab_npu_act_unsigned(h_fab_a_uns), .fab_npu_weight_unsigned(h_fab_w_uns), .fab_npu_act_int4_en(h_fab_i4_en),
        .fab_npu_psum_in_shift(h_fab_pshift), .fab_npu_psum_rdata_mode(h_fab_rmode),
        .fab_crossbar_sel(h_fab_xbar), .fab_weight_shift_in(h_fab_win), .fab_weight_shift_en(h_fab_wse),
        .fab_ext_act_sram_we(h_fab_act_we), .fab_ext_act_sram_re(h_fab_act_re), .fab_ext_act_sram_addr(h_fab_act_raddr), .fab_ext_act_sram_waddr(h_fab_act_waddr),
        .fab_ext_act_sram_wdata(h_fab_act_wdata), .fab_act_sram_rdata(h2_fab_act_rdata),
        .fab_psum_A_addr(h_fab_pa_addr), .fab_psum_A_we(h_fab_pa_we), .fab_psum_A_re(h_fab_pa_re), .fab_psum_A_wdata(h_fab_pa_wdata),
        .fab_psum_A_read_bank_sel(h_fab_pa_rsel), .fab_psum_A_rdata(h2_fab_pa_rdata),
        .fab_psum_B_addr(h_fab_pb_addr), .fab_psum_B_we(h_fab_pb_we), .fab_psum_B_re(h_fab_pb_re), .fab_psum_B_wdata(h_fab_pb_wdata),
        .fab_psum_B_read_bank_sel(h_fab_pb_rsel), .fab_psum_B_rdata(h2_fab_pb_rdata),
        .fab_debug_out_o(h2_fab_dbg_out), .fab_debug_in_i(h_fab_dbg_in),
        .fab_usr_irq_i(h_fab_irq), .fab_slot_soft_rst_n_o(h2_fab_rst_n)
    );

    // True Dual-Port (ACT_DUAL_PORT=1) npu_wrapper wired to u_harness_2p_bypass
    npu_wrapper #(.ENABLE_INT4_MAC(1'b1), .ACT_DUAL_PORT(1'b1)) u_npu_2p (
        .clk_i               (clk),
        .act_clk_i           (h2_act_clk),
        .array_en            (h2_arr_en),
        .psum_systolic_en    (h2_sys_en),
        .psum_lut_en         (h2_lut_en),
        .act_unsigned        (h2_a_uns),
        .weight_unsigned     (h2_w_uns),
        .act_int4_en         (h2_i4_en),
        .psum_in_shift       (h2_pshift),
        .psum_rdata_mode     (h2_rmode),
        .crossbar_sel        (h2_xbar),
        .weight_shift_in     (h2_win),
        .weight_shift_en     (h2_wse),
        .swap_weights        (h2_sw_w),
        .quant_shift_in      (h2_q_in),
        .quant_shift_en      (h2_q_en),
        .psum_skew_en        (h2_skew_en),
        .compute_bank_swap   (h2_bswap),
        .psum_A_addr         (h2_pa_addr),
        .psum_A_we           (h2_pa_we),
        .psum_A_re           (h2_pa_re),
        .psum_A_wdata        (h2_pa_wdata),
        .psum_A_read_bank_sel(h2_pa_rsel),
        .psum_A_rdata        (h2_npu_pa_rdata),
        .psum_B_addr         (h2_pb_addr),
        .psum_B_we           (h2_pb_we),
        .psum_B_re           (h2_pb_re),
        .psum_B_wdata        (h2_pb_wdata),
        .psum_B_read_bank_sel(h2_pb_rsel),
        .psum_B_rdata        (h2_npu_pb_rdata),
        .ext_act_sram_we     (h2_act_we),
        .ext_act_sram_re     (h2_act_re),
        .ext_act_sram_addr   (h2_act_raddr),
        .ext_act_sram_waddr  (h2_act_waddr),
        .ext_act_sram_wdata  (h2_act_wdata),
        .act_sram_rdata      (h2_npu_act_rdata)
    );

    // Lock-Testing Harness Instance (WRITE_LOCK=1, WEIGHT_LOCK=1, QUANT_LOCK=1, READ_LOCK on Slices 0..3 & Accum A, ALWAYS_RE on Slices 4..7 & Accum B)
    efpga_boundary_harness #(
        .ACT_DUAL_PORT(1'b0),
        .CFG_SLICE    ({ {4{11'b11_1_0110_0000}}, {4{11'b01_1_0110_0000}} }),
        .CFG_ACCUM_A  (12'b01_10_1111_0000),
        .CFG_ACCUM_B  (12'b11_10_0000_1111),
        .CFG_NPU_CTRL (12'b1000_0000_0010),
        .CFG_PMOD     ({2'b00, 8'hA5, 1'b0, 1'b1, 1'b0})
    ) u_harness_locks (
        .clk_i(clk),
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
        .pmod_io_i(h_pmod_i), .pmod_io_o(), .pmod_io_oe_o(h_lock_pmod_oe),
        .soc_debug_out_i(h_soc_dbg_out), .soc_debug_in_o(), .soc_usr_irq_o(), .soc_slot_soft_rst_n_i(h_soc_rst_n),
        .npu_act_clk(), .npu_array_en(), .npu_psum_systolic_en(), .npu_psum_lut_en(), .npu_psum_skew_en(),
        .npu_compute_bank_swap(), .npu_swap_weights(), .npu_quant_shift_in(), .npu_quant_shift_en(hl_q_en),
        .npu_act_unsigned(), .npu_weight_unsigned(), .npu_act_int4_en(), .npu_psum_in_shift(), .npu_psum_rdata_mode(),
        .npu_crossbar_sel(), .npu_weight_shift_in(), .npu_weight_shift_en(hl_wse),
        .npu_ext_act_sram_we(hl_act_we), .npu_ext_act_sram_re(hl_act_re), .npu_ext_act_sram_addr(), .npu_ext_act_sram_waddr(),
        .npu_ext_act_sram_wdata(), .npu_act_sram_rdata('0),
        .npu_psum_A_addr(), .npu_psum_A_we(hl_pa_we), .npu_psum_A_re(hl_pa_re), .npu_psum_A_wdata(), .npu_psum_A_read_bank_sel(), .npu_psum_A_rdata(32'sd0),
        .npu_psum_B_addr(), .npu_psum_B_we(hl_pb_we), .npu_psum_B_re(hl_pb_re), .npu_psum_B_wdata(), .npu_psum_B_read_bank_sel(), .npu_psum_B_rdata(32'sd0),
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
        .fab_pmod_i(), .fab_pmod_o(h_fab_pmod_o), .fab_pmod_oe(h_fab_pmod_oe),
        .fab_npu_array_en(h_fab_arr_en), .fab_npu_psum_systolic_en(h_fab_sys_en), .fab_npu_psum_lut_en(h_fab_lut_en),
        .fab_npu_psum_skew_en(h_fab_skew_en), .fab_npu_compute_bank_swap(h_fab_bswap), .fab_npu_swap_weights(h_fab_sw_w),
        .fab_npu_quant_shift_in(h_fab_q_in), .fab_npu_quant_shift_en(h_fab_q_en),
        .fab_npu_act_unsigned(h_fab_a_uns), .fab_npu_weight_unsigned(h_fab_w_uns), .fab_npu_act_int4_en(h_fab_i4_en),
        .fab_npu_psum_in_shift(h_fab_pshift), .fab_npu_psum_rdata_mode(h_fab_rmode),
        .fab_crossbar_sel(h_fab_xbar), .fab_weight_shift_in(h_fab_win), .fab_weight_shift_en(h_fab_wse),
        .fab_ext_act_sram_we(h_fab_act_we), .fab_ext_act_sram_re(h_fab_act_re), .fab_ext_act_sram_addr(h_fab_act_raddr_1p), .fab_ext_act_sram_waddr(h_fab_act_waddr_1p),
        .fab_ext_act_sram_wdata(h_fab_act_wdata), .fab_act_sram_rdata(),
        .fab_psum_A_addr(h_fab_pa_addr), .fab_psum_A_we(h_fab_pa_we), .fab_psum_A_re(h_fab_pa_re), .fab_psum_A_wdata(h_fab_pa_wdata),
        .fab_psum_A_read_bank_sel(h_fab_pa_rsel), .fab_psum_A_rdata(),
        .fab_psum_B_addr(h_fab_pb_addr), .fab_psum_B_we(h_fab_pb_we), .fab_psum_B_re(h_fab_pb_re), .fab_psum_B_wdata(h_fab_pb_wdata),
        .fab_psum_B_read_bank_sel(h_fab_pb_rsel), .fab_psum_B_rdata(),
        .fab_debug_out_o(), .fab_debug_in_i(h_fab_dbg_in), .fab_usr_irq_i(h_fab_irq), .fab_slot_soft_rst_n_o()
    );

    // Helper tasks for npu_wrapper Column-0 and Full-8-Column Skewed Multi-Precision Passes
    task automatic npu_write_psum(input bit is_B, input int col, input logic [8:0] addr, input logic [31:0] val);
        begin
            @(negedge clk);
            npu_psum_sys_en = 1'b0;
            npu_skew_en     = 1'b0;
            if (!is_B) begin
                npu_pa_addr = addr; npu_pa_wdata = val; npu_pa_we = (8'h01 << col); npu_pb_we = 8'h00;
            end else begin
                npu_pb_addr = addr; npu_pb_wdata = val; npu_pb_we = (8'h01 << col); npu_pa_we = 8'h00;
            end
            @(negedge clk);
            npu_pa_we = 8'h00; npu_pb_we = 8'h00;
        end
    endtask

    task automatic npu_read_psum(input bit is_B, input int col, input logic [8:0] addr, output logic [31:0] val);
        begin
            @(negedge clk);
            npu_psum_sys_en = 1'b0;
            npu_skew_en     = 1'b0;
            npu_rdata_mode  = 2'b00;
            if (!is_B) begin
                npu_pa_rsel = 3'(col); npu_pa_addr = addr;
            end else begin
                npu_pb_rsel = 3'(col); npu_pb_addr = addr;
            end
            @(posedge clk); #0.2;
            val = is_B ? npu_pb_rdata : npu_pa_rdata;
        end
    endtask

    task automatic npu_load_act_word_at(input logic [9:0] base_addr, input logic [7:0] act_vec [0:7]);
        begin
            @(negedge clk);
            npu_act_we = 8'hFF;
            for (int r = 0; r < 8; r++) begin
                npu_act_addr[r]  = base_addr;
                npu_act_wdata[r] = act_vec[r];
                npu_xbar_sel[r]  = 4'b1000;
            end
            @(negedge clk);
            for (int r = 0; r < 8; r++) begin
                npu_act_addr[r]  = base_addr + 10'd1;
                npu_act_wdata[r] = 8'h00;
            end
            @(negedge clk);
            npu_act_we = 8'h00;
        end
    endtask

    task automatic npu_load_act_word0(input logic [7:0] act_vec [0:7]);
        begin
            npu_load_act_word_at(10'd0, act_vec);
        end
    endtask

    task automatic npu_load_col0_weights(input logic [7:0] w_col0 [0:7]);
        begin
            @(negedge clk);
            npu_array_en = 1'b0;
            for (int s = 0; s < 7; s++) begin
                npu_w_shift_in = '0;
                npu_w_shift_en = 8'hFF;
                @(negedge clk);
            end
            for (int r = 0; r < 8; r++) npu_w_shift_in[r] = w_col0[r];
            npu_w_shift_en = 8'hFF;
            @(negedge clk);
            npu_w_shift_en = 8'h00;
            npu_swap_w     = 1'b1;
            @(negedge clk);
            npu_swap_w     = 1'b0;
            repeat (15) @(negedge clk);
        end
    endtask

    // Exercises unified k=0 launch (act_addr + psum_A_addr + bank_swap + mode) -> k=9 writeback timing!
    task automatic npu_run_col0_cohort_pass_at(
        input bit         src_is_B,
        input logic [8:0] addr,
        input logic [9:0] act_base,
        input logic [7:0] act_vec [0:7],
        input bit         a_uns,
        input bit         w_uns,
        input bit         i4_en,
        input logic [1:0] pshift
    );
        begin
            npu_load_act_word_at(act_base, act_vec);

            // Cycles k = 0 .. 9:
            //   Unified k = 0 launch for activation read, PSUM read, bank_swap, and precision/shift controls.
            //   With V2-PSUM1, Port A is ALWAYS systolic read (we=0) and Port B is ALWAYS systolic write!
            for (int k = 0; k <= 9; k++) begin
                @(negedge clk);
                if (k == 0) begin
                    npu_array_en    = 1'b1;
                    npu_psum_sys_en = 1'b1;
                    npu_skew_en     = 1'b0;
                    npu_bank_swap   = src_is_B;
                    npu_act_uns     = a_uns;
                    npu_wgt_uns     = w_uns;
                    npu_int4_en     = i4_en;
                    npu_psum_shift  = pshift;
                end
                npu_pa_addr = addr;
                npu_pa_we   = 8'h00;

                for (int r = 0; r < 8; r++) begin
                    if (k == r) begin
                        npu_act_addr[r] = act_base;
                        npu_xbar_sel[r] = 4'(r);
                    end else begin
                        npu_act_addr[r] = act_base + 10'd1;
                        npu_xbar_sel[r] = 4'b1000;
                    end
                end

                if (k == 9) begin
                    npu_pb_addr = addr;
                    npu_pb_we   = 8'h01;
                end else begin
                    npu_pb_we   = 8'h00;
                end
            end

            @(negedge clk);
            npu_array_en    = 1'b0;
            npu_psum_sys_en = 1'b0;
            npu_pa_we       = 8'h00;
            npu_pb_we       = 8'h00;
        end
    endtask

    task automatic npu_run_col0_cohort_pass(
        input bit         src_is_B,
        input logic [8:0] addr,
        input logic [7:0] act_vec [0:7],
        input bit         a_uns,
        input bit         w_uns,
        input bit         i4_en,
        input logic [1:0] pshift
    );
        begin
            npu_run_col0_cohort_pass_at(src_is_B, addr, 10'd0, act_vec, a_uns, w_uns, i4_en, pshift);
        end
    endtask

    int errors = 0;

    initial begin
        int unsigned seed;
        logic [31:0] exp32, got32;
        logic [17:0] exp18;
        logic [15:0] exp16;
        logic [39:0] exp40;

        seed = 32'hC0C0_2026;
        rst_n = 1'b0;

        act_uns_8 = 0; wgt_uns_8 = 0; int4_en_8 = 0;
        act_in_8 = '0; w_in_8 = '0; psum_in_8 = '0;
        w_shift_en_8 = 0; swap_w_8 = 0;
        p_au = 0; p_wu = 0; p_i4 = 0; p_wse = 0; p_sw = 0;
        a_4 = '0; w_4 = '0; p_16 = '0;
        a_16 = '0; w_16 = '0; p_40 = '0;
        a_16_8 = '0; w_16_8 = '0; p_32a = '0;
        a_8_16 = '0; w_8_16 = '0; p_32b = '0;

        npu_array_en = 0; npu_psum_sys_en = 0; npu_psum_lut_en = 0;
        npu_act_uns = 0; npu_wgt_uns = 0; npu_int4_en = 0; npu_psum_shift = 2'b00; npu_rdata_mode = 2'b00;
        npu_xbar_sel = '0; npu_w_shift_in = '0; npu_w_shift_en = '0; npu_swap_w = 0;
        npu_q_in = '0; npu_q_en = 0; npu_skew_en = 0; npu_bank_swap = 0;
        npu_pa_addr = '0; npu_pb_addr = '0; npu_pa_we = '0; npu_pb_we = '0;
        npu_pa_wdata = '0; npu_pb_wdata = '0; npu_pa_rsel = '0; npu_pb_rsel = '0;
        npu_act_we = '0; npu_act_addr = '0; npu_act_wdata = '0;

        h_pmod_i = 8'h00; h_fab_pmod_o = 8'h00; h_fab_pmod_oe = 8'h00;
        h_soc_dbg_out = '0; h_fab_dbg_in = '0; h_soc_rst_n = 4'hF; h_fab_irq = 4'h0;
        h_fab_arr_en = 0; h_fab_sys_en = 0; h_fab_lut_en = 0; h_fab_skew_en = 0; h_fab_bswap = 0; h_fab_sw_w = 0;
        h_fab_q_in = '0; h_fab_q_en = 0; h_fab_a_uns = 0; h_fab_w_uns = 0; h_fab_i4_en = 0;
        h_fab_pshift = 2'b00; h_fab_rmode = 2'b00;
        h_fab_xbar = '0; h_fab_win = '0; h_fab_wse = '0; h_fab_act_we = '0; h_fab_act_re = 8'hFF;
        h_fab_act_raddr = '0; h_fab_act_waddr = '0; h_fab_act_wdata = '0;
        h_fab_pa_addr = '0; h_fab_pb_addr = '0; h_fab_pa_we = '0; h_fab_pb_we = '0; h_fab_pa_re = 1'b1; h_fab_pb_re = 1'b1;
        h_fab_pa_wdata = '0; h_fab_pb_wdata = '0; h_fab_pa_rsel = '0; h_fab_pb_rsel = '0;

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        $display("=====================================================================================");
        $display("   NPU V2 EXHAUSTIVE PE & 4-BIT TO 64-BIT MULTI-PRECISION REGRESSION                 ");
        $display("=====================================================================================");

        // =====================================================================
        // PHASE 1: Exhaustive 2^19 = 524,288 Sweep on 8x8 PEs (1-cycle MAC)
        // =====================================================================
        $display("[V2-TB] Phase 1: Exhaustive 524,288-vector sweep on 8x8->32b (INT4=1,0) & 8x8->18b PEs...");
        for (int w_val = 0; w_val < 256; w_val++) begin
            @(negedge clk);
            w_in_8 = w_val[7:0]; w_shift_en_8 = 1'b1; swap_w_8 = 1'b0;
            @(negedge clk);
            w_shift_en_8 = 1'b0; swap_w_8 = 1'b1;
            @(negedge clk);
            swap_w_8 = 1'b0;

            for (int mode = 0; mode < 8; mode++) begin
                int4_en_8 = mode[2];
                wgt_uns_8 = mode[1];
                act_uns_8 = mode[0];

                for (int a_val = 0; a_val < 256; a_val++) begin
                    act_in_8  = a_val[7:0];
                    psum_in_8 = ((w_val * 32'h0101_0103) ^ (a_val * 32'h1020_4081) ^ (mode * 32'h5A5A_A5A5));
                    exp32     = golden_mac(8, 8, 32, a_val, w_val, psum_in_8, act_uns_8, wgt_uns_8, int4_en_8);
                    exp18     = golden_mac(8, 8, 18, a_val, w_val, psum_in_8[17:0], act_uns_8, wgt_uns_8, int4_en_8);
                    @(posedge clk); #0.2;

                    if (psum_out_i4_1 !== exp32) begin
                        $display("[FAIL] PE(8x8,INT4=1) w=%02x a=%02x mode=%03b p=%08x got=%08x exp=%08x",
                                 w_val, a_val, mode, psum_in_8, psum_out_i4_1, exp32);
                        errors++;
                        if (errors > 10) $fatal(1);
                    end
                    if (!int4_en_8 && (psum_out_i4_0 !== exp32)) begin
                        $display("[FAIL] PE(8x8,INT4=0) w=%02x a=%02x mode=%03b p=%08x got=%08x exp=%08x",
                                 w_val, a_val, mode, psum_in_8, psum_out_i4_0, exp32);
                        errors++;
                        if (errors > 10) $fatal(1);
                    end
                    if (psum_out_p18 !== exp18) begin
                        $display("[FAIL] PE(8x8,PSUM=18) w=%02x a=%02x mode=%03b got=%05x exp=%05x",
                                 w_val, a_val, mode, psum_out_p18, exp18);
                        errors++;
                        if (errors > 10) $fatal(1);
                    end
                    @(negedge clk);
                end
            end
        end
        $display("[V2-TB] Phase 1 PASS: 524,288 / 524,288 vectors bit-exact across INT4=1, INT4=0, and PSUM_WIDTH=18!");

        // =====================================================================
        // PHASE 2: Non-Default & Asymmetric (HA != HW) PE Parameterizations
        // =====================================================================
        $display("[V2-TB] Phase 2: Exhaustive 4x4->16b + 64,000-vector 16x16, 16x8, and 8x16 sweep...");
        for (int w4 = 0; w4 < 16; w4++) begin
            @(negedge clk); w_4 = w4[3:0]; p_wse = 1'b1; p_sw = 1'b0;
            @(negedge clk); p_wse = 1'b0;  p_sw = 1'b1;
            @(negedge clk); p_sw = 1'b0;
            for (int mode = 0; mode < 8; mode++) begin
                p_i4 = mode[2]; p_wu = mode[1]; p_au = mode[0];
                for (int a4 = 0; a4 < 16; a4++) begin
                    a_4   = a4[3:0];
                    p_16  = (w4 * 16'h1103) ^ (a4 * 16'h0517) ^ (mode * 16'h5AA5);
                    exp16 = golden_mac(4, 4, 16, a4, w4, p_16, p_au, p_wu, p_i4);
                    @(posedge clk); #0.2;
                    if (po_4x4 !== exp16) begin
                        $display("[FAIL] PE(4x4) w=%0x a=%0x mode=%03b got=%04x exp=%04x", w4, a4, mode, po_4x4, exp16);
                        errors++;
                        if (errors > 10) $fatal(1);
                    end
                    @(negedge clk);
                end
            end
        end

        for (int iter = 0; iter < 8000; iter++) begin
            logic [15:0] rw16, ra16;
            logic [7:0]  rw8,  ra8;
            logic [39:0] rp40;
            logic [31:0] rp32;

            if (iter < 64) begin
                case (iter[2:0])
                    3'd0: rw16 = 16'h0000; 3'd1: rw16 = 16'hFFFF; 3'd2: rw16 = 16'h8000; 3'd3: rw16 = 16'h7FFF;
                    3'd4: rw16 = 16'h8080; 3'd5: rw16 = 16'h7F7F; 3'd6: rw16 = 16'h807F; 3'd7: rw16 = 16'h7F80;
                endcase
                case (iter[5:3])
                    3'd0: ra16 = 16'h0000; 3'd1: ra16 = 16'hFFFF; 3'd2: ra16 = 16'h8000; 3'd3: ra16 = 16'h7FFF;
                    3'd4: ra16 = 16'h8080; 3'd5: ra16 = 16'h7F7F; 3'd6: ra16 = 16'h807F; 3'd7: ra16 = 16'h7F80;
                endcase
                rw8  = rw16[7:0] ^ rw16[15:8];
                ra8  = ra16[7:0] ^ ra16[15:8];
                rp32 = (iter[0]) ? 32'h8000_0000 : 32'h7FFF_FFFF;
                rp40 = {8'(iter), rp32};
            end else begin
                seed = seed * 32'd1664525 + 32'd1013904223; rw16 = seed[15:0]; rw8 = seed[23:16];
                seed = seed * 32'd1664525 + 32'd1013904223; ra16 = seed[15:0]; ra8 = seed[23:16];
                seed = seed * 32'd1664525 + 32'd1013904223; rp32 = seed;
                seed = seed * 32'd1664525 + 32'd1013904223; rp40 = {seed[7:0], rp32};
            end

            @(negedge clk);
            w_16 = rw16; w_16_8 = rw8; w_8_16 = rw16;
            a_16 = ra16; a_16_8 = ra16; a_8_16 = ra8;
            p_wse = 1'b1; p_sw = 1'b0;
            @(negedge clk);
            p_wse = 1'b0; p_sw = 1'b1; // Latches active_weight AND clocks ra* into act_out!
            @(negedge clk);
            p_sw = 1'b0;

            for (int mode = 0; mode < 8; mode++) begin
                logic [31:0] e16x8, e8x16;
                p_i4 = mode[2]; p_wu = mode[1]; p_au = mode[0];
                p_40 = rp40; p_32a = rp32; p_32b = rp32;
                exp40 = golden_mac(16, 16, 40, ra16, rw16, rp40, p_au, p_wu, p_i4);
                e16x8 = golden_mac(16,  8, 32, ra16,  rw8, rp32, p_au, p_wu, p_i4);
                e8x16 = golden_mac( 8, 16, 32,  ra8, rw16, rp32, p_au, p_wu, p_i4);
                @(posedge clk); #0.2;
                if (po_16x16 !== exp40 || po_16x8 !== e16x8 || po_8x16 !== e8x16) begin
                    $display("[FAIL] Asymmetric/Wide PE mismatch iter=%0d mode=%03b", iter, mode);
                    errors++;
                    if (errors > 10) $fatal(1);
                end
                @(negedge clk);
            end
        end
        $display("[V2-TB] Phase 2 PASS: All symmetric & rectangular (HA!=HW) parameterizations bit-exact!");

        // =====================================================================
        // PHASE 3: Full 32-Bit Accumulator Boundary & Cohort-3 Verification
        // =====================================================================
        $display("[V2-TB] Phase 3: Verifying full 32-bit accumulator extremes & Cohort-3 cycle-0 alignment on npu_wrapper...");
        begin
            logic [7:0] w8 [0:7];
            logic [7:0] a8 [0:7];

            // Unsigned 8b -> 0xFFFF_FFFF
            for (int r = 0; r < 8; r++) begin w8[r] = 8'hFF; a8[r] = 8'hFF; end
            npu_load_col0_weights(w8);
            npu_write_psum(1'b0, 0, 8'd0, 32'hFFFF_FFFF - 32'd520200);
            npu_run_col0_cohort_pass(1'b0, 8'd0, a8, 1'b1, 1'b1, 1'b0, 2'b00);
            npu_read_psum(1'b1, 0, 8'd0, got32);
            if (got32 !== 32'hFFFF_FFFF) begin $display("[FAIL] U8 0xFFFFFFFF got=%08x", got32); errors++; end

            // Signed 8b -> 0x7FFF_FFFF and 0x8000_0000
            for (int r = 0; r < 8; r++) begin w8[r] = 8'd127; a8[r] = 8'd127; end
            npu_load_col0_weights(w8);
            npu_write_psum(1'b0, 0, 8'd1, 32'h7FFF_FFFF - 32'd129032);
            npu_run_col0_cohort_pass(1'b0, 8'd1, a8, 1'b0, 1'b0, 1'b0, 2'b00);
            npu_read_psum(1'b1, 0, 8'd1, got32);
            if (got32 !== 32'h7FFF_FFFF) begin $display("[FAIL] S8 0x7FFFFFFF got=%08x", got32); errors++; end

            for (int r = 0; r < 8; r++) begin w8[r] = -8'sd128; a8[r] = 8'sd127; end
            npu_load_col0_weights(w8);
            npu_write_psum(1'b0, 0, 8'd2, 32'h8000_0000 + 32'd130048);
            npu_run_col0_cohort_pass(1'b0, 8'd2, a8, 1'b0, 1'b0, 1'b0, 2'b00);
            npu_read_psum(1'b1, 0, 8'd2, got32);
            if (got32 !== 32'h8000_0000) begin $display("[FAIL] S8 0x80000000 got=%08x", got32); errors++; end

            // W4A4 -> 0xFFFF_FFFF and 0x8000_0000
            for (int r = 0; r < 8; r++) begin w8[r] = 8'hFF; a8[r] = 8'hFF; end
            npu_load_col0_weights(w8);
            npu_write_psum(1'b0, 0, 8'd3, 32'hFFFF_FFFF - 32'd3600);
            npu_run_col0_cohort_pass(1'b0, 8'd3, a8, 1'b1, 1'b1, 1'b1, 2'b00);
            npu_read_psum(1'b1, 0, 8'd3, got32);
            if (got32 !== 32'hFFFF_FFFF) begin $display("[FAIL] U4 0xFFFFFFFF got=%08x", got32); errors++; end

            for (int r = 0; r < 8; r++) begin w8[r] = 8'h88; a8[r] = 8'h77; end
            npu_load_col0_weights(w8);
            npu_write_psum(1'b0, 0, 8'd4, 32'h8000_0000 + 32'd896);
            npu_run_col0_cohort_pass(1'b0, 8'd4, a8, 1'b0, 1'b0, 1'b1, 2'b00);
            npu_read_psum(1'b1, 0, 8'd4, got32);
            if (got32 !== 32'h8000_0000) begin $display("[FAIL] S4 0x80000000 got=%08x", got32); errors++; end
        end
        $display("[V2-TB] Phase 3 PASS: Full 32-bit accumulator boundaries & Cohort-3 alignment verified!");

        // =====================================================================
        // PHASE 4: Byte-Sliced 16b, 32b, and 64b (132b Exact) on npu_wrapper
        // =====================================================================
        $display("[V2-TB] Phase 4: Byte-sliced 16b, 32b, and 64b (exact 132b) S*S/S*U/U*S/U*U dot products...");
        for (int n_bytes_case = 0; n_bytes_case < 3; n_bytes_case++) begin
            automatic int NB = (n_bytes_case == 0) ? 2 : ((n_bytes_case == 1) ? 4 : 8);
            for (int smode = 0; smode < 4; smode++) begin
                automatic bit a_top_uns = smode[0];
                automatic bit w_top_uns = smode[1];
                for (int trial = 0; trial < 2; trial++) begin
                    logic [63:0]  A64 [0:7];
                    logic [63:0]  W64 [0:7];
                    logic [135:0] golden_136, hw_136;
                    bit cur_bank, ever_signed;

                    golden_136 = 136'd0;
                    hw_136     = 136'd0;

                    for (int k = 0; k < 8; k++) begin
                        logic [63:0] raw_a, raw_w;
                        if (trial == 0) begin
                            raw_a = (k[0]) ? 64'hFFFF_FFFF_FFFF_FFFF : 64'h8000_0000_0000_0001;
                            raw_w = (k[1]) ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h8000_0000_0000_0000;
                            if (NB < 8) begin
                                raw_a = (k[0]) ? ((64'd1 << (NB*8)) - 1) : (64'd1 << (NB*8 - 1));
                                raw_w = (k[1]) ? ((64'd1 << (NB*8 - 1)) - 1) : (64'd1 << (NB*8 - 1));
                            end
                        end else begin
                            seed = seed * 32'd1664525 + 32'd1013904223; raw_a[31:0]  = seed;
                            seed = seed * 32'd1664525 + 32'd1013904223; raw_a[63:32] = seed;
                            seed = seed * 32'd1664525 + 32'd1013904223; raw_w[31:0]  = seed;
                            seed = seed * 32'd1664525 + 32'd1013904223; raw_w[63:32] = seed;
                            if (NB < 8) begin
                                raw_a &= ((64'd1 << (NB*8)) - 1);
                                raw_w &= ((64'd1 << (NB*8)) - 1);
                            end
                        end
                        if (!a_top_uns && (NB < 8) && raw_a[NB*8 - 1]) A64[k] = raw_a | (~64'd0 << (NB*8));
                        else                                           A64[k] = raw_a;
                        if (!w_top_uns && (NB < 8) && raw_w[NB*8 - 1]) W64[k] = raw_w | (~64'd0 << (NB*8));
                        else                                           W64[k] = raw_w;

                        golden_136 = golden_136 + mul64_136(A64[k], W64[k], a_top_uns, w_top_uns);
                    end

                    npu_write_psum(1'b0, 0, 8'd10, 32'd0);
                    cur_bank    = 1'b0;
                    ever_signed = 1'b0;

                    for (int d = 0; d <= 2*NB - 2; d++) begin
                        bit first_in_deg;
                        first_in_deg = 1'b1;

                        for (int i = 0; i < NB; i++) begin
                            int j;
                            j = d - i;
                            if (j >= 0 && j < NB) begin
                                logic [7:0] w_slice [0:7];
                                logic [7:0] a_slice [0:7];
                                bit ai_uns, wj_uns;
                                logic [1:0] psh;

                                ai_uns = (i < NB - 1) ? 1'b1 : a_top_uns;
                                wj_uns = (j < NB - 1) ? 1'b1 : w_top_uns;
                                for (int k = 0; k < 8; k++) begin
                                    a_slice[k] = (A64[k] >> (8 * i)) & 8'hFF;
                                    w_slice[k] = (W64[k] >> (8 * j)) & 8'hFF;
                                end

                                if (d == 0 && first_in_deg) psh = 2'b00;
                                else if (first_in_deg)      psh = ever_signed ? 2'b10 : 2'b11;
                                else                        psh = 2'b00;

                                npu_load_col0_weights(w_slice);
                                npu_run_col0_cohort_pass(cur_bank, 8'd10, a_slice, ai_uns, wj_uns, 1'b0, psh);
                                cur_bank     = ~cur_bank;
                                first_in_deg = 1'b0;
                                if (!ai_uns || !wj_uns) ever_signed = 1'b1;
                            end
                        end

                        npu_read_psum(cur_bank, 0, 8'd10, got32);
                        if (d < 2*NB - 2) begin
                            hw_136[8*d +: 8] = got32[7:0];
                        end else begin
                            for (int bb = 8*d; bb < 136; bb++) begin
                                automatic int src_b = bb - 8*d;
                                hw_136[bb] = (src_b < 32) ? got32[src_b] : (ever_signed ? got32[31] : 1'b0);
                            end
                        end
                    end

                    if (hw_136 !== golden_136) begin
                        $display("[FAIL] Byte-sliced %0db mode=%02b trial=%0d got=%034x exp=%034x",
                                 NB*8, smode, trial, hw_136, golden_136);
                        errors++;
                        if (errors > 5) $fatal(1);
                    end
                end
            end
            $display("[V2-TB]   -> %0d-bit x %0d-bit byte-sliced (S*S/S*U/U*S/U*U): PASS!", NB*8, NB*8);
        end

        // =====================================================================
        // PHASE 5: Multi-Pass Native W4A4 Accumulation (K=128 Packed, S/U Modes)
        // =====================================================================
        $display("[V2-TB] Phase 5: Multi-pass native W4A4 accumulation (K=128 packed, 8 ping-pong passes, S*S/S*U/U*S/U*U)...");
        for (int smode = 0; smode < 4; smode++) begin
            automatic bit a_uns = smode[0];
            automatic bit w_uns = smode[1];
            for (int trial = 0; trial < 4; trial++) begin
                logic signed [31:0] golden_w4a4;
                bit cur_bank;

                golden_w4a4 = (trial[0]) ? 32'sd12345 : -32'sd54321;
                npu_write_psum(1'b0, 0, 8'd20, golden_w4a4);
                cur_bank = 1'b0;

                for (int p = 0; p < 8; p++) begin
                    logic [7:0] w_pack [0:7];
                    logic [7:0] a_pack [0:7];

                    for (int r = 0; r < 8; r++) begin
                        logic [3:0] a_lo, a_hi, w_lo, w_hi;
                        int va_lo, va_hi, vw_lo, vw_hi;

                        seed = seed * 32'd1664525 + 32'd1013904223;
                        a_lo = seed[3:0];
                        a_hi = seed[7:4];
                        w_lo = seed[11:8];
                        w_hi = seed[15:12];

                        a_pack[r] = {a_hi, a_lo};
                        w_pack[r] = {w_hi, w_lo};

                        va_lo = a_uns ? int'($unsigned(a_lo)) : int'($signed(a_lo));
                        va_hi = a_uns ? int'($unsigned(a_hi)) : int'($signed(a_hi));
                        vw_lo = w_uns ? int'($unsigned(w_lo)) : int'($signed(w_lo));
                        vw_hi = w_uns ? int'($unsigned(w_hi)) : int'($signed(w_hi));

                        golden_w4a4 = golden_w4a4 + (va_lo * vw_lo) + (va_hi * vw_hi);
                    end

                    npu_load_col0_weights(w_pack);
                    npu_run_col0_cohort_pass(cur_bank, 8'd20, a_pack, a_uns, w_uns, 1'b1, 2'b00);
                    cur_bank = ~cur_bank;
                end

                npu_read_psum(cur_bank, 0, 8'd20, got32);
                if (got32 !== golden_w4a4) begin
                    $display("[FAIL] W4A4 K=128 mode=%02b trial=%0d got=%08x exp=%08x",
                             smode, trial, got32, golden_w4a4);
                    errors++;
                    if (errors > 5) $fatal(1);
                end
            end
        end
        $display("[V2-TB]   -> W4A4 K=128 multi-pass accumulation (S*S/S*U/U*S/U*U): PASS!");

        // =====================================================================
        // PHASE 6: Full 8-Column Skewed psum_in_shift Wavefront Check
        // =====================================================================
        $display("[V2-TB] Phase 6: Verifying 8-column skewed psum_in_shift (pipe_psum_shift[1:7])...");
        begin
            // Preload 8 columns of Bank A addr 0 with distinct values, shift all 8 columns left by 8b
            // with psum_skew_en = 1, and dynamically switch psum_in_shift right after addr 0!
            for (int c = 0; c < 8; c++) begin
                npu_write_psum(1'b0, c, 8'd0, 32'h0001_0200 + c);
                npu_write_psum(1'b0, c, 8'd1, 32'h0000_5500 + c);
            end
            // Zero weights so array_psum_out == skewed & pre-shifted psum_in!
            @(negedge clk);
            npu_w_shift_in = '0; npu_w_shift_en = 8'hFF;
            repeat (8) @(negedge clk);
            npu_w_shift_en = 8'h00; npu_swap_w = 1'b1;
            @(negedge clk); npu_swap_w = 1'b0;
            repeat (15) @(negedge clk);

            for (int r = 0; r < 8; r++) npu_xbar_sel[r] = 4'b1000;

            for (int k = 0; k < 20; k++) begin
                @(negedge clk);
                npu_array_en    = 1'b1;
                npu_psum_sys_en = 1'b1;
                npu_skew_en     = 1'b1;
                npu_bank_swap   = 1'b0;
                npu_act_uns     = 1'b0;
                npu_wgt_uns     = 1'b0;
                npu_int4_en     = 1'b0;

                // At k = 0 (addr 0), psum_in_shift = 2'b01 (<< 8); at k = 1 (addr 1), psum_in_shift = 2'b11 (>> 8)!
                if (k == 0)      begin npu_pa_addr = 8'd0; npu_psum_shift = 2'b01; end
                else if (k == 1) begin npu_pa_addr = 8'd1; npu_psum_shift = 2'b11; end
                else             begin npu_pa_addr = 8'd0; npu_psum_shift = 2'b00; end

                npu_pb_addr = (k >= 9 && k <= 10) ? 8'(k - 9) : 8'd0;
                for (int c = 0; c < 8; c++) begin
                    npu_pb_we[c] = (k >= (9 + c) && (k - (9 + c)) < 2);
                end
            end
            @(negedge clk);
            npu_array_en = 1'b0; npu_psum_sys_en = 1'b0; npu_skew_en = 1'b0; npu_pb_we = 8'h00;

            for (int c = 0; c < 8; c++) begin
                logic [31:0] g0, g1, e0, e1;
                e0 = (32'h0001_0200 + c) << 8;
                e1 = (32'h0000_5500 + c) >> 8;
                npu_read_psum(1'b1, c, 8'd0, g0);
                npu_read_psum(1'b1, c, 8'd1, g1);
                if (g0 !== e0 || g1 !== e1) begin
                    $display("[FAIL] Skewed psum_in_shift col=%0d g0=%08x(exp %08x) g1=%08x(exp %08x)", c, g0, e0, g1, e1);
                    errors++;
                end
            end

            // Single-state synchronized transition from previous skewed pass (psum_skew_en_q=1, bank_swap=0)
            // directly into an unskewed 8-column pass (psum_skew_en=0, bank_swap=1, psum_in_shift=2'b01) at k=0:
            // Verifies all 8 columns capture the unskewed Bank B word & shift cleanly via psum_skew_en_q.
            for (int k = 0; k <= 9; k++) begin
                @(negedge clk);
                npu_array_en    = 1'b1;
                npu_psum_sys_en = 1'b1;
                npu_skew_en     = 1'b0;
                npu_bank_swap   = 1'b1;
                npu_act_uns     = 1'b0;
                npu_wgt_uns     = 1'b0;
                npu_int4_en     = 1'b0;
                npu_pa_addr     = 9'd1;
                npu_psum_shift  = (k == 0) ? 2'b01 : 2'b00;
                npu_pb_addr     = 9'd2;
                npu_pb_we       = (k == 9) ? 8'hFF : 8'h00;
            end
            @(negedge clk);
            npu_array_en = 1'b0; npu_psum_sys_en = 1'b0; npu_pb_we = 8'h00;

            for (int c = 0; c < 8; c++) begin
                logic [31:0] gu, eu;
                eu = ((32'h0000_5500 + c) >> 8) << 8;
                npu_read_psum(1'b0, c, 9'd2, gu);
                if (gu !== eu) begin
                    $display("[FAIL] Skewed->Unskewed single-state transition col=%0d got=%08x exp=%08x", c, gu, eu);
                    errors++;
                end
            end
        end
        $display("[V2-TB] Phase 6 PASS: All 8 columns skewed psum_in_shift & skewed->unskewed transition verified!");

        // =====================================================================
        // PHASE 7: Doubled SRAM Capacities (1024 Act / 512 PSUM) + psum_rdata_mode[1:0]
        // =====================================================================
        $display("[V2-TB] Phase 7: Verifying 1024x8 Act & 512x32 PSUM upper-half non-aliasing + all 4 psum_rdata_mode encodings...");
        begin
            logic [7:0] w8_u [0:7];
            logic [7:0] a8_u [0:7];
            logic [31:0] ra, rb;

            // 7A. Verify 10-bit Act SRAM non-aliasing between lower (0..511) and upper (512..1023) halves
            for (int idx = 0; idx < 1024; idx += 127) begin
                @(negedge clk);
                npu_act_we = 8'hFF;
                for (int r = 0; r < 8; r++) begin
                    npu_act_addr[r]  = 10'(idx);
                    npu_act_wdata[r] = 8'((idx * 13) ^ (r * 37) ^ 8'hA5);
                end
            end
            // Explicitly test boundary pair 0 vs 511 vs 512 vs 1023
            for (int pair = 0; pair < 4; pair++) begin
                automatic int a_idx = (pair == 0) ? 0 : ((pair == 1) ? 511 : ((pair == 2) ? 512 : 1023));
                @(negedge clk);
                npu_act_we = 8'hFF;
                for (int r = 0; r < 8; r++) begin
                    npu_act_addr[r]  = 10'(a_idx);
                    npu_act_wdata[r] = 8'((pair * 53) + r + 8'h11);
                end
            end
            @(negedge clk); npu_act_we = 8'h00;

            for (int pair = 0; pair < 4; pair++) begin
                automatic int a_idx = (pair == 0) ? 0 : ((pair == 1) ? 511 : ((pair == 2) ? 512 : 1023));
                @(negedge clk);
                for (int r = 0; r < 8; r++) npu_act_addr[r] = 10'(a_idx);
                @(posedge clk); #0.2;
                for (int r = 0; r < 8; r++) begin
                    automatic logic [7:0] exp_b = 8'((pair * 53) + r + 8'h11);
                    if (npu_act_rdata[r] !== exp_b) begin
                        $display("[FAIL] 1P Act 1024x8 addr=%0d bank=%0d got=%02x exp=%02x", a_idx, r, npu_act_rdata[r], exp_b);
                        errors++;
                    end
                end
            end

            // 7B. Verify 9-bit PSUM SRAM (0, 255, 256, 511) & psum_rdata_mode 00, 01, 10, 11
            for (int c = 0; c < 8; c++) begin
                npu_write_psum(1'b0, c, 9'd0,   32'hA000_0000 + c);
                npu_write_psum(1'b0, c, 9'd255, 32'hA0FF_0000 + c);
                npu_write_psum(1'b0, c, 9'd256, 32'hA100_0000 + c);
                npu_write_psum(1'b0, c, 9'd511, 32'hA1FF_0000 + c);

                npu_write_psum(1'b1, c, 9'd0,   32'hB000_0000 + c);
                npu_write_psum(1'b1, c, 9'd255, 32'hB0FF_0000 + c);
                npu_write_psum(1'b1, c, 9'd256, 32'hB100_0000 + c);
                npu_write_psum(1'b1, c, 9'd511, 32'hB1FF_0000 + c);
            end

            // Mode 2'b00: Normal (A -> Bank A @ 511, B -> Bank B @ 256)
            @(negedge clk);
            npu_rdata_mode = 2'b00;
            npu_pa_addr = 9'd511; npu_pa_rsel = 3'd2;
            npu_pb_addr = 9'd256; npu_pb_rsel = 3'd6;
            @(posedge clk); #0.2;
            if (npu_pa_rdata !== 32'hA1FF_0002 || npu_pb_rdata !== 32'hB100_0006) begin
                $display("[FAIL] psum_rdata_mode=00 got A=%08x B=%08x", npu_pa_rdata, npu_pb_rdata);
                errors++;
            end
            // Check 255 wasn't overwritten by 511 and 0 wasn't overwritten by 256!
            npu_read_psum(1'b0, 2, 9'd255, ra);
            npu_read_psum(1'b1, 6, 9'd0,   rb);
            if (ra !== 32'hA0FF_0002 || rb !== 32'hB000_0006) begin
                $display("[FAIL] PSUM 9b upper-half aliasing detected: ra=%08x rb=%08x", ra, rb);
                errors++;
            end

            // Mode 2'b01: Dual-Read Bank A (64 bits/clk: sel_A=1 and sel_B=7 from Bank A @ 256!)
            @(negedge clk);
            npu_rdata_mode = 2'b01;
            npu_pa_addr = 9'd256; npu_pa_rsel = 3'd1; npu_pb_rsel = 3'd7;
            @(posedge clk); #0.2;
            if (npu_pa_rdata !== 32'hA100_0001 || npu_pb_rdata !== 32'hA100_0007) begin
                $display("[FAIL] psum_rdata_mode=01 (Dual-Read A) got A=%08x B=%08x", npu_pa_rdata, npu_pb_rdata);
                errors++;
            end

            // Mode 2'b10: Dual-Read Bank B (64 bits/clk: sel_A=3 and sel_B=5 from Bank B @ 511!)
            @(negedge clk);
            npu_rdata_mode = 2'b10;
            npu_pb_addr = 9'd511; npu_pa_rsel = 3'd3; npu_pb_rsel = 3'd5;
            @(posedge clk); #0.2;
            if (npu_pa_rdata !== 32'hB1FF_0003 || npu_pb_rdata !== 32'hB1FF_0005) begin
                $display("[FAIL] psum_rdata_mode=10 (Dual-Read B) got A=%08x B=%08x", npu_pa_rdata, npu_pb_rdata);
                errors++;
            end

            // Mode 2'b11: Requantized out_act ({psum_A_rdata, psum_B_rdata} == {out_act[7:4], out_act[3:0]})
            // Configure identity requantizer (scale = 1, shift = 0, zp = 0) across all 8 lanes!
            @(negedge clk);
            npu_q_en = 1'b1;
            npu_q_in = {8'sd0, 6'd0, 16'sd1};
            repeat (8) @(negedge clk);
            npu_q_en = 1'b0;
            for (int c = 0; c < 8; c++) npu_write_psum(1'b0, c, 9'd333, 32'sd10 * (c + 1) - 32'sd45);
            @(negedge clk);
            npu_rdata_mode = 2'b11;
            npu_pa_addr    = 9'd333; // Edge 1: Bank A SRAM read
            @(negedge clk);          // Edge 2: Requantizer Stage 1 (32x16 multiply)
            @(negedge clk);          // Edge 3: Requantizer Stage 2 (round, shift & clamp)
            @(posedge clk); #0.2;    // Requantizer output valid!
            begin
                logic [63:0] exp_pack, got_pack;
                for (int c = 0; c < 8; c++) exp_pack[c*8 +: 8] = 8'(10 * (c + 1) - 45);
                got_pack = {npu_pa_rdata, npu_pb_rdata};
                if (got_pack !== exp_pack) begin
                    $display("[FAIL] psum_rdata_mode=11 (out_act @ addr 333) got=%016x exp=%016x", got_pack, exp_pack);
                    errors++;
                end
            end
            npu_rdata_mode = 2'b00;

            // 7C. Symmetric V2-PSUM1 ping-pong pass at upper addresses (act_base = 900, psum_addr = 450)
            for (int r = 0; r < 8; r++) begin w8_u[r] = 8'(r + 2); a8_u[r] = 8'(r + 3); end
            npu_load_col0_weights(w8_u);
            npu_write_psum(1'b0, 0, 9'd450, 32'd1000);
            npu_run_col0_cohort_pass_at(1'b0, 9'd450, 10'd900, a8_u, 1'b0, 1'b0, 1'b0, 2'b00); // A->B (+244)
            npu_run_col0_cohort_pass_at(1'b1, 9'd450, 10'd900, a8_u, 1'b0, 1'b0, 1'b0, 2'b00); // B->A (+244)
            npu_read_psum(1'b0, 0, 9'd450, got32);
            if (got32 !== 32'd1656) begin
                $display("[FAIL] Upper-addr symmetric ping-pong @ (act=900, psum=450) got=%0d exp=1656", got32);
                errors++;
            end
        end
        $display("[V2-TB] Phase 7 PASS: 1024x8 Act & 512x32 PSUM upper-half + all 4 psum_rdata_mode modes verified!");

        // =====================================================================
        // PHASE 8: True Dual-Port (ACT_DUAL_PORT=1, 512x8) Simultaneous 1R1W Check
        // =====================================================================
        $display("[V2-TB] Phase 8: Verifying ACT_DUAL_PORT=1 (512x8) simultaneous 1R1W...");
        begin
            // Preload byte 9'd313 across all 8 banks via 2P bypass harness
            @(negedge clk);
            h_fab_act_we = 8'hFF;
            for (int r = 0; r < 8; r++) begin
                h_fab_act_waddr[r] = 9'd313;
                h_fab_act_wdata[r] = 8'h30 + 8'(r);
            end
            @(negedge clk);
            // SIMULTANEOUS 1R1W: Read 9'd313 on Port A while Writing adjacent 9'd312 on Port B!
            h_fab_act_we = 8'hFF;
            for (int r = 0; r < 8; r++) begin
                h_fab_act_raddr[r] = 9'd313;
                h_fab_act_waddr[r] = 9'd312;
                h_fab_act_wdata[r] = 8'hC0 + 8'(r);
            end
            @(posedge clk); #0.2;
            for (int r = 0; r < 8; r++) begin
                if (h2_fab_act_rdata[r] !== (8'h30 + 8'(r))) begin
                    $display("[FAIL] 2P 1R1W read(313) while write(312) bank=%0d got=%02x exp=%02x",
                             r, h2_fab_act_rdata[r], 8'h30 + 8'(r));
                    errors++;
                end
            end
            // Now reverse: Read 9'd312 while Writing 9'd200!
            @(negedge clk);
            h_fab_act_we = 8'hFF;
            for (int r = 0; r < 8; r++) begin
                h_fab_act_raddr[r] = 9'd312;
                h_fab_act_waddr[r] = 9'd200;
                h_fab_act_wdata[r] = 8'h55 ^ 8'(r);
            end
            @(posedge clk); #0.2;
            for (int r = 0; r < 8; r++) begin
                if (h2_fab_act_rdata[r] !== (8'hC0 + 8'(r))) begin
                    $display("[FAIL] 2P 1R1W read(312) while write(200) bank=%0d got=%02x exp=%02x",
                             r, h2_fab_act_rdata[r], 8'hC0 + 8'(r));
                    errors++;
                end
            end
            // Also re-verify 313 was untouched!
            @(negedge clk);
            h_fab_act_we = 8'h00;
            for (int r = 0; r < 8; r++) h_fab_act_raddr[r] = 9'd313;
            @(posedge clk); #0.2;
            for (int r = 0; r < 8; r++) begin
                if (h2_fab_act_rdata[r] !== (8'h30 + 8'(r))) begin
                    $display("[FAIL] 2P neighbor write clobbered 313 bank=%0d got=%02x", r, h2_fab_act_rdata[r]);
                    errors++;
                end
            end
        end
        $display("[V2-TB] Phase 8 PASS: ACT_DUAL_PORT=1 (512x8) simultaneous 1R1W verified!");

        // =====================================================================
        // PHASE 9: Perimeter BELs & Boundary Harness Default-0, Bypass & Locks
        // =====================================================================
        $display("[V2-TB] Phase 9: Verifying Perimeter BELs (default-0 safety, DYNAMIC_OE_EN, BYPASS_IN/OUT_REG, and LOCKs)...");
        begin
            // Synchronize initial state on a clean negedge
            @(negedge clk);
            h_pmod_i        = 8'h11;
            h_fab_pmod_o    = 8'h22;
            h_fab_pmod_oe   = 8'hFF; // Dynamic fabric tries to drive all outputs!
            h_soc_dbg_out   = 32'h1234_5678;
            h_fab_dbg_in    = 32'h8765_4321;
            h_soc_rst_n     = 4'b1111;
            h_fab_irq       = 4'b0000;
            h_fab_pa_addr   = 9'h155;
            h_fab_pb_addr   = 9'h1AA;
            h_fab_pa_we     = 8'hFF;
            h_fab_pb_we     = 8'hFF;
            h_fab_pa_re     = 1'b1;
            h_fab_pb_re     = 1'b0;
            h_fab_act_raddr_1p = {8{10'h2AA}};
            h_fab_act_waddr_1p = {8{10'h355}};
            h_fab_act_raddr    = {8{9'h0AA}};
            h_fab_act_waddr    = {8{9'h155}};
            h_fab_act_we    = 8'hFF;
            h_fab_act_re    = 8'h55;
            h_fab_wse       = 8'hFF;
            h_fab_q_en      = 1'b1;
            h_fab_rmode     = 2'b10;
            @(posedge clk); #0.2;

            // 9A. Default-0 PMOD DYNAMIC_OE_EN=0 MUST keep pmod_io_oe_o == 8'h00 despite fab_pmod_oe == 8'hFF!
            if (h1_pmod_oe !== 8'h00) begin
                $display("[FAIL] EXT_PMOD_BEL default-0 DYNAMIC_OE_EN failed: oe=%02x (exp 00)", h1_pmod_oe);
                errors++;
            end
            // Meanwhile, DYNAMIC_OE_EN=1 on h2 MUST pass dynamic fab_pmod_oe == 8'hFF, and lock harness STATIC_OE == 8'hA5!
            if (h2_pmod_oe !== 8'hFF || h_lock_pmod_oe !== 8'hA5) begin
                $display("[FAIL] EXT_PMOD_BEL DYNAMIC_OE_EN=1 / STATIC_OE failed: h2_oe=%02x lock_oe=%02x", h2_pmod_oe, h_lock_pmod_oe);
                errors++;
            end

            // 9B. Verify LOCK bits clamp WE / WEIGHT_SHIFT_EN / QUANT_SHIFT_EN to 0 and STATIC_RE_EN/VAL clamp RE!
            if (hl_act_we !== 8'h00 || hl_wse !== 8'h00 || hl_q_en !== 1'b0 || hl_pa_we !== 8'h0F || hl_pb_we !== 8'hF0 ||
                hl_act_re !== 8'hF0 || hl_pa_re !== 1'b0 || hl_pb_re !== 1'b1) begin
                $display("[FAIL] BEL lock bits failed: act_we=%02x act_re=%02x wse=%02x q_en=%0b pa_we=%02x pa_re=%0b pb_we=%02x pb_re=%0b",
                         hl_act_we, hl_act_re, hl_wse, hl_q_en, hl_pa_we, hl_pa_re, hl_pb_we, hl_pb_re);
                errors++;
            end

            // 9C. Toggle inputs mid-cycle (at negedge, BEFORE next posedge!) to prove:
            //   - h2 (BYPASS_IN_REG=1, BYPASS_OUT_REG=1) updates IMMEDIATELY in 0 cycles!
            //   - h1 (BYPASS_IN_REG=0, BYPASS_OUT_REG=0) holds previous registered values until posedge (+1 cycle)!
            //   - Slot 0 of h2 has BYPASS_IN/OUT_REG=1 but BYPASS_RST=0 & BYPASS_IRQ=0 (proving RST/IRQ independence)!
            @(negedge clk);
            h_pmod_i           = 8'h9E;
            h_fab_pmod_o       = 8'hC3;
            h_soc_dbg_out[0]   = 8'hDE;
            h_fab_dbg_in[0]    = 8'hAD;
            h_soc_rst_n[0]     = 1'b0;
            h_fab_irq[0]       = 1'b1;
            h_soc_rst_n[1]     = 1'b0; // Slot 1 of h2 has BYPASS_RST=1 & BYPASS_IRQ=1
            h_fab_irq[1]       = 1'b1;
            h_fab_pa_addr      = 9'h1FE;
            h_fab_pb_addr      = 9'h101;
            h_fab_pa_re        = 1'b0;
            h_fab_pb_re        = 1'b1;
            h_fab_act_raddr_1p[0] = 10'h3FF;
            h_fab_act_waddr_1p[0] = 10'h201;
            h_fab_act_raddr[0]    = 9'h1FF;
            h_fab_act_waddr[0]    = 9'h001;
            h_fab_act_re       = 8'hAA;
            h_fab_rmode        = 2'b11;
            #0.2;

            // Check 0-cycle combinational propagation on h2 vs registered hold on h1 BEFORE posedge clk!
            if (h2_fab_pmod_i !== 8'h9E || h2_pmod_o !== 8'hC3 ||
                h1_fab_pmod_i !== 8'h11 || h1_pmod_o !== 8'h22) begin
                $display("[FAIL] EXT_PMOD_BEL bypass vs reg latency mismatch!");
                errors++;
            end
            if (h2_fab_dbg_out[0] !== 8'hDE || h2_soc_dbg_in[0] !== 8'hAD ||
                h1_fab_dbg_out[0] !== 8'h78 || h1_soc_dbg_in[0] !== 8'h21) begin
                $display("[FAIL] SOC_DEBUG_CTRL_BEL DEBUG bypass vs reg mismatch!");
                errors++;
            end
            // Slot 0 of h2 kept BYPASS_RST=0, BYPASS_IRQ=0 while BYPASS_IN/OUT_REG=1 -> RST/IRQ MUST still wait for posedge!
            if (h2_fab_rst_n[0] !== 1'b1 || h2_soc_irq[0] !== 1'b0 ||
                h2_fab_rst_n[1] !== 1'b0 || h2_soc_irq[1] !== 1'b1) begin
                $display("[FAIL] SOC_DEBUG_CTRL_BEL separate BYPASS_RST/IRQ independence failed: rst=%b irq=%b",
                         h2_fab_rst_n, h2_soc_irq);
                errors++;
            end
            if (h2_pa_addr !== 9'h1FE || h2_pb_addr !== 9'h101 ||
                h1_pa_addr !== 9'h155 || h1_pb_addr !== 9'h1AA ||
                h2_pa_re !== 1'b0 || h2_pb_re !== 1'b1 ||
                h1_pa_re !== 1'b1 || h1_pb_re !== 1'b0) begin
                $display("[FAIL] NPU_ACCUM_SRAM_BEL 9b addr/RE bypass vs reg mismatch!");
                errors++;
            end
            if (h2_act_raddr[0] !== 9'h1FF || h2_act_waddr[0] !== 9'h001 ||
                h1_act_raddr[0] !== 10'h2AA || h1_act_waddr[0] !== 10'h000 ||
                h2_act_re !== 8'hAA || h1_act_re !== 8'h55) begin
                $display("[FAIL] NPU_SLICE_DATA_SRAM_BEL 1P(10b)/2P(9b) addr/RE bypass vs reg mismatch!");
                errors++;
            end
            if (h2_rmode !== 2'b11 || h1_rmode !== 2'b10) begin
                $display("[FAIL] NPU_CTRL_CFG_BEL psum_rdata_mode bypass vs reg mismatch!");
                errors++;
            end

            // Now advance 1 posedge and confirm h1 (+ slot-0 RST/IRQ) catches up cleanly!
            @(posedge clk); #0.2;
            if (h1_fab_pmod_i !== 8'h9E || h1_pmod_o !== 8'hC3 ||
                h1_fab_dbg_out[0] !== 8'hDE || h1_soc_dbg_in[0] !== 8'hAD ||
                h2_fab_rst_n[0] !== 1'b0 || h2_soc_irq[0] !== 1'b1 ||
                h1_pa_addr !== 9'h1FE || h1_pb_addr !== 9'h101 ||
                h1_pa_re !== 1'b0 || h1_pb_re !== 1'b1 ||
                h1_act_raddr[0] !== 10'h3FF || h1_act_re !== 8'hAA || h1_rmode !== 2'b11) begin
                $display("[FAIL] Registered BEL +1-cycle capture mismatch after posedge!");
                errors++;
            end
            h_fab_act_we = 8'h00; h_fab_pa_we = 8'h00; h_fab_pb_we = 8'h00;
            h_fab_wse    = 8'h00; h_fab_q_en  = 1'b0;
        end
        $display("[V2-TB] Phase 9 PASS: All perimeter BELs (1P, 2P, PMOD, Debug, Accum, Ctrl) verified!");

        // =====================================================================
        // Phase 10: Packed 4x8b Back-of-Bank-B LUT Exhaustive Sweep & Persistence
        // =====================================================================
        $display("[V2-TB] Phase 10: Packed 4x8b Back-of-Bank-B LUT (rows 448..511) sweep, streaming & persistence...");
        begin
            logic signed [7:0] lut_tbl [0:7][0:255];
            logic signed [7:0] stim_q  [0:7][0:255];
            logic [63:0]       packed_out;
            logic signed [7:0] got_byte, exp_byte;
            int lut_base;
            lut_base = 512 - 64;

            // Load unity requantizer config (m0=1, shift=0, zp=0) across all 8 lanes
            @(negedge clk);
            npu_array_en    = 1'b0;
            npu_psum_sys_en = 1'b0;
            npu_psum_lut_en = 1'b0;
            npu_skew_en     = 1'b0;
            npu_bank_swap   = 1'b0;
            npu_rdata_mode  = 2'b00;
            npu_pa_we       = 8'h00;
            npu_pb_we       = 8'h00;
            npu_q_en        = 1'b1;
            npu_q_in        = {8'sd0, 6'd0, 16'sd1};
            repeat (8) @(negedge clk);
            npu_q_en        = 1'b0;
            npu_q_in        = 30'd0;

            // Program 8 distinct packed 256-byte LUTs into top 64 words of Bank B (448..511)
            for (int c = 0; c < 8; c++) begin
                for (int idx = 0; idx < 256; idx++) begin
                    lut_tbl[c][idx] = $signed(8'((idx * (2 * c + 3) + c * 17 + 8'h5A) & 8'hFF));
                end
                for (int w = 0; w < 64; w++) begin
                    @(negedge clk);
                    npu_pb_addr  = 9'(lut_base + w);
                    npu_pb_we    = (8'd1 << c);
                    npu_pb_wdata = {
                        lut_tbl[c][w * 4 + 3],
                        lut_tbl[c][w * 4 + 2],
                        lut_tbl[c][w * 4 + 1],
                        lut_tbl[c][w * 4 + 0]
                    };
                end
            end
            @(negedge clk);
            npu_pb_we = 8'h00;

            // Overwrite entire lower compute workspace of Bank B (rows 0..447) to prove
            // normal PSUM storage coexists without corrupting the back-of-Bank-B LUT
            for (int r = 0; r < lut_base; r++) begin
                @(negedge clk);
                npu_pb_addr  = 9'(r);
                npu_pb_we    = 8'hFF;
                npu_pb_wdata = 32'hA500_0000 ^ (32'(r) * 32'h0101_0101);
            end
            @(negedge clk);
            npu_pb_we = 8'h00;

            // Populate Bank A rows 0..255 with per-column permuted signed INT8 inputs
            // hitting every word (448..511) and every byte lane (0..3) back-to-back
            for (int c = 0; c < 8; c++) begin
                for (int m = 0; m < 256; m++) begin
                    logic [7:0] raw_u8;
                    raw_u8 = 8'((m * 7 + c * 37) & 8'hFF);
                    stim_q[c][m] = $signed(raw_u8);
                    @(negedge clk);
                    npu_pa_addr  = 9'(m);
                    npu_pa_we    = (8'd1 << c);
                    npu_pa_wdata = {{24{stim_q[c][m][7]}}, stim_q[c][m]};
                end
            end
            @(negedge clk);
            npu_pa_we = 8'h00;

            // Stream 1 pixel/clock through Bank A -> Requant -> Packed Bank B LUT (4-cycle pipeline)
            // Also pulse npu_pb_we = 8'hFF mid-stream to verify LUT write protection (internal_bank_B_we=0)
            // and drop npu_psum_lut_en / npu_rdata_mode at m=259 before the next posedge to verify registered hold
            for (int m = 0; m < 256 + 4; m++) begin
                @(negedge clk);
                npu_psum_lut_en = (m <= 258) ? 1'b1 : 1'b0;
                npu_rdata_mode  = (m <= 258) ? 2'b11 : 2'b00;
                npu_pa_addr     = (m < 256) ? 9'(m) : 9'd0;
                if (m == 10) begin
                    npu_pb_addr  = 9'(lut_base + 12);
                    npu_pb_we    = 8'hFF;
                    npu_pb_wdata = 32'hDEAD_BEEF;
                end else begin
                    npu_pb_we    = 8'h00;
                end
                if (m == 259) begin
                    #0.2;
                    packed_out = {npu_pa_rdata, npu_pb_rdata};
                    for (int c = 0; c < 8; c++) begin
                        got_byte = $signed(packed_out[c * 8 +: 8]);
                        exp_byte = lut_tbl[c][stim_q[c][255] & 8'hFF];
                        if (got_byte !== exp_byte) begin
                            $display("[FAIL] Phase 10 final beat corrupted on comb deassert col=%0d: got=0x%02x exp=0x%02x",
                                     c, got_byte & 8'hFF, exp_byte & 8'hFF);
                            errors++;
                        end
                    end
                end
                @(posedge clk); #0.2;
                if (m >= 3 && m < 259) begin
                    packed_out = {npu_pa_rdata, npu_pb_rdata};
                    for (int c = 0; c < 8; c++) begin
                        got_byte = $signed(packed_out[c * 8 +: 8]);
                        exp_byte = lut_tbl[c][stim_q[c][m - 3] & 8'hFF];
                        if (got_byte !== exp_byte) begin
                            $display("[FAIL] Phase 10 LUT mismatch m=%0d col=%0d q=%0d (0x%02x): got=0x%02x exp=0x%02x",
                                     m - 3, c, stim_q[c][m - 3], stim_q[c][m - 3] & 8'hFF, got_byte & 8'hFF, exp_byte & 8'hFF);
                            errors++;
                        end
                    end
                end
            end

            // Verify linear mode (psum_lut_en = 0) and write-protected LUT word (row lut_base + 12) remain intact
            @(negedge clk);
            npu_psum_lut_en = 1'b0;
            npu_rdata_mode  = 2'b00;
            npu_pb_we       = 8'h00;
            npu_pb_rsel     = 3'd3;
            npu_pb_addr     = 9'(lut_base + 12);
            @(posedge clk); #0.2;
            begin
                logic [31:0] exp_word;
                exp_word = {
                    lut_tbl[3][12 * 4 + 3],
                    lut_tbl[3][12 * 4 + 2],
                    lut_tbl[3][12 * 4 + 1],
                    lut_tbl[3][12 * 4 + 0]
                };
                if (npu_pb_rdata !== $signed(exp_word)) begin
                    $display("[FAIL] Phase 10 Bank B LUT word corrupted during psum_lut_en=1 write attempt: got=0x%08x exp=0x%08x",
                             npu_pb_rdata, exp_word);
                    errors++;
                end
            end

            // Verify Bank B lower workspace row 447 was preserved cleanly
            @(negedge clk);
            npu_pb_rsel = 3'd5;
            npu_pb_addr = 9'(lut_base - 1);
            @(posedge clk); #0.2;
            if (npu_pb_rdata !== $signed(32'hA500_0000 ^ (32'(lut_base - 1) * 32'h0101_0101))) begin
                $display("[FAIL] Phase 10 Bank B lower workspace row 447 mismatch: got=0x%08x", npu_pb_rdata);
                errors++;
            end

            // Verify linear requant drain (psum_lut_en = 0, psum_rdata_mode = 2'b11) returns direct quant_act
            @(negedge clk);
            npu_psum_lut_en = 1'b0;
            npu_rdata_mode  = 2'b11;
            for (int m = 0; m < 16 + 3; m++) begin
                @(negedge clk);
                npu_pa_addr = (m < 16) ? 9'(m) : 9'd0;
                @(posedge clk); #0.2;
                if (m >= 2 && m < 18) begin
                    packed_out = {npu_pa_rdata, npu_pb_rdata};
                    for (int c = 0; c < 8; c++) begin
                        got_byte = $signed(packed_out[c * 8 +: 8]);
                        if (got_byte !== stim_q[c][m - 2]) begin
                            $display("[FAIL] Phase 10 linear drain mismatch m=%0d col=%0d: got=%0d exp=%0d",
                                     m - 2, c, got_byte, stim_q[c][m - 2]);
                            errors++;
                        end
                    end
                end
            end
            @(negedge clk);
            npu_rdata_mode = 2'b00;
        end
        $display("[V2-TB] Phase 10 PASS: Packed back-of-Bank-B LUT (2048/2048 streaming entries, persistence & write-protect) verified!");

        if (errors == 0) begin
            $display("=====================================================================================");
            $display(" >>> ALL NPU V2 EXHAUSTIVE PE & MULTI-PRECISION REGRESSIONS PASSED (0 ERRORS)! <<<");
            $display("=====================================================================================");
        end else begin
            $fatal(1, "NPU V2 multiprecision regression failed with %0d errors.", errors);
        end
        $finish;
    end

endmodule
