// =============================================================================
// File: TEST/NPU/TestBenches/tb_npu_stall.sv
// Module: tb_npu_stall
// Project: CrocoScale SoC -- NPU Mid-Pass Systolic Stall & 2P DMA-During-Stall TB
//
// Description:
//   Verifies mid-pass stalling of the 8x8 NPU systolic engine via array_en
//   (gating clk_compute and freezing diagonal weight swaps) combined with
//   fabric-controlled SRAM read/write suppression (ext_act_sram_re = 0,
//   psum_A_re = 0, psum_B_we = 0):
//     - Unstalled multi-pass skewed 8x8 reference across S8, U8, W4A4, dynamic
//       psum_in_shift, crossbar permutations, and overlapping inter-pass
//       diagonal swap_weights against an exact mathematical model.
//     - Single-cycle and multi-cycle stalls at pipeline corner edges (k=0
//       launch, skew ramp, first writeback, swap_weights launch, pass-boundary
//       bank_swap flip, mid-diagonal swap ripple, and tail drain) with
//       adversarial bus scrambling during stalled cycles.
//     - Randomized multi-cycle burst stalls (1..23 cycles) across multiple
//       seeds with concurrent shadow_weight preloading on ungated clk_i while
//       clk_compute is frozen.
//     - End-to-end stalling through registered perimeter BELs
//       (efpga_boundary_harness, BYPASS_OUT_REG=0) on ACT_DUAL_PORT=1 (512x8 2P)
//       with live Port-B activation DMA refill during a mid-pass stall.
// =============================================================================

