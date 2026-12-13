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
        .clk_i(clk), .clk_compute(clk), .rst_n(rst_n),
        .act_unsigned(act_uns_8), .weight_unsigned(wgt_uns_8), .act_int4_en(int4_en_8),
        .act_in(act_in_8), .psum_in(psum_in_8), .act_out(act_out_i4_1), .psum_out(psum_out_i4_1),
        .weight_shift_in(w_in_8), .weight_shift_out(), .weight_shift_en(w_shift_en_8), .swap_weights(swap_w_8)
    );

    pe #(.ACTIVATION_WIDTH(8), .WEIGHT_WIDTH(8), .PSUM_WIDTH(32), .ENABLE_INT4_MAC(1'b0)) u_pe_8x8_i4_0 (
        .clk_i(clk), .clk_compute(clk), .rst_n(rst_n),
        .act_unsigned(act_uns_8), .weight_unsigned(wgt_uns_8), .act_int4_en(int4_en_8),
        .act_in(act_in_8), .psum_in(psum_in_8), .act_out(act_out_i4_0), .psum_out(psum_out_i4_0),
        .weight_shift_in(w_in_8), .weight_shift_out(), .weight_shift_en(w_shift_en_8), .swap_weights(swap_w_8)
    );

    pe #(.ACTIVATION_WIDTH(8), .WEIGHT_WIDTH(8), .PSUM_WIDTH(18), .ENABLE_INT4_MAC(1'b1)) u_pe_8x8_p18 (
        .clk_i(clk), .clk_compute(clk), .rst_n(rst_n),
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
        .clk_i(clk), .clk_compute(clk), .rst_n(rst_n),
        .act_unsigned(p_au), .weight_unsigned(p_wu), .act_int4_en(p_i4),
        .act_in(a_4), .psum_in(p_16), .act_out(), .psum_out(po_4x4),
        .weight_shift_in(w_4), .weight_shift_out(), .weight_shift_en(p_wse), .swap_weights(p_sw)
    );

    pe #(.ACTIVATION_WIDTH(16), .WEIGHT_WIDTH(16), .PSUM_WIDTH(40), .ENABLE_INT4_MAC(1'b1)) u_pe_16x16 (
        .clk_i(clk), .clk_compute(clk), .rst_n(rst_n),
        .act_unsigned(p_au), .weight_unsigned(p_wu), .act_int4_en(p_i4),
        .act_in(a_16), .psum_in(p_40), .act_out(), .psum_out(po_16x16),
        .weight_shift_in(w_16), .weight_shift_out(), .weight_shift_en(p_wse), .swap_weights(p_sw)
    );

    pe #(.ACTIVATION_WIDTH(16), .WEIGHT_WIDTH(8), .PSUM_WIDTH(32), .ENABLE_INT4_MAC(1'b1)) u_pe_16x8 (
        .clk_i(clk), .clk_compute(clk), .rst_n(rst_n),
        .act_unsigned(p_au), .weight_unsigned(p_wu), .act_int4_en(p_i4),
        .act_in(a_16_8), .psum_in(p_32a), .act_out(), .psum_out(po_16x8),
        .weight_shift_in(w_16_8), .weight_shift_out(), .weight_shift_en(p_wse), .swap_weights(p_sw)
    );

    pe #(.ACTIVATION_WIDTH(8), .WEIGHT_WIDTH(16), .PSUM_WIDTH(32), .ENABLE_INT4_MAC(1'b1)) u_pe_8x16 (
        .clk_i(clk), .clk_compute(clk), .rst_n(rst_n),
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
    logic [7:0][3:0]        npu_xbar_sel;
    logic signed [7:0][7:0] npu_w_shift_in;
    logic [7:0]             npu_w_shift_en;
    logic                   npu_swap_w;
    logic [29:0]            npu_q_in;
    logic                   npu_q_en;
    logic                   npu_skew_en, npu_bank_swap;
    logic [7:0]             npu_pa_addr, npu_pb_addr;
    logic [7:0]             npu_pa_we,   npu_pb_we;
    logic signed [31:0]     npu_pa_wdata, npu_pb_wdata;
    logic [2:0]             npu_pa_rsel, npu_pb_rsel;
    wire  signed [31:0]     npu_pa_rdata, npu_pb_rdata;
    logic [7:0]             npu_act_we;
    logic [7:0][8:0]        npu_act_addr;
    logic signed [7:0][7:0] npu_act_wdata;
    wire  signed [7:0][7:0] npu_act_rdata;
    wire  signed [7:0][7:0] npu_out_act;

    npu_wrapper #(.ENABLE_INT4_MAC(1'b1)) u_npu (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .rst_n               (rst_n),
        .array_en            (npu_array_en),
        .psum_systolic_en    (npu_psum_sys_en),
        .psum_lut_en         (npu_psum_lut_en),
        .act_unsigned        (npu_act_uns),
        .weight_unsigned     (npu_wgt_uns),
        .act_int4_en         (npu_int4_en),
        .psum_in_shift       (npu_psum_shift),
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
        .psum_A_wdata        (npu_pa_wdata),
        .psum_A_read_bank_sel(npu_pa_rsel),
        .psum_A_rdata        (npu_pa_rdata),
        .psum_B_addr         (npu_pb_addr),
        .psum_B_we           (npu_pb_we),
        .psum_B_wdata        (npu_pb_wdata),
        .psum_B_read_bank_sel(npu_pb_rsel),
        .psum_B_rdata        (npu_pb_rdata),
        .ext_act_sram_we     (npu_act_we),
        .ext_act_sram_addr   (npu_act_addr),
        .ext_act_sram_wdata  (npu_act_wdata),
        .act_sram_rdata      (npu_act_rdata),
        .out_act             (npu_out_act)
    );

    // Helper tasks for npu_wrapper Column-0 and Full-8-Column Skewed Multi-Precision Passes
    task automatic npu_write_psum(input bit is_B, input int col, input logic [7:0] addr, input logic [31:0] val);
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

    task automatic npu_read_psum(input bit is_B, input int col, input logic [7:0] addr, output logic [31:0] val);
        begin
            @(negedge clk);
            npu_psum_sys_en = 1'b0;
            npu_skew_en     = 1'b0;
            if (!is_B) begin
                npu_pa_rsel = 3'(col); npu_pa_addr = addr;
            end else begin
                npu_pb_rsel = 3'(col); npu_pb_addr = addr;
            end
            @(posedge clk); #0.2;
            val = is_B ? npu_pb_rdata : npu_pa_rdata;
        end
    endtask

    task automatic npu_load_act_word0(input logic [7:0] act_vec [0:7]);
        begin
            @(negedge clk);
            npu_act_we = 8'hFF;
            for (int r = 0; r < 8; r++) begin
                npu_act_addr[r]  = 9'd0;
                npu_act_wdata[r] = act_vec[r];
                npu_xbar_sel[r]  = 4'b1000;
            end
            // Ensure address 1 is zero for idle rows
            @(negedge clk);
            for (int r = 0; r < 8; r++) begin
                npu_act_addr[r]  = 9'd1;
                npu_act_wdata[r] = 8'h00;
            end
            @(negedge clk);
            npu_act_we = 8'h00;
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

    // Exercises exact Cohort-2 (k=-1) -> Cohort-3 (k=0) -> Cohort-4 (k=9) timing!
    task automatic npu_run_col0_cohort_pass(
        input bit         src_is_B,
        input logic [7:0] addr,
        input logic [7:0] act_vec [0:7],
        input bit         a_uns,
        input bit         w_uns,
        input bit         i4_en,
        input logic [1:0] pshift
    );
        begin
            npu_load_act_word0(act_vec);

            // Cycle k = -1 (Cohort 2: activation prefetch for row 0)
            @(negedge clk);
            npu_array_en    = 1'b0;
            npu_psum_sys_en = 1'b0;
            npu_skew_en     = 1'b0;
            for (int r = 0; r < 8; r++) begin
                npu_act_addr[r] = (r == 0) ? 9'd0 : 9'd1;
                npu_xbar_sel[r] = (r == 0) ? 4'd0 : 4'b1000;
            end

            // Cycles k = 0 .. 9:
            //   k = 0: Cohort 3 (all 8 controls fire together on exact same cycle!)
            //   k = 9: Cohort 4 (capture accumulated 8-row result at array_psum_out[0])
            for (int k = 0; k <= 9; k++) begin
                @(negedge clk);
                if (k == 0) begin
                    npu_array_en    = 1'b1;
                    npu_psum_sys_en = 1'b1;
                    npu_bank_swap   = src_is_B;
                    npu_act_uns     = a_uns;
                    npu_wgt_uns     = w_uns;
                    npu_int4_en     = i4_en;
                    npu_psum_shift  = pshift;
                    npu_pa_addr     = addr;
                    npu_pb_addr     = addr;
                end

                // Cohort 2 continues row-skewed activation prefetch for rows 1..7 at k = 0..6
                for (int r = 0; r < 8; r++) begin
                    if ((k + 1) == r) begin
                        npu_act_addr[r] = 9'd0;
                        npu_xbar_sel[r] = 4'(r);
                    end else begin
                        npu_act_addr[r] = 9'd1;
                        npu_xbar_sel[r] = 4'b1000;
                    end
                end

                if (k == 9) begin
                    if (!src_is_B) begin npu_pb_addr = addr; npu_pb_we = 8'h01; npu_pa_we = 8'h00; end
                    else           begin npu_pa_addr = addr; npu_pa_we = 8'h01; npu_pb_we = 8'h00; end
                end else begin
                    npu_pa_we = 8'h00;
                    npu_pb_we = 8'h00;
                end
            end

            @(negedge clk);
            npu_array_en    = 1'b0;
            npu_psum_sys_en = 1'b0;
            npu_pa_we       = 8'h00;
            npu_pb_we       = 8'h00;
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
        npu_act_uns = 0; npu_wgt_uns = 0; npu_int4_en = 0; npu_psum_shift = 2'b00;
        npu_xbar_sel = '0; npu_w_shift_in = '0; npu_w_shift_en = '0; npu_swap_w = 0;
        npu_q_in = '0; npu_q_en = 0; npu_skew_en = 0; npu_bank_swap = 0;
        npu_pa_addr = '0; npu_pb_addr = '0; npu_pa_we = '0; npu_pb_we = '0;
        npu_pa_wdata = '0; npu_pb_wdata = '0; npu_pa_rsel = '0; npu_pb_rsel = '0;
        npu_act_we = '0; npu_act_addr = '0; npu_act_wdata = '0;

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        $display("=====================================================================================");
        $display("   NPU V2 EXHAUSTIVE PE & 4-BIT TO 64-BIT MULTI-PRECISION REGRESSION                 ");
        $display("=====================================================================================");

        // =====================================================================
        // PHASE 1: Exhaustive 2^19 = 524,288 Sweep on 8x8 PEs (a = act_out!)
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

                // Pre-prime act_out with a_val = 0 on cycle -1, then stream a_val = 1..255 while checking previous a_val!
                act_in_8 = 8'h00;
                @(negedge clk);

                for (int a_val = 0; a_val < 256; a_val++) begin
                    // During this cycle, act_out holds a_val[7:0]; present next activation on act_in_8!
                    act_in_8  = (a_val + 1) & 8'hFF;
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
                a_4 = 4'h0;
                @(negedge clk);
                for (int a4 = 0; a4 < 16; a4++) begin
                    a_4   = (a4 + 1) & 4'hF;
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
        // PHASE 5: Nibble-Sliced W4A4 8b, 12b, 16b, 32b, and 64b (K=16 Packed!)
        // =====================================================================
        $display("[V2-TB] Phase 5: Nibble-sliced W4A4 8b, 12b, 16b, 32b, and 64b (K=16 packed) S*S/S*U/U*S/U*U...");
        for (int nn_case = 0; nn_case < 5; nn_case++) begin
            automatic int NN = (nn_case == 0) ? 2 : ((nn_case == 1) ? 3 : ((nn_case == 2) ? 4 : ((nn_case == 3) ? 8 : 16)));
            for (int smode = 0; smode < 4; smode++) begin
                automatic bit a_top_uns = smode[0];
                automatic bit w_top_uns = smode[1];
                logic [63:0]  A64_16 [0:15];
                logic [63:0]  W64_16 [0:15];
                logic [135:0] golden_136, hw_136;
                bit cur_bank, ever_signed;

                golden_136 = 136'd0;
                hw_136     = 136'd0;

                for (int k = 0; k < 16; k++) begin
                    logic [63:0] raw_a, raw_w;
                    seed = seed * 32'd1664525 + 32'd1013904223; raw_a[31:0]  = seed;
                    seed = seed * 32'd1664525 + 32'd1013904223; raw_a[63:32] = seed;
                    seed = seed * 32'd1664525 + 32'd1013904223; raw_w[31:0]  = seed;
                    seed = seed * 32'd1664525 + 32'd1013904223; raw_w[63:32] = seed;
                    if (NN < 16) begin
                        raw_a &= ((64'd1 << (NN*4)) - 1);
                        raw_w &= ((64'd1 << (NN*4)) - 1);
                        if (!a_top_uns && raw_a[NN*4 - 1]) raw_a |= (~64'd0 << (NN*4));
                        if (!w_top_uns && raw_w[NN*4 - 1]) raw_w |= (~64'd0 << (NN*4));
                    end
                    A64_16[k]  = raw_a;
                    W64_16[k]  = raw_w;
                    golden_136 = golden_136 + mul64_136(A64_16[k], W64_16[k], a_top_uns, w_top_uns);
                end

                npu_write_psum(1'b0, 0, 8'd20, 32'd0);
                cur_bank    = 1'b0;
                ever_signed = 1'b0;

                for (int d = 0; d <= 2*NN - 2; d++) begin
                    bit first_in_deg;
                    first_in_deg = 1'b1;

                    for (int i = 0; i < NN; i++) begin
                        int j;
                        j = d - i;
                        if (j >= 0 && j < NN) begin
                            logic [7:0] w_pack [0:7];
                            logic [7:0] a_pack [0:7];
                            bit ai_uns, wj_uns;
                            logic [1:0] psh;

                            ai_uns = (i < NN - 1) ? 1'b1 : a_top_uns;
                            wj_uns = (j < NN - 1) ? 1'b1 : w_top_uns;

                            for (int r = 0; r < 8; r++) begin
                                logic [3:0] a_lo, a_hi, w_lo, w_hi;
                                a_lo = (A64_16[2*r + 0] >> (4 * i)) & 4'hF;
                                a_hi = (A64_16[2*r + 1] >> (4 * i)) & 4'hF;
                                w_lo = (W64_16[2*r + 0] >> (4 * j)) & 4'hF;
                                w_hi = (W64_16[2*r + 1] >> (4 * j)) & 4'hF;
                                a_pack[r] = {a_hi, a_lo};
                                w_pack[r] = {w_hi, w_lo};
                            end

                            if (d == 0 && first_in_deg) psh = 2'b00;
                            else if (first_in_deg)      psh = ever_signed ? 2'b10 : 2'b11;
                            else                        psh = 2'b00;

                            npu_load_col0_weights(w_pack);
                            npu_run_col0_cohort_pass(cur_bank, 8'd20, a_pack, ai_uns, wj_uns, 1'b1, psh);
                            cur_bank     = ~cur_bank;
                            first_in_deg = 1'b0;
                            if (!ai_uns || !wj_uns) ever_signed = 1'b1;
                        end
                    end

                    npu_read_psum(cur_bank, 0, 8'd20, got32);
                    if (d < 2*NN - 2) begin
                        hw_136[4*d +: 4] = got32[3:0];
                    end else begin
                        for (int bb = 4*d; bb < 136; bb++) begin
                            automatic int src_b = bb - 4*d;
                            hw_136[bb] = (src_b < 32) ? got32[src_b] : (ever_signed ? got32[31] : 1'b0);
                        end
                    end
                end

                if (hw_136 !== golden_136) begin
                    $display("[FAIL] W4A4 %0db mode=%02b got=%034x exp=%034x", NN*4, smode, hw_136, golden_136);
                    errors++;
                    if (errors > 5) $fatal(1);
                end
            end
            $display("[V2-TB]   -> W4A4 nibble-sliced %0d-bit x %0d-bit (K=16 packed): PASS!", NN*4, NN*4);
        end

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

                // At k = 1 (addr 0), psum_in_shift = 2'b01 (<< 8); at k = 2 (addr 1), psum_in_shift = 2'b11 (>> 8)!
                if (k == 1)      begin npu_pa_addr = 8'd0; npu_psum_shift = 2'b01; end
                else if (k == 2) begin npu_pa_addr = 8'd1; npu_psum_shift = 2'b11; end
                else             begin npu_pa_addr = 8'd0; npu_psum_shift = 2'b00; end

                npu_pb_addr = (k >= 10 && k <= 11) ? 8'(k - 10) : 8'd0;
                for (int c = 0; c < 8; c++) begin
                    npu_pb_we[c] = (k >= (10 + c) && (k - (10 + c)) < 2);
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
        end
        $display("[V2-TB] Phase 6 PASS: All 8 columns skewed psum_in_shift dynamically without crosstalk!");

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