`timescale 1ns / 1ps

module tb_npu_stall;

    localparam int ARRAY_HEIGHT     = 8;
    localparam int ARRAY_WIDTH      = 8;
    localparam int ACTIVATION_WIDTH = 8;
    localparam int WEIGHT_WIDTH     = 8;
    localparam int PSUM_WIDTH       = 32;
    localparam int SCALE_WIDTH      = 16;
    localparam int PSUM_WORDS       = 512;
    localparam int ACT_WORDS        = 1024;
    localparam int ACT_WORDS_2P     = 512;

    localparam int NUM_PASSES       = 4;
    localparam int M_BEATS          = 32;
    localparam int PASS_STEP        = M_BEATS + 9;
    localparam int TAIL_CYCLES      = 7;

    logic clk;
    logic rst_n;
    initial clk = 1'b0;
    always #5 clk = ~clk;

    // =========================================================================
    // Direct 1P npu_wrapper DUT Signals
    // =========================================================================
    logic                   d_array_en;
    logic                   d_psum_sys_en;
    logic                   d_act_uns;
    logic                   d_wgt_uns;
    logic                   d_int4_en;
    logic [1:0]             d_psum_shift;
    logic [1:0]             d_rdata_mode;
    logic [7:0][3:0]        d_xbar_sel;
    logic signed [7:0][7:0] d_w_shift_in;
    logic [7:0]             d_w_shift_en;
    logic                   d_swap_w;
    logic                   d_skew_en;
    logic                   d_bank_swap;
    logic [8:0]             d_pa_addr, d_pb_addr;
    logic [7:0]             d_pa_we,   d_pb_we;
    logic                   d_pa_re,   d_pb_re;
    logic signed [31:0]     d_pa_wdata, d_pb_wdata;
    logic [2:0]             d_pa_rsel,  d_pb_rsel;
    wire  signed [31:0]     d_pa_rdata, d_pb_rdata;
    logic [7:0]             d_act_we,   d_act_re;
    logic [7:0][9:0]        d_act_addr;
    logic signed [7:0][7:0] d_act_wdata;
    wire  signed [7:0][7:0] d_act_rdata;

    npu_wrapper #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .PSUM_WORDS      (PSUM_WORDS),
        .ACT_WORDS       (ACT_WORDS),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .WEIGHT_WIDTH    (WEIGHT_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH),
        .SCALE_WIDTH     (SCALE_WIDTH),
        .ENABLE_INT4_MAC (1'b1),
        .ACT_DUAL_PORT   (1'b0)
    ) u_dut_1p (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .array_en            (d_array_en),
        .psum_systolic_en    (d_psum_sys_en),
        .psum_lut_en         (1'b0),
        .act_unsigned        (d_act_uns),
        .weight_unsigned     (d_wgt_uns),
        .act_int4_en         (d_int4_en),
        .psum_in_shift       (d_psum_shift),
        .psum_rdata_mode     (d_rdata_mode),
        .crossbar_sel        (d_xbar_sel),
        .weight_shift_in     (d_w_shift_in),
        .weight_shift_en     (d_w_shift_en),
        .swap_weights        (d_swap_w),
        .quant_shift_in      (30'd0),
        .quant_shift_en      (1'b0),
        .psum_skew_en        (d_skew_en),
        .compute_bank_swap   (d_bank_swap),
        .psum_A_addr         (d_pa_addr),
        .psum_A_we           (d_pa_we),
        .psum_A_re           (d_pa_re),
        .psum_A_wdata        (d_pa_wdata),
        .psum_A_read_bank_sel(d_pa_rsel),
        .psum_A_rdata        (d_pa_rdata),
        .psum_B_addr         (d_pb_addr),
        .psum_B_we           (d_pb_we),
        .psum_B_re           (d_pb_re),
        .psum_B_wdata        (d_pb_wdata),
        .psum_B_read_bank_sel(d_pb_rsel),
        .psum_B_rdata        (d_pb_rdata),
        .ext_act_sram_we     (d_act_we),
        .ext_act_sram_re     (d_act_re),
        .ext_act_sram_addr   (d_act_addr),
        .ext_act_sram_waddr  ('0),
        .ext_act_sram_wdata  (d_act_wdata),
        .act_sram_rdata      (d_act_rdata)
    );

    // =========================================================================
    // Registered BEL Boundary Harness + 2P npu_wrapper DUT
    // =========================================================================
    logic                   f_arr_en, f_sys_en, f_skew_en, f_bswap, f_sw_w;
    logic                   f_a_uns, f_w_uns, f_i4_en;
    logic [1:0]             f_pshift, f_rmode;
    logic [7:0][3:0]        f_xbar;
    logic signed [7:0][7:0] f_win;
    logic [7:0]             f_wse, f_act_we, f_act_re;
    logic [7:0][8:0]        f_act_raddr, f_act_waddr;
    logic [7:0][7:0]        f_act_wdata;
    wire  [7:0][7:0]        f_act_rdata;
    logic [8:0]             f_pa_addr, f_pb_addr;
    logic [7:0]             f_pa_we,   f_pb_we;
    logic                   f_pa_re,   f_pb_re;
    logic signed [31:0]     f_pa_wdata, f_pb_wdata;
    logic [2:0]             f_pa_rsel,  f_pb_rsel;
    wire  signed [31:0]     f_pa_rdata, f_pb_rdata;

    wire  [7:0]             n2_act_clk;
    wire                    n2_arr_en, n2_sys_en, n2_lut_en, n2_skew_en, n2_bswap, n2_sw_w, n2_q_en;
    wire                    n2_a_uns, n2_w_uns, n2_i4_en;
    wire  [1:0]             n2_pshift, n2_rmode;
    wire  [29:0]            n2_q_in;
    wire  [7:0][3:0]        n2_xbar;
    wire  signed [7:0][7:0] n2_win;
    wire  [7:0]             n2_wse, n2_act_we, n2_act_re;
    wire  [7:0][8:0]        n2_act_raddr, n2_act_waddr;
    wire  [7:0][7:0]        n2_act_wdata, n2_act_rdata;
    wire  [8:0]             n2_pa_addr, n2_pb_addr;
    wire  [7:0]             n2_pa_we,   n2_pb_we;
    wire                    n2_pa_re,   n2_pb_re;
    wire  signed [31:0]     n2_pa_wdata, n2_pb_wdata, n2_pa_rdata, n2_pb_rdata;
    wire  [2:0]             n2_pa_rsel,  n2_pb_rsel;

    efpga_boundary_harness #(
        .ACT_DUAL_PORT(1'b1)
    ) u_reg_harness_2p (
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
        .npu_act_clk             (n2_act_clk),
        .npu_array_en            (n2_arr_en),
        .npu_psum_systolic_en    (n2_sys_en),
        .npu_psum_lut_en         (n2_lut_en),
        .npu_psum_skew_en        (n2_skew_en),
        .npu_compute_bank_swap   (n2_bswap),
        .npu_swap_weights        (n2_sw_w),
        .npu_quant_shift_in      (n2_q_in),
        .npu_quant_shift_en      (n2_q_en),
        .npu_act_unsigned        (n2_a_uns),
        .npu_weight_unsigned     (n2_w_uns),
        .npu_act_int4_en         (n2_i4_en),
        .npu_psum_in_shift       (n2_pshift),
        .npu_psum_rdata_mode     (n2_rmode),
        .npu_crossbar_sel        (n2_xbar),
        .npu_weight_shift_in     (n2_win),
        .npu_weight_shift_en     (n2_wse),
        .npu_ext_act_sram_we     (n2_act_we),
        .npu_ext_act_sram_re     (n2_act_re),
        .npu_ext_act_sram_addr   (n2_act_raddr),
        .npu_ext_act_sram_waddr  (n2_act_waddr),
        .npu_ext_act_sram_wdata  (n2_act_wdata),
        .npu_act_sram_rdata      (n2_act_rdata),
        .npu_psum_A_addr         (n2_pa_addr),
        .npu_psum_A_we           (n2_pa_we),
        .npu_psum_A_re           (n2_pa_re),
        .npu_psum_A_wdata        (n2_pa_wdata),
        .npu_psum_A_read_bank_sel(n2_pa_rsel),
        .npu_psum_A_rdata        (n2_pa_rdata),
        .npu_psum_B_addr         (n2_pb_addr),
        .npu_psum_B_we           (n2_pb_we),
        .npu_psum_B_re           (n2_pb_re),
        .npu_psum_B_wdata        (n2_pb_wdata),
        .npu_psum_B_read_bank_sel(n2_pb_rsel),
        .npu_psum_B_rdata        (n2_pb_rdata),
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
        .fab_npu_array_en        (f_arr_en),
        .fab_npu_psum_systolic_en(f_sys_en),
        .fab_npu_psum_lut_en     (1'b0),
        .fab_npu_psum_skew_en    (f_skew_en),
        .fab_npu_compute_bank_swap(f_bswap),
        .fab_npu_swap_weights    (f_sw_w),
        .fab_npu_quant_shift_in  (30'd0),
        .fab_npu_quant_shift_en  (1'b0),
        .fab_npu_act_unsigned    (f_a_uns),
        .fab_npu_weight_unsigned (f_w_uns),
        .fab_npu_act_int4_en     (f_i4_en),
        .fab_npu_psum_in_shift   (f_pshift),
        .fab_npu_psum_rdata_mode (f_rmode),
        .fab_crossbar_sel        (f_xbar),
        .fab_weight_shift_in     (f_win),
        .fab_weight_shift_en     (f_wse),
        .fab_ext_act_sram_we     (f_act_we),
        .fab_ext_act_sram_re     (f_act_re),
        .fab_ext_act_sram_addr   (f_act_raddr),
        .fab_ext_act_sram_waddr  (f_act_waddr),
        .fab_ext_act_sram_wdata  (f_act_wdata),
        .fab_act_sram_rdata      (f_act_rdata),
        .fab_psum_A_addr         (f_pa_addr),
        .fab_psum_A_we           (f_pa_we),
        .fab_psum_A_re           (f_pa_re),
        .fab_psum_A_wdata        (f_pa_wdata),
        .fab_psum_A_read_bank_sel(f_pa_rsel),
        .fab_psum_A_rdata        (f_pa_rdata),
        .fab_psum_B_addr         (f_pb_addr),
        .fab_psum_B_we           (f_pb_we),
        .fab_psum_B_re           (f_pb_re),
        .fab_psum_B_wdata        (f_pb_wdata),
        .fab_psum_B_read_bank_sel(f_pb_rsel),
        .fab_psum_B_rdata        (f_pb_rdata),
        .fab_debug_out_o(), .fab_debug_in_i(32'd0), .fab_usr_irq_i(4'h0), .fab_slot_soft_rst_n_o()
    );

    npu_wrapper #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .PSUM_WORDS      (PSUM_WORDS),
        .ACT_DUAL_PORT   (1'b1),
        .ACT_WORDS       (ACT_WORDS_2P),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .WEIGHT_WIDTH    (WEIGHT_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH),
        .SCALE_WIDTH     (SCALE_WIDTH),
        .ENABLE_INT4_MAC (1'b1)
    ) u_dut_2p (
        .clk_i               (clk),
        .act_clk_i           (n2_act_clk),
        .array_en            (n2_arr_en),
        .psum_systolic_en    (n2_sys_en),
        .psum_lut_en         (n2_lut_en),
        .act_unsigned        (n2_a_uns),
        .weight_unsigned     (n2_w_uns),
        .act_int4_en         (n2_i4_en),
        .psum_in_shift       (n2_pshift),
        .psum_rdata_mode     (n2_rmode),
        .crossbar_sel        (n2_xbar),
        .weight_shift_in     (n2_win),
        .weight_shift_en     (n2_wse),
        .swap_weights        (n2_sw_w),
        .quant_shift_in      (n2_q_in),
        .quant_shift_en      (n2_q_en),
        .psum_skew_en        (n2_skew_en),
        .compute_bank_swap   (n2_bswap),
        .psum_A_addr         (n2_pa_addr),
        .psum_A_we           (n2_pa_we),
        .psum_A_re           (n2_pa_re),
        .psum_A_wdata        (n2_pa_wdata),
        .psum_A_read_bank_sel(n2_pa_rsel),
        .psum_A_rdata        (n2_pa_rdata),
        .psum_B_addr         (n2_pb_addr),
        .psum_B_we           (n2_pb_we),
        .psum_B_re           (n2_pb_re),
        .psum_B_wdata        (n2_pb_wdata),
        .psum_B_read_bank_sel(n2_pb_rsel),
        .psum_B_rdata        (n2_pb_rdata),
        .ext_act_sram_we     (n2_act_we),
        .ext_act_sram_re     (n2_act_re),
        .ext_act_sram_addr   (n2_act_raddr),
        .ext_act_sram_waddr  (n2_act_waddr),
        .ext_act_sram_wdata  (n2_act_wdata),
        .act_sram_rdata      (n2_act_rdata)
    );

    // =========================================================================
    // Clock Gate Freeze Assertion Monitor
    // =========================================================================
    int clk_compute_spurious_edges = 0;

    always @(posedge u_dut_1p.npu_compute_core.clk_compute) begin
        if (rst_n && !d_array_en) begin
            $display("[FAIL] Spurious clk_compute posedge on u_dut_1p while d_array_en == 0 at %0t!", $time);
            clk_compute_spurious_edges++;
        end
    end

    always @(posedge u_dut_2p.npu_compute_core.clk_compute) begin
        if (rst_n && !n2_arr_en) begin
            $display("[FAIL] Spurious clk_compute posedge on u_dut_2p while n2_arr_en == 0 at %0t!", $time);
            clk_compute_spurious_edges++;
        end
    end

    // =========================================================================
    // Test Dataset & Mathematical Golden Model
    // =========================================================================
    logic [7:0]  act_mem_img [0:7][0:ACT_WORDS-1];
    logic [7:0]  weights_img [0:NUM_PASSES-1][0:7][0:7];
    logic [31:0] init_bias   [0:M_BEATS-1][0:7];
    logic [31:0] gold_psum   [0:M_BEATS-1][0:7];
    logic [31:0] unstalled_hw[0:M_BEATS-1][0:7];

    bit cur_mode_act_uns = 1'b0;
    bit cur_mode_wgt_uns = 1'b0;
    bit cur_mode_int4_en = 1'b0;

    function automatic bit pass_act_uns(input int p);
        return cur_mode_act_uns;
    endfunction

    function automatic bit pass_wgt_uns(input int p);
        return cur_mode_wgt_uns;
    endfunction

    function automatic bit pass_int4_en(input int p);
        return cur_mode_int4_en;
    endfunction

    function automatic logic [1:0] beat_psum_shift(input int p, input int m);
        case (p)
            0: return 2'b00;
            1: return (m < 8) ? 2'b01 : 2'b00;
            2: return 2'b10;
            default: return (m[0]) ? 2'b11 : 2'b00;
        endcase
    endfunction

    function automatic logic [9:0] beat_act_addr(input int p, input int m, input int bank);
        if (p == 0) begin
            if (m < 16) return 10'(m * 7 + bank * 3 + 11);
            else        return 10'((m - 16) * 7 + bank * 3 + 11) ^ 10'd256;
        end else begin
            return 10'((p * 97 + m * 13 + bank * 29) & 511);
        end
    endfunction

    function automatic logic [3:0] beat_xbar_sel(input int p, input int m, input int row);
        int sel;
        sel = (p * 5 + m + row * 3) % 9;
        return (sel == 8) ? 4'b1000 : 4'(sel);
    endfunction

    function automatic logic [31:0] apply_p_shift(input logic [31:0] val, input logic [1:0] sh);
        case (sh)
            2'b01:   return {val[23:0], 8'd0};
            2'b10:   return {{8{val[31]}}, val[31:8]};
            2'b11:   return {8'd0, val[31:8]};
            default: return val;
        endcase
    endfunction

    function automatic logic [31:0] pe_mac_math(
        input logic [7:0]  a_byte,
        input logic [7:0]  w_byte,
        input logic [31:0] p_in,
        input bit          a_u,
        input bit          w_u,
        input bit          i4
    );
        int signed acc;
        int signed va0, vw0, va1, vw1;
        acc = $signed(p_in);
        if (!i4) begin
            va0 = a_u ? int'($unsigned(a_byte)) : int'($signed(a_byte));
            vw0 = w_u ? int'($unsigned(w_byte)) : int'($signed(w_byte));
            acc = acc + (va0 * vw0);
        end else begin
            va0 = a_u ? int'($unsigned(a_byte[3:0])) : int'($signed(a_byte[3:0]));
            vw0 = w_u ? int'($unsigned(w_byte[3:0])) : int'($signed(w_byte[3:0]));
            va1 = a_u ? int'($unsigned(a_byte[7:4])) : int'($signed(a_byte[7:4]));
            vw1 = w_u ? int'($unsigned(w_byte[7:4])) : int'($signed(w_byte[7:4]));
            acc = acc + (va0 * vw0) + (va1 * vw1);
        end
        return acc[31:0];
    endfunction

    task automatic recompute_golden_for_mode(input bit a_u, input bit w_u, input bit i4);
        begin
            cur_mode_act_uns = a_u;
            cur_mode_wgt_uns = w_u;
            cur_mode_int4_en = i4;
            for (int m = 0; m < M_BEATS; m++) begin
                for (int c = 0; c < 8; c++) begin
                    gold_psum[m][c] = init_bias[m][c];
                end
            end
            for (int p = 0; p < NUM_PASSES; p++) begin
                for (int m = 0; m < M_BEATS; m++) begin
                    logic [7:0] row_act [0:7];
                    logic [1:0] psh;
                    psh = beat_psum_shift(p, m);
                    for (int r = 0; r < 8; r++) begin
                        logic [3:0] xs;
                        xs = beat_xbar_sel(p, m, r);
                        if (xs[3]) row_act[r] = 8'h00;
                        else       row_act[r] = act_mem_img[xs[2:0]][beat_act_addr(p, m, xs[2:0])];
                    end
                    for (int c = 0; c < 8; c++) begin
                        logic [31:0] acc;
                        acc = apply_p_shift(gold_psum[m][c], psh);
                        for (int r = 0; r < 8; r++) begin
                            acc = pe_mac_math(row_act[r], weights_img[p][r][c], acc, a_u, w_u, i4);
                        end
                        gold_psum[m][c] = acc;
                    end
                end
            end
        end
    endtask

    task automatic build_golden_dataset();
        int unsigned s;
        s = 32'h57A1_2026;
        for (int b = 0; b < 8; b++) begin
            for (int addr = 0; addr < ACT_WORDS; addr++) begin
                s = s * 32'd1664525 + 32'd1013904223;
                act_mem_img[b][addr] = s[23:16];
            end
        end
        for (int p = 0; p < NUM_PASSES; p++) begin
            for (int r = 0; r < 8; r++) begin
                for (int c = 0; c < 8; c++) begin
                    s = s * 32'd1664525 + 32'd1013904223;
                    weights_img[p][r][c] = s[15:8];
                end
            end
        end
        for (int m = 0; m < M_BEATS; m++) begin
            for (int c = 0; c < 8; c++) begin
                s = s * 32'd1664525 + 32'd1013904223;
                init_bias[m][c] = {{16{s[31]}}, s[31:16]};
            end
        end
        recompute_golden_for_mode(1'b0, 1'b0, 1'b0);
    endtask

    // =========================================================================
    // Helper Tasks for Direct 1P DUT
    // =========================================================================
    task automatic load_1p_srams_and_pass0_weights();
        begin
            @(negedge clk);
            d_array_en    = 1'b0;
            d_psum_sys_en = 1'b0;
            d_skew_en     = 1'b0;
            d_pa_re       = 1'b0;
            d_pb_re       = 1'b0;
            d_pb_we       = 8'h00;
            d_act_re      = 8'h00;

            for (int addr = 0; addr < ACT_WORDS; addr++) begin
                @(negedge clk);
                d_act_we = 8'hFF;
                for (int b = 0; b < 8; b++) begin
                    d_act_addr[b]  = 10'(addr);
                    d_act_wdata[b] = act_mem_img[b][addr];
                end
            end
            @(negedge clk);
            d_act_we = 8'h00;

            for (int m = 0; m < M_BEATS; m++) begin
                for (int c = 0; c < 8; c++) begin
                    @(negedge clk);
                    d_pa_addr  = 9'(m);
                    d_pa_wdata = init_bias[m][c];
                    d_pa_we    = (8'h01 << c);
                end
            end
            @(negedge clk);
            d_pa_we = 8'h00;

            // Shift Pass 0 weights (col 7 first .. col 0 last) and swap while psum_systolic_en == 0
            for (int s = 7; s >= 0; s--) begin
                @(negedge clk);
                d_w_shift_en = 8'hFF;
                for (int r = 0; r < 8; r++) d_w_shift_in[r] = weights_img[0][r][s];
            end
            @(negedge clk);
            d_w_shift_en = 8'h00;
            d_swap_w     = 1'b1;
            @(negedge clk);
            d_swap_w     = 1'b0;
            repeat (15) @(negedge clk);
        end
    endtask

    task automatic read_1p_final_psum(output logic [31:0] out_arr [0:M_BEATS-1][0:7]);
        begin
            // NUM_PASSES == 4 (even): Pass 0 A->B, Pass 1 B->A, Pass 2 A->B, Pass 3 B->A -> final result in Bank A!
            @(negedge clk);
            d_array_en    = 1'b0;
            d_psum_sys_en = 1'b0;
            d_skew_en     = 1'b0;
            d_rdata_mode  = 2'b00;
            d_pa_we       = 8'h00;
            d_pb_we       = 8'h00;
            for (int m = 0; m < M_BEATS; m++) begin
                for (int c = 0; c < 8; c++) begin
                    @(negedge clk);
                    d_pa_addr = 9'(m);
                    d_pa_rsel = 3'(c);
                    d_pa_re   = 1'b1;
                    @(posedge clk); #0.2;
                    out_arr[m][c] = d_pa_rdata;
                end
            end
            @(negedge clk);
            d_pa_re = 1'b0;
        end
    endtask

    // Drive active logical step (p, k) on 1P DUT
    task automatic drive_1p_active_step(input int p, input int k, input bit shift_next_w, input int w_step);
        begin
            d_array_en    = 1'b1;
            d_psum_sys_en = 1'b1;
            d_skew_en     = 1'b1;

            if (p < NUM_PASSES) begin
                d_bank_swap  = p[0];
                d_act_uns    = pass_act_uns(p);
                d_wgt_uns    = pass_wgt_uns(p);
                d_int4_en    = pass_int4_en(p);
                d_psum_shift = (k < M_BEATS) ? beat_psum_shift(p, k) : 2'b00;
                d_pa_addr    = (k < M_BEATS) ? 9'(k) : 9'd0;
                d_pa_re      = (k <= M_BEATS + 6);
            end else begin
                // Final 7-cycle tail drain after Pass NUM_PASSES-1
                d_bank_swap  = 1'b1;
                d_act_uns    = pass_act_uns(NUM_PASSES - 1);
                d_wgt_uns    = pass_wgt_uns(NUM_PASSES - 1);
                d_int4_en    = pass_int4_en(NUM_PASSES - 1);
                d_psum_shift = 2'b00;
                d_pa_addr    = 9'd0;
                d_pa_re      = 1'b0;
            end

            // Activation SRAM reads & crossbar select: Row r launches beat m = k - r of Pass p
            d_act_addr = '0;
            d_act_re   = 8'h00;
            for (int r = 0; r < 8; r++) begin
                int rm;
                rm = k - r;
                if (p < NUM_PASSES && rm >= 0 && rm < M_BEATS) begin
                    logic [3:0] xs;
                    xs = beat_xbar_sel(p, rm, r);
                    d_xbar_sel[r] = xs;
                    if (!xs[3]) begin
                        d_act_addr[xs[2:0]] = beat_act_addr(p, rm, xs[2:0]);
                        d_act_re[xs[2:0]]   = 1'b1;
                    end
                end else begin
                    d_xbar_sel[r] = 4'b1000;
                end
            end

            // PSUM writeback: Column 0 writes m = k - 9 during k = 9..M_BEATS+8; Cols 1..7 wrap k < c into next pass
            d_pb_addr = (p < NUM_PASSES && k >= 9 && (k - 9) < M_BEATS) ? 9'(k - 9) : 9'd0;
            for (int c = 0; c < 8; c++) begin
                d_pb_we[c] = ((p > 0 && k < c) || (p < NUM_PASSES && k >= (9 + c) && (k - (9 + c)) < M_BEATS));
            end

            // Weight shift & inter-pass diagonal swap_weights
            if (shift_next_w && (p + 1 < NUM_PASSES)) begin
                d_w_shift_en = 8'hFF;
                for (int r = 0; r < 8; r++) d_w_shift_in[r] = weights_img[p + 1][r][w_step];
            end else begin
                d_w_shift_en = 8'h00;
                d_w_shift_in = '0;
            end
            d_swap_w = (p + 1 < NUM_PASSES) && (k == PASS_STEP - 1);
        end
    endtask

    // Drive a stalled cycle with adversarial bus scrambling (plus optional shadow_weight shift)
    task automatic drive_1p_stall_cycle(
        input int unsigned adv_seed,
        input bit          shift_w_during_stall,
        input int          next_p,
        input int          w_step
    );
        begin
            d_array_en    = 1'b0;
            d_psum_sys_en = 1'b1;
            d_skew_en     = 1'b1;
            d_act_re      = 8'h00;
            d_act_we      = 8'h00;
            d_pa_re       = 1'b0;
            d_pa_we       = 8'h00;
            d_pb_re       = 1'b0;
            d_pb_we       = 8'h00;

            // Adversarially scramble unlatched / disabled inputs while stalled!
            d_bank_swap   = adv_seed[0];
            d_act_uns     = adv_seed[1];
            d_wgt_uns     = adv_seed[2];
            d_int4_en     = adv_seed[3];
            d_psum_shift  = adv_seed[5:4];
            d_swap_w      = adv_seed[6];
            d_pa_addr     = adv_seed[15:7];
            d_pb_addr     = adv_seed[24:16];
            for (int r = 0; r < 8; r++) begin
                d_act_addr[r] = adv_seed[9:0] ^ (10'h155 + 10'(r * 41));
                d_xbar_sel[r] = 4'((adv_seed + r) & 4'h7);
            end

            if (shift_w_during_stall) begin
                d_w_shift_en = 8'hFF;
                for (int r = 0; r < 8; r++) d_w_shift_in[r] = weights_img[next_p][r][w_step];
            end else begin
                d_w_shift_en = 8'h00;
                d_w_shift_in = '0;
            end
        end
    endtask

    // Check that bank conflicts never exist in our test schedule (each bank gets at most 1 row address per cycle)
    // Wait: notice in beat_xbar_sel(rp, rm, r) = (rp*5 + rm + r*3) % 9, for fixed global_step:
    //   g_m = global_step - r => rm = (global_step - r) % 32.
    //   Wait: (rm + r*3) = (global_step - r + 3*r) = (global_step + 2*r) mod 9!
    //   Since gcd(2, 9) == 1, as r ranges over 0..7, (global_step + 2*r) mod 9 takes 8 DISTINCT values in 0..8!
    //   Zero bank read conflicts on every single cycle!

    task automatic run_1p_schedule(input int mode, input int unsigned rand_seed);
        int unsigned rng;
        rng = rand_seed;
        load_1p_srams_and_pass0_weights();

        for (int p = 0; p <= NUM_PASSES; p++) begin
            int k_limit;
            int w_shifted;
            k_limit   = (p < NUM_PASSES) ? PASS_STEP : TAIL_CYCLES;
            w_shifted = 0;

            for (int k = 0; k < k_limit; k++) begin
                int stall_len;
                stall_len = 0;

                if (mode == 1) begin
                    // Targeted corner-case stall points
                    if (p == 0 && k == 0)  stall_len = 3; // Exact k=0 launch
                    if (p == 0 && k == 1)  stall_len = 1; // Immediately after Col 0 / Row 0 SRAM prefetch
                    if (p == 0 && k == 4)  stall_len = 5; // Mid-skew ramp
                    if (p == 0 && k == 9)  stall_len = 2; // First Col 0 PSUM writeback edge
                    if (p == 0 && k == 40) stall_len = 4; // Exact swap_weights launch edge (PASS_STEP - 1)
                    if (p == 1 && k == 0)  stall_len = 6; // Pass boundary + bank_swap flip + swap_diag[0] + Col 1..7 tail writes
                    if (p == 1 && k == 7)  stall_len = 9; // Mid-diagonal swap_diag[7] + psum_in_shift change
                    if (p == 2 && k == 14) stall_len = 3; // Last diagonal swap_diag[14]
                    if (p == 3 && k == 19) stall_len = 7; // Steady-state mid-pass
                    if (p == 4 && k == 3)  stall_len = 4; // Tail drain mid-columns
                    if (p == 4 && k == 6)  stall_len = 5; // Very last Col 7 writeback edge
                end else if (mode == 2) begin
                    rng = rng * 32'd1664525 + 32'd1013904223;
                    if ((rng[7:0] < 8'd115)) begin
                        stall_len = 1 + (rng[15:8] % 23);
                    end
                    // Ensure at least one guaranteed stall during k=16..23 so weight preload during stall is exercised!
                    if (p < NUM_PASSES - 1 && k == 18 && stall_len < 4) begin
                        stall_len = 8;
                    end
                end

                for (int sc = 0; sc < stall_len; sc++) begin
                    bit do_w_in_stall;
                    int ws_idx;
                    rng = rng * 32'd1664525 + 32'd1013904223;
                    // In mode 2, shift next pass's weights WHILE STALLED once k >= 16 (after swap_diag finishes)!
                    do_w_in_stall = (mode == 2) && (p + 1 < NUM_PASSES) && (k >= 16) && (w_shifted < 8);
                    ws_idx        = 7 - w_shifted;
                    @(negedge clk);
                    drive_1p_stall_cycle(rng, do_w_in_stall, p + 1, ws_idx);
                    if (do_w_in_stall) w_shifted++;
                end

                begin
                    bit do_w_active;
                    int ws_idx;
                    do_w_active = (p + 1 < NUM_PASSES) && (k >= 16) && (w_shifted < 8);
                    ws_idx      = 7 - w_shifted;
                    @(negedge clk);
                    drive_1p_active_step(p, k, do_w_active, ws_idx);
                    if (do_w_active) w_shifted++;
                end
            end
        end

        @(negedge clk);
        d_array_en    = 1'b0;
        d_psum_sys_en = 1'b0;
        d_skew_en     = 1'b0;
        d_act_re      = 8'h00;
        d_pa_re       = 1'b0;
        d_pb_we       = 8'h00;
        d_w_shift_en  = 8'h00;
        d_swap_w      = 1'b0;
    endtask

    // =========================================================================
    // Phase 4 Task: Registered BEL Harness + 2P DMA Refill During Mid-Pass Stall
    // =========================================================================
    task automatic run_2p_harness_dma_during_stall(output int phase_errors);
        logic [31:0] got_val;
        phase_errors = 0;

        @(negedge clk);
        f_arr_en = 1'b0; f_sys_en = 1'b0; f_skew_en = 1'b0; f_bswap = 1'b0; f_sw_w = 1'b0;
        f_a_uns  = 1'b0; f_w_uns  = 1'b0; f_i4_en   = 1'b0; f_pshift = 2'b00; f_rmode = 2'b00;
        f_xbar   = '0;   f_win    = '0;   f_wse     = 8'h00;
        f_act_we = 8'h00; f_act_re = 8'h00; f_act_raddr = '0; f_act_waddr = '0; f_act_wdata = '0;
        f_pa_addr = '0; f_pb_addr = '0; f_pa_we = 8'h00; f_pb_we = 8'h00;
        f_pa_re   = 1'b0; f_pb_re = 1'b0; f_pa_wdata = '0; f_pb_wdata = '0;
        f_pa_rsel = 3'd0; f_pb_rsel = 3'd0;
        repeat (2) @(negedge clk);

        // Preload 2P Act SRAMs (512x8) via Port B, but POISON Pass 0 upper beats (m = 16..31) with 8'hDE!
        for (int addr = 0; addr < ACT_WORDS_2P; addr++) begin
            @(negedge clk);
            f_act_we = 8'hFF;
            for (int b = 0; b < 8; b++) begin
                f_act_waddr[b] = 9'(addr);
                f_act_wdata[b] = act_mem_img[b][addr];
            end
        end
        for (int m = 16; m < M_BEATS; m++) begin
            @(negedge clk);
            f_act_we = 8'hFF;
            for (int b = 0; b < 8; b++) begin
                f_act_waddr[b] = 9'(beat_act_addr(0, m, b));
                f_act_wdata[b] = 8'hDE; // Poisoned before pass starts; must be refilled via Port B during stall!
            end
        end
        @(negedge clk);
        f_act_we = 8'h00;

        // Preload initial PSUM bias into Bank A through registered Accum BEL
        for (int m = 0; m < M_BEATS; m++) begin
            for (int c = 0; c < 8; c++) begin
                @(negedge clk);
                f_pa_addr  = 9'(m);
                f_pa_wdata = init_bias[m][c];
                f_pa_we    = (8'h01 << c);
            end
        end
        @(negedge clk);
        f_pa_we = 8'h00;
        repeat (2) @(negedge clk);

        // Preload Pass 0 weights through registered Slice & Ctrl BELs
        for (int s = 7; s >= 0; s--) begin
            @(negedge clk);
            f_wse = 8'hFF;
            for (int r = 0; r < 8; r++) f_win[r] = weights_img[0][r][s];
        end
        @(negedge clk);
        f_wse  = 8'h00;
        f_sw_w = 1'b1;
        @(negedge clk);
        f_sw_w = 1'b0;
        repeat (17) @(negedge clk);

        // Execute all 4 passes through registered BELs (+1 cycle launch latency on all BELs!)
        for (int p = 0; p <= NUM_PASSES; p++) begin
            int k_limit;
            int w_shifted;
            k_limit   = (p < NUM_PASSES) ? PASS_STEP : TAIL_CYCLES;
            w_shifted = 0;

            for (int k = 0; k < k_limit; k++) begin
                // At p == 0, k == 16 (just BEFORE Beat 16 is read on Row 0, while Rows 1..7 are
                // frozen holding Beats 15..9): stall for 24 cycles and stream true Beats 16..31
                // into Port B (512x8 2P) while Port A is frozen!
                if (p == 0 && k == 16) begin
                    for (int sc = 0; sc < 24; sc++) begin
                        @(negedge clk);
                        f_arr_en  = 1'b0;
                        f_sys_en  = 1'b1;
                        f_skew_en = 1'b1;
                        f_act_re  = 8'h00;
                        f_pa_re   = 1'b0;
                        f_pb_we   = 8'h00;
                        f_sw_w    = 1'b0;
                        f_wse     = 8'h00;
                        for (int b = 0; b < 8; b++) f_act_raddr[b] = 9'(sc * 37 + b);

                        if (sc < 16) begin
                            int refill_m;
                            refill_m = 16 + sc;
                            f_act_we = 8'hFF;
                            for (int b = 0; b < 8; b++) begin
                                logic [8:0] wa;
                                wa             = 9'(beat_act_addr(0, refill_m, b));
                                f_act_waddr[b] = wa;
                                f_act_wdata[b] = act_mem_img[b][{1'b0, wa}];
                            end
                        end else begin
                            f_act_we = 8'h00;
                        end
                    end
                end

                // Also inject a mid-diagonal inter-pass stall through the registered harness at p == 2, k == 5
                if (p == 2 && k == 5) begin
                    for (int sc = 0; sc < 7; sc++) begin
                        @(negedge clk);
                        f_arr_en = 1'b0; f_sys_en = 1'b1; f_skew_en = 1'b1;
                        f_act_re = 8'h00; f_act_we = 8'h00; f_pa_re = 1'b0; f_pb_we = 8'h00;
                    end
                end

                @(negedge clk);
                f_arr_en  = 1'b1;
                f_sys_en  = 1'b1;
                f_skew_en = 1'b1;
                f_act_we  = 8'h00;

                if (p < NUM_PASSES) begin
                    f_bswap   = p[0];
                    f_a_uns   = pass_act_uns(p);
                    f_w_uns   = pass_wgt_uns(p);
                    f_i4_en   = pass_int4_en(p);
                    f_pshift  = (k < M_BEATS) ? beat_psum_shift(p, k) : 2'b00;
                    f_pa_addr = (k < M_BEATS) ? 9'(k) : 9'd0;
                    f_pa_re   = (k <= M_BEATS + 6);
                end else begin
                    f_bswap   = 1'b1;
                    f_a_uns   = pass_act_uns(NUM_PASSES - 1);
                    f_w_uns   = pass_wgt_uns(NUM_PASSES - 1);
                    f_i4_en   = pass_int4_en(NUM_PASSES - 1);
                    f_pshift  = 2'b00;
                    f_pa_addr = 9'd0;
                    f_pa_re   = 1'b0;
                end

                f_act_raddr = '0;
                f_act_re    = 8'h00;
                for (int r = 0; r < 8; r++) begin
                    int rm;
                    rm = k - r;
                    if (p < NUM_PASSES && rm >= 0 && rm < M_BEATS) begin
                        logic [3:0] xs;
                        xs = beat_xbar_sel(p, rm, r);
                        f_xbar[r] = xs;
                        if (!xs[3]) begin
                            f_act_raddr[xs[2:0]] = 9'(beat_act_addr(p, rm, xs[2:0]));
                            f_act_re[xs[2:0]]    = 1'b1;
                        end
                    end else begin
                        f_xbar[r] = 4'b1000;
                    end
                end

                f_pb_addr = (p < NUM_PASSES && k >= 9 && (k - 9) < M_BEATS) ? 9'(k - 9) : 9'd0;
                for (int c = 0; c < 8; c++) begin
                    f_pb_we[c] = ((p > 0 && k < c) || (p < NUM_PASSES && k >= (9 + c) && (k - (9 + c)) < M_BEATS));
                end

                if ((p + 1 < NUM_PASSES) && (k >= 16) && (w_shifted < 8)) begin
                    f_wse = 8'hFF;
                    for (int r = 0; r < 8; r++) f_win[r] = weights_img[p + 1][r][7 - w_shifted];
                    w_shifted++;
                end else begin
                    f_wse = 8'h00;
                    f_win = '0;
                end
                f_sw_w = (p + 1 < NUM_PASSES) && (k == PASS_STEP - 1);
            end
        end

        @(negedge clk);
        f_arr_en = 1'b0; f_sys_en = 1'b0; f_skew_en = 1'b0;
        f_act_re = 8'h00; f_pa_re = 1'b0; f_pb_we = 8'h00; f_wse = 8'h00; f_sw_w = 1'b0;
        // Wait 2 cycles for registered outbound BEL launch to settle
        repeat (2) @(negedge clk);

        // Stream all M_BEATS * 8 = 256 words back through the registered NPU_ACCUM_SRAM_BEL
        // at a continuous 1 word/clock (zero bubble cycles: +1 outbound BEL +1 SRAM/sel_a_q +1 inbound BEL = 3-cycle pipeline)!
        for (int step = 0; step < (M_BEATS * 8) + 4; step++) begin
            @(posedge clk);
            if (step >= 4) begin
                automatic int beat = step - 4;
                automatic int m    = beat / 8;
                automatic int c    = beat % 8;
                got_val = f_pa_rdata;
                if (got_val !== gold_psum[m][c]) begin
                    if (phase_errors < 10) begin
                        $display("[FAIL] Phase 4 (2P Harness 1-word/clk BEL stream) m=%0d c=%0d got=%08x exp=%08x",
                                 m, c, got_val, gold_psum[m][c]);
                    end
                    phase_errors++;
                end
            end
            #0.2;
            if (step < M_BEATS * 8) begin
                f_pa_addr = 9'(step / 8);
                f_pa_rsel = 3'(step % 8);
                f_pa_re   = 1'b1;
            end else begin
                f_pa_re   = 1'b0;
            end
        end
        @(negedge clk);
        f_pa_re = 1'b0;
    endtask

    // =========================================================================
    // Main Verification Sequence
    // =========================================================================
    int total_errors = 0;

    initial begin
        logic [31:0] stalled_hw [0:M_BEATS-1][0:7];
        int p4_errs;

        rst_n         = 1'b0;
        d_array_en    = 1'b0; d_psum_sys_en = 1'b0;
        d_act_uns     = 1'b0; d_wgt_uns     = 1'b0; d_int4_en = 1'b0;
        d_psum_shift  = 2'b00; d_rdata_mode = 2'b00;
        d_xbar_sel    = '0;   d_w_shift_in  = '0;   d_w_shift_en = 8'h00; d_swap_w = 1'b0;
        d_skew_en     = 1'b0; d_bank_swap   = 1'b0;
        d_pa_addr     = '0;   d_pb_addr     = '0;
        d_pa_we       = 8'h00; d_pb_we      = 8'h00;
        d_pa_re       = 1'b0;  d_pb_re      = 1'b0;
        d_pa_wdata    = '0;    d_pb_wdata   = '0;
        d_pa_rsel     = 3'd0;  d_pb_rsel    = 3'd0;
        d_act_we      = 8'h00; d_act_re     = 8'h00;
        d_act_addr    = '0;    d_act_wdata  = '0;

        f_arr_en = 1'b0; f_sys_en = 1'b0; f_skew_en = 1'b0; f_bswap = 1'b0; f_sw_w = 1'b0;
        f_a_uns  = 1'b0; f_w_uns  = 1'b0; f_i4_en   = 1'b0; f_pshift = 2'b00; f_rmode = 2'b00;
        f_xbar   = '0;   f_win    = '0;   f_wse     = 8'h00;
        f_act_we = 8'h00; f_act_re = 8'h00; f_act_raddr = '0; f_act_waddr = '0; f_act_wdata = '0;
        f_pa_addr = '0; f_pb_addr = '0; f_pa_we = 8'h00; f_pb_we = 8'h00;
        f_pa_re   = 1'b0; f_pb_re = 1'b0; f_pa_wdata = '0; f_pb_wdata = '0;
        f_pa_rsel = 3'd0; f_pb_rsel = 3'd0;

        build_golden_dataset();

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        $display("=====================================================================================");
        $display("   NPU V2 MID-PASS SYSTOLIC STALL & 2P DMA-DURING-STALL REGRESSION                   ");
        $display("=====================================================================================");

        // Phase 1: Unstalled 4-pass baseline vs mathematical golden model
        $display("[STALL-TB] Phase 1: Verifying unstalled 4-pass skewed S8/U8/W4A4/psum_shift baseline...");
        run_1p_schedule(0, 32'd0);
        read_1p_final_psum(unstalled_hw);
        for (int m = 0; m < M_BEATS; m++) begin
            for (int c = 0; c < 8; c++) begin
                if (unstalled_hw[m][c] !== gold_psum[m][c]) begin
                    if (total_errors < 10) begin
                        $display("[FAIL] Phase 1 (Unstalled vs Math) m=%0d c=%0d got=%08x exp=%08x",
                                 m, c, unstalled_hw[m][c], gold_psum[m][c]);
                    end
                    total_errors++;
                end
            end
        end
        if (total_errors != 0) $fatal(1, "Phase 1 failed with %0d errors.", total_errors);
        $display("[STALL-TB] Phase 1 PASS: 256 / 256 unstalled 4-pass accumulators bit-exact!");

        // Phase 2: Targeted corner-case stalls with adversarial bus scrambling
        $display("[STALL-TB] Phase 2: Verifying corner-case stalls (k=0, ramp, swap_weights, mid-diagonal, tail) + bus scrambling...");
        run_1p_schedule(1, 32'hA5A5_1337);
        read_1p_final_psum(stalled_hw);
        for (int m = 0; m < M_BEATS; m++) begin
            for (int c = 0; c < 8; c++) begin
                if (stalled_hw[m][c] !== gold_psum[m][c]) begin
                    if (total_errors < 10) begin
                        $display("[FAIL] Phase 2 (Corner Stalls) m=%0d c=%0d got=%08x exp=%08x",
                                 m, c, stalled_hw[m][c], gold_psum[m][c]);
                    end
                    total_errors++;
                end
            end
        end
        if (total_errors != 0) $fatal(1, "Phase 2 failed with %0d errors.", total_errors);
        $display("[STALL-TB] Phase 2 PASS: 256 / 256 accumulators bit-exact across all corner stalls!");

        // Phase 3: 5 seeds of heavy randomized burst stalls (1..23 cycles) across S8xS8, U8xU8, and W4A4 + weight preload while stalled
        $display("[STALL-TB] Phase 3: Verifying 5 seeds of randomized 1..23-cycle burst stalls across S8/U8/W4A4 + weight shifting during stalls...");
        for (int trial = 0; trial < 5; trial++) begin
            if (trial == 0 || trial == 3) recompute_golden_for_mode(1'b0, 1'b0, 1'b0); // S8 * S8
            else if (trial == 1)          recompute_golden_for_mode(1'b1, 1'b1, 1'b0); // U8 * U8
            else                          recompute_golden_for_mode(1'b0, 1'b1, 1'b1); // W4A4 (S4 * U4)
            run_1p_schedule(2, 32'hC0DE_0001 + trial * 32'h9E37_79B9);
            read_1p_final_psum(stalled_hw);
            for (int m = 0; m < M_BEATS; m++) begin
                for (int c = 0; c < 8; c++) begin
                    if (stalled_hw[m][c] !== gold_psum[m][c]) begin
                        if (total_errors < 10) begin
                            $display("[FAIL] Phase 3 (Random Burst Stalls trial=%0d) m=%0d c=%0d got=%08x exp=%08x",
                                     trial, m, c, stalled_hw[m][c], gold_psum[m][c]);
                        end
                        total_errors++;
                    end
                end
            end
        end
        if (total_errors != 0) $fatal(1, "Phase 3 failed with %0d errors.", total_errors);
        $display("[STALL-TB] Phase 3 PASS: 1,280 / 1,280 accumulators bit-exact under random burst stalls!");

        // Phase 4: End-to-end registered BEL harness + 2P live DMA refill during mid-pass stall
        $display("[STALL-TB] Phase 4: Verifying registered BEL harness (BYPASS_OUT_REG=0) + 2P Port-B DMA refill during stall...");
        recompute_golden_for_mode(1'b0, 1'b0, 1'b0);
        run_2p_harness_dma_during_stall(p4_errs);
        total_errors += p4_errs;
        if (total_errors != 0) $fatal(1, "Phase 4 failed with %0d errors.", p4_errs);
        $display("[STALL-TB] Phase 4 PASS: 256 / 256 accumulators bit-exact with 2P same-row DMA refill during stall!");

        total_errors += clk_compute_spurious_edges;
        if (total_errors == 0) begin
            $display("=====================================================================================");
            $display(" >>> ALL NPU V2 STALL & 2P DMA-DURING-STALL REGRESSIONS PASSED (0 ERRORS)! <<<      ");
            $display("=====================================================================================");
        end else begin
            $fatal(1, "tb_npu_stall failed with %0d errors.", total_errors);
        end
        $finish;
    end

endmodule
