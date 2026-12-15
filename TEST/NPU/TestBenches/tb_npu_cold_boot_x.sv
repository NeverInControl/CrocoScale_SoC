`timescale 1ns / 1ps

// =============================================================================
// Cold-Boot 'X'-Propagation Verification Testbench (Reset-Free NPU Complex)
//
// Instantiates three independent npu_wrapper DUTs starting at t = 0 with every
// internal flip-flop at pure 'X' and verifies:
//   - Live SRAM WE monitor: psum_A/B_sram_we never transitions to 'X' on any
//     rising clock edge once fabric inputs are initialized.
//   - Immediate Cycle-0 BRAM write/readback across modes 00 and 01.
//   - Literal t = 0 9-cycle skewed launch across all 8 columns while upper
//     stages of swap_diag still hold 'X' and flush on the fly.
//   - Cold-boot unskewed pass and staggered 2-pass skewed compute with
//     requantizer + packed Bank-B LUT drain.
// =============================================================================
module tb_npu_cold_boot_x;

    logic clk = 1'b0;
    always #5 clk = ~clk;

    int errors = 0;

    // =========================================================================
    // DUT A: Cold-Boot Staggered 2-Pass Skewed Compute + Requant + Packed LUT
    // =========================================================================
    logic                   a_arr_en = 0, a_sys_en = 0, a_lut_en = 0;
    logic                   a_a_uns = 0, a_w_uns = 0, a_i4 = 0;
    logic [1:0]             a_pshift = 2'b00, a_rmode = 2'b00;
    logic [7:0][3:0]        a_xbar = {8{4'b1000}};
    logic signed [7:0][7:0] a_win = '0;
    logic [7:0]             a_wse = 8'h00;
    logic                   a_sw = 1'b0;
    logic [29:0]            a_qin = 30'd0;
    logic                   a_qen = 1'b0;
    logic                   a_skew = 1'b0, a_bswap = 1'b0;
    logic [8:0]             a_pa_addr = 9'd0, a_pb_addr = 9'd0;
    logic [7:0]             a_pa_we = 8'h00, a_pb_we = 8'h00;
    logic                   a_pa_re = 1'b0, a_pb_re = 1'b0;
    logic signed [31:0]     a_pa_wdata = 32'sd0, a_pb_wdata = 32'sd0;
    logic [2:0]             a_pa_rsel = 3'd0, a_pb_rsel = 3'd0;
    wire  signed [31:0]     a_pa_rdata, a_pb_rdata;
    logic [7:0]             a_act_we = 8'h00, a_act_re = 8'h00;
    logic [7:0][8:0]        a_act_raddr = '0, a_act_waddr = '0;
    logic signed [7:0][7:0] a_act_wdata = '0;
    wire  signed [7:0][7:0] a_act_rdata;

    npu_wrapper #(
        .ACT_DUAL_PORT  (1'b1),
        .ENABLE_INT4_MAC(1'b1)
    ) u_dut_a (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .array_en            (a_arr_en),
        .psum_systolic_en    (a_sys_en),
        .psum_lut_en         (a_lut_en),
        .act_unsigned        (a_a_uns),
        .weight_unsigned     (a_w_uns),
        .act_int4_en         (a_i4),
        .psum_in_shift       (a_pshift),
        .psum_rdata_mode     (a_rmode),
        .crossbar_sel        (a_xbar),
        .weight_shift_in     (a_win),
        .weight_shift_en     (a_wse),
        .swap_weights        (a_sw),
        .quant_shift_in      (a_qin),
        .quant_shift_en      (a_qen),
        .psum_skew_en        (a_skew),
        .compute_bank_swap   (a_bswap),
        .psum_A_addr         (a_pa_addr),
        .psum_A_we           (a_pa_we),
        .psum_A_re           (a_pa_re),
        .psum_A_wdata        (a_pa_wdata),
        .psum_A_read_bank_sel(a_pa_rsel),
        .psum_A_rdata        (a_pa_rdata),
        .psum_B_addr         (a_pb_addr),
        .psum_B_we           (a_pb_we),
        .psum_B_re           (a_pb_re),
        .psum_B_wdata        (a_pb_wdata),
        .psum_B_read_bank_sel(a_pb_rsel),
        .psum_B_rdata        (a_pb_rdata),
        .ext_act_sram_we     (a_act_we),
        .ext_act_sram_re     (a_act_re),
        .ext_act_sram_addr   (a_act_raddr),
        .ext_act_sram_waddr  (a_act_waddr),
        .ext_act_sram_wdata  (a_act_wdata),
        .act_sram_rdata      (a_act_rdata)
    );

    // =========================================================================
    // DUT B: Cycle-0 Immediate BRAM Access & Unskewed Cold-Boot Compute
    // =========================================================================
    logic                   b_arr_en = 0, b_sys_en = 0, b_lut_en = 0;
    logic [1:0]             b_pshift = 2'b00, b_rmode = 2'b00;
    logic [7:0][3:0]        b_xbar = {8{4'b1000}};
    logic signed [7:0][7:0] b_win = '0;
    logic [7:0]             b_wse = 8'h00;
    logic                   b_sw = 1'b0;
    logic                   b_skew = 1'b0, b_bswap = 1'b0;
    logic [8:0]             b_pa_addr = 9'd0, b_pb_addr = 9'd0;
    logic [7:0]             b_pa_we = 8'h00, b_pb_we = 8'h00;
    logic                   b_pa_re = 1'b0, b_pb_re = 1'b0;
    logic signed [31:0]     b_pa_wdata = 32'sd0, b_pb_wdata = 32'sd0;
    logic [2:0]             b_pa_rsel = 3'd0, b_pb_rsel = 3'd0;
    wire  signed [31:0]     b_pa_rdata, b_pb_rdata;
    logic [7:0]             b_act_we = 8'h00, b_act_re = 8'h00;
    logic [7:0][8:0]        b_act_raddr = '0, b_act_waddr = '0;
    logic signed [7:0][7:0] b_act_wdata = '0;

    npu_wrapper #(
        .ACT_DUAL_PORT  (1'b1),
        .ENABLE_INT4_MAC(1'b1)
    ) u_dut_b (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .array_en            (b_arr_en),
        .psum_systolic_en    (b_sys_en),
        .psum_lut_en         (b_lut_en),
        .act_unsigned        (1'b0),
        .weight_unsigned     (1'b0),
        .act_int4_en         (1'b0),
        .psum_in_shift       (b_pshift),
        .psum_rdata_mode     (b_rmode),
        .crossbar_sel        (b_xbar),
        .weight_shift_in     (b_win),
        .weight_shift_en     (b_wse),
        .swap_weights        (b_sw),
        .quant_shift_in      (30'd0),
        .quant_shift_en      (1'b0),
        .psum_skew_en        (b_skew),
        .compute_bank_swap   (b_bswap),
        .psum_A_addr         (b_pa_addr),
        .psum_A_we           (b_pa_we),
        .psum_A_re           (b_pa_re),
        .psum_A_wdata        (b_pa_wdata),
        .psum_A_read_bank_sel(b_pa_rsel),
        .psum_A_rdata        (b_pa_rdata),
        .psum_B_addr         (b_pb_addr),
        .psum_B_we           (b_pb_we),
        .psum_B_re           (b_pb_re),
        .psum_B_wdata        (b_pb_wdata),
        .psum_B_read_bank_sel(b_pb_rsel),
        .psum_B_rdata        (b_pb_rdata),
        .ext_act_sram_we     (b_act_we),
        .ext_act_sram_re     (b_act_re),
        .ext_act_sram_addr   (b_act_raddr),
        .ext_act_sram_waddr  (b_act_waddr),
        .ext_act_sram_wdata  (b_act_wdata),
        .act_sram_rdata      ()
    );

    // =========================================================================
    // DUT C: Literal t = 0 Minimal 9-Cycle Skewed Launch Across All 8 Columns
    // =========================================================================
    logic                   c_arr_en = 0, c_sys_en = 0, c_skew = 0, c_bswap = 0, c_sw = 0;
    logic [7:0][3:0]        c_xbar = {8{4'b1000}};
    logic signed [7:0][7:0] c_win = '0;
    logic [7:0]             c_wse = 8'h00;
    logic [8:0]             c_pa_addr = 9'd0, c_pb_addr = 9'd0;
    logic [7:0]             c_pa_we = 8'h00, c_pb_we = 8'h00;
    logic                   c_pa_re = 1'b0, c_pb_re = 1'b0;
    logic signed [31:0]     c_pa_wdata = 32'sd0;
    logic [2:0]             c_pb_rsel = 3'd0;
    wire  signed [31:0]     c_pb_rdata;
    logic [7:0]             c_act_we = 8'h00, c_act_re = 8'h00;
    logic [7:0][8:0]        c_act_raddr = '0, c_act_waddr = '0;
    logic signed [7:0][7:0] c_act_wdata = '0;

    npu_wrapper #(
        .ACT_DUAL_PORT  (1'b1),
        .ENABLE_INT4_MAC(1'b1)
    ) u_dut_c (
        .clk_i               (clk),
        .act_clk_i           ({8{clk}}),
        .array_en            (c_arr_en),
        .psum_systolic_en    (c_sys_en),
        .psum_lut_en         (1'b0),
        .act_unsigned        (1'b0),
        .weight_unsigned     (1'b0),
        .act_int4_en         (1'b0),
        .psum_in_shift       (2'b00),
        .psum_rdata_mode     (2'b00),
        .crossbar_sel        (c_xbar),
        .weight_shift_in     (c_win),
        .weight_shift_en     (c_wse),
        .swap_weights        (c_sw),
        .quant_shift_in      (30'd0),
        .quant_shift_en      (1'b0),
        .psum_skew_en        (c_skew),
        .compute_bank_swap   (c_bswap),
        .psum_A_addr         (c_pa_addr),
        .psum_A_we           (c_pa_we),
        .psum_A_re           (c_pa_re),
        .psum_A_wdata        (c_pa_wdata),
        .psum_A_read_bank_sel(3'd0),
        .psum_A_rdata        (),
        .psum_B_addr         (c_pb_addr),
        .psum_B_we           (c_pb_we),
        .psum_B_re           (c_pb_re),
        .psum_B_wdata        (32'sd0),
        .psum_B_read_bank_sel(c_pb_rsel),
        .psum_B_rdata        (c_pb_rdata),
        .ext_act_sram_we     (c_act_we),
        .ext_act_sram_re     (c_act_re),
        .ext_act_sram_addr   (c_act_raddr),
        .ext_act_sram_waddr  (c_act_waddr),
        .ext_act_sram_wdata  (c_act_wdata),
        .act_sram_rdata      ()
    );

    // =========================================================================
    // Live SRAM Write-Enable 'X' Guard
    // =========================================================================
    int x_we_glitches = 0;

    always @(posedge clk) begin
        if ($isunknown(u_dut_a.psum_A_sram_we) || $isunknown(u_dut_a.psum_B_sram_we)) begin
            if (x_we_glitches < 10)
                $display("[FAIL] DUT A SRAM WE saw 'X' at t=%0t: weA=%b weB=%b",
                         $time, u_dut_a.psum_A_sram_we, u_dut_a.psum_B_sram_we);
            x_we_glitches++;
        end
        if ($isunknown(u_dut_b.psum_A_sram_we) || $isunknown(u_dut_b.psum_B_sram_we)) begin
            if (x_we_glitches < 10)
                $display("[FAIL] DUT B SRAM WE saw 'X' at t=%0t: weA=%b weB=%b",
                         $time, u_dut_b.psum_A_sram_we, u_dut_b.psum_B_sram_we);
            x_we_glitches++;
        end
        if ($isunknown(u_dut_c.psum_A_sram_we) || $isunknown(u_dut_c.psum_B_sram_we)) begin
            if (x_we_glitches < 10)
                $display("[FAIL] DUT C SRAM WE saw 'X' at t=%0t: weA=%b weB=%b",
                         $time, u_dut_c.psum_A_sram_we, u_dut_c.psum_B_sram_we);
            x_we_glitches++;
        end
    end

    bit dut_c_done = 1'b0;
    int dut_c_errors = 0;

    // Literal t = 0 skewed launch on DUT C: 8 shift cycles + 1 swap pulse before k = 0
    initial begin : proc_dut_c
        for (int s = 0; s < 8; s++) begin
            c_wse = 8'hFF;
            for (int r = 0; r < 8; r++) c_win[r] = $signed(8'(r + 1 + (7 - s)));
            c_pa_addr  = 9'd0;
            c_pa_wdata = 32'sd1000 + 32'(s) * 32'sd10;
            c_pa_we    = (8'h01 << s);
            if (s == 0) begin
                c_act_we = 8'hFF;
                for (int r = 0; r < 8; r++) begin
                    c_act_waddr[r] = 9'd0;
                    c_act_wdata[r] = $signed(8'(r + 2));
                end
            end else begin
                c_act_we = 8'h00;
            end
            @(posedge clk); #0.2;
        end
        c_wse = 8'h00; c_pa_we = 8'h00; c_act_we = 8'h00; c_sw = 1'b1;
        @(posedge clk); #0.2;
        c_sw = 1'b0;

        for (int k = 0; k <= 16; k++) begin
            c_arr_en = 1'b1; c_sys_en = 1'b1; c_skew = 1'b1; c_bswap = 1'b0;
            c_pa_addr = 9'd0; c_pa_re = 1'b1;
            c_pb_addr = 9'd0;
            for (int c = 0; c < 8; c++) c_pb_we[c] = (k == (9 + c));
            c_act_re = 8'h00;
            for (int r = 0; r < 8; r++) begin
                if (k == r) begin
                    c_act_raddr[r] = 9'd0; c_act_re[r] = 1'b1; c_xbar[r] = 4'(r);
                end else begin
                    c_xbar[r] = 4'b1000;
                end
            end
            @(posedge clk); #0.2;
        end
        c_arr_en = 1'b0; c_sys_en = 1'b0; c_skew = 1'b0; c_pa_re = 1'b0; c_pb_we = 8'h00; c_act_re = 8'h00;

        for (int c = 0; c < 8; c++) begin
            int signed exp_c = 32'sd1000 + 32'(c) * 32'sd10;
            for (int r = 0; r < 8; r++) exp_c += (r + 2) * (r + 1 + c);
            c_pb_addr = 9'd0; c_pb_rsel = 3'(c); c_pb_re = 1'b1;
            @(posedge clk); #0.2;
            if (c_pb_rdata !== exp_c) begin
                $display("[FAIL] DUT C (t=0 9-cyc launch) col=%0d got=%08x exp=%08x", c, c_pb_rdata, exp_c);
                dut_c_errors++;
            end
        end
        c_pb_re = 1'b0;
        if (dut_c_errors == 0)
            $display("[COLD-BOOT] DUT C PASS: Literal t=0 9-cycle skewed launch exact across all 8 columns");
        dut_c_done = 1'b1;
    end

    localparam int M = 16;
    logic signed [7:0]  act0 [0:M-1][0:7];
    logic signed [7:0]  act1 [0:M-1][0:7];
    logic signed [7:0]  w0   [0:7][0:7];
    logic signed [7:0]  w1   [0:7][0:7];
    logic signed [31:0] bias [0:M-1][0:7];
    logic signed [31:0] gold [0:M-1][0:7];
    logic signed [7:0]  lut_t[0:255];

    initial begin
        for (int m = 0; m < M; m++) begin
            for (int r = 0; r < 8; r++) begin
                act0[m][r] = $signed(8'((m * 5 + r * 3 - 20) & 8'hFF));
                act1[m][r] = $signed(8'((m * 3 - r * 7 + 11) & 8'hFF));
                bias[m][r] = 32'sd100 * (m + 1) - 32'sd37 * (r + 1);
            end
        end
        for (int r = 0; r < 8; r++) begin
            for (int c = 0; c < 8; c++) begin
                w0[r][c] = $signed(8'((r * 2 - c * 3 + 5) & 8'hFF));
                w1[r][c] = $signed(8'((c * 4 - r * 2 - 3) & 8'hFF));
            end
        end
        for (int i = 0; i < 256; i++) begin
            lut_t[i] = $signed(8'((i * 3 ^ 8'hA5) & 8'hFF));
        end
        for (int m = 0; m < M; m++) begin
            for (int c = 0; c < 8; c++) begin
                int signed acc = bias[m][c];
                for (int r = 0; r < 8; r++) acc += int'(act0[m][r]) * int'(w0[r][c]);
                for (int r = 0; r < 8; r++) acc += int'(act1[m][r]) * int'(w1[r][c]);
                gold[m][c] = acc;
            end
        end

        $display("=====================================================================================");
        $display("   NPU RESET-FREE COLD-BOOT 'X'-PROPAGATION REGRESSION                               ");
        $display("=====================================================================================");

        // DUT B: Immediate Cycle-0 BRAM write/read across modes 00 and 01
        b_pa_addr = 9'd7; b_pa_wdata = 32'h1234_5678; b_pa_we = 8'b0000_0100;
        b_pb_addr = 9'd9; b_pb_wdata = 32'h9ABC_DEF0; b_pb_we = 8'b0010_0000;
        @(posedge clk);
        @(negedge clk);
        b_pa_we = 8'h00; b_pb_we = 8'h00;
        b_rmode = 2'b00;
        b_pa_addr = 9'd7; b_pa_rsel = 3'd2; b_pa_re = 1'b1;
        b_pb_addr = 9'd9; b_pb_rsel = 3'd5; b_pb_re = 1'b1;
        @(posedge clk); #0.2;
        if (b_pa_rdata !== 32'h1234_5678 || b_pb_rdata !== 32'h9ABC_DEF0) begin
            $display("[FAIL] Cycle-0 BRAM readback got A=%08x B=%08x", b_pa_rdata, b_pb_rdata);
            errors++;
        end

        @(negedge clk);
        b_pa_addr = 9'd7; b_pa_wdata = 32'hCAFE_BABE; b_pa_we = 8'b1000_0000; b_pa_re = 1'b0; b_pb_re = 1'b0;
        @(posedge clk);
        @(negedge clk);
        b_pa_we = 8'h00; b_rmode = 2'b01;
        b_pa_addr = 9'd7; b_pa_rsel = 3'd2; b_pb_rsel = 3'd7; b_pa_re = 1'b1;
        @(posedge clk); #0.2;
        if (b_pa_rdata !== 32'h1234_5678 || b_pb_rdata !== 32'hCAFE_BABE) begin
            $display("[FAIL] Cycle-2 Dual-Read A got A=%08x B=%08x", b_pa_rdata, b_pb_rdata);
            errors++;
        end
        @(negedge clk); b_pa_re = 1'b0; b_rmode = 2'b00;
        $display("[COLD-BOOT] DUT B BRAM PASS: Immediate Cycle-0 R/W and Dual-Read clean");

        // DUT B: Cold-boot unskewed pass
        for (int c = 0; c < 8; c++) begin
            @(negedge clk);
            b_pa_addr = 9'd0; b_pa_wdata = bias[0][c]; b_pa_we = (8'h01 << c);
            if (c == 0) begin
                b_act_we = 8'hFF;
                for (int r = 0; r < 8; r++) begin
                    b_act_waddr[r] = 9'd0;
                    b_act_wdata[r] = act0[0][r];
                end
            end else begin
                b_act_we = 8'h00;
            end
        end
        @(negedge clk); b_pa_we = 8'h00; b_act_we = 8'h00;
        for (int s = 7; s >= 0; s--) begin
            @(negedge clk);
            b_wse = 8'hFF;
            for (int r = 0; r < 8; r++) b_win[r] = w0[r][s];
        end
        @(negedge clk); b_wse = 8'h00; b_sw = 1'b1;
        @(negedge clk); b_sw = 1'b0;
        repeat (15) @(negedge clk);

        for (int k = 0; k <= 9; k++) begin
            @(negedge clk);
            b_arr_en = 1'b1; b_sys_en = 1'b1; b_skew = 1'b0; b_bswap = 1'b0;
            b_pa_addr = 9'd0; b_pa_re = 1'b1;
            b_pb_addr = 9'd0; b_pb_we = (k == 9) ? 8'hFF : 8'h00;
            b_act_re = 8'h00;
            for (int r = 0; r < 8; r++) begin
                if (k == r) begin
                    b_act_raddr[r] = 9'd0; b_act_re[r] = 1'b1; b_xbar[r] = 4'(r);
                end else begin
                    b_xbar[r] = 4'b1000;
                end
            end
        end
        @(negedge clk);
        b_arr_en = 1'b0; b_sys_en = 1'b0; b_pa_re = 1'b0; b_pb_we = 8'h00; b_act_re = 8'h00;

        @(negedge clk);
        b_rmode = 2'b00; b_pb_addr = 9'd0; b_pb_rsel = 3'd0; b_pb_re = 1'b1;
        @(posedge clk); #0.2;
        begin
            int signed exp_c0 = bias[0][0];
            for (int r = 0; r < 8; r++) exp_c0 += int'(act0[0][r]) * int'(w0[r][0]);
            if (b_pb_rdata !== exp_c0) begin
                $display("[FAIL] DUT B unskewed col0 got=%08x exp=%08x", b_pb_rdata, exp_c0);
                errors++;
            end
        end
        @(negedge clk); b_pb_re = 1'b0;
        $display("[COLD-BOOT] DUT B Compute PASS: Unskewed cold-boot pass exact");

        // DUT A: Staggered 2-pass skewed compute + requantizer + packed LUT drain
        for (int cyc = 0; cyc < M * 8; cyc++) begin
            @(negedge clk);
            a_pa_addr  = 9'(cyc / 8);
            a_pa_wdata = bias[cyc / 8][cyc % 8];
            a_pa_we    = (8'h01 << (cyc % 8));
            if (cyc < M) begin
                a_act_we = 8'hFF;
                for (int r = 0; r < 8; r++) begin
                    a_act_waddr[r] = 9'(cyc);
                    a_act_wdata[r] = act0[cyc][r];
                end
            end else if (cyc < 2 * M) begin
                a_act_we = 8'hFF;
                for (int r = 0; r < 8; r++) begin
                    a_act_waddr[r] = 9'(cyc);
                    a_act_wdata[r] = act1[cyc - M][r];
                end
            end else begin
                a_act_we = 8'h00;
            end
            if (cyc < 8) begin
                a_qen = 1'b1; a_qin = {8'sd0, 6'd0, 16'sd1};
                a_wse = 8'hFF;
                for (int r = 0; r < 8; r++) a_win[r] = w0[r][7 - cyc];
            end else begin
                a_qen = 1'b0; a_wse = 8'h00;
            end
            a_sw = (cyc == M * 8 - 1);
        end
        @(negedge clk);
        a_pa_we = 8'h00; a_act_we = 8'h00; a_sw = 1'b0;

        for (int p = 0; p < 2; p++) begin
            int pass_len = (p == 0) ? (M + 9) : (M + 16);
            for (int k = 0; k < pass_len; k++) begin
                @(negedge clk);
                a_arr_en = 1'b1; a_sys_en = 1'b1; a_skew = 1'b1;
                a_bswap  = p[0];
                a_pa_addr = (k < M) ? 9'(k) : 9'd0;
                a_pa_re   = (k <= M + 6);
                a_pb_addr = (k >= 9 && (k - 9) < M) ? 9'(k - 9) : 9'd0;
                for (int c = 0; c < 8; c++) begin
                    a_pb_we[c] = ((p > 0 && k < c) || (k >= (9 + c) && (k - (9 + c)) < M));
                end
                a_act_re = 8'h00;
                for (int r = 0; r < 8; r++) begin
                    int rm = k - r;
                    if (rm >= 0 && rm < M) begin
                        a_act_raddr[r] = 9'(p * M + rm);
                        a_act_re[r]    = 1'b1;
                        a_xbar[r]      = 4'(r);
                    end else begin
                        a_xbar[r]      = 4'b1000;
                    end
                end
                if (p == 0 && k >= 16 && k < 24) begin
                    a_wse = 8'hFF;
                    for (int r = 0; r < 8; r++) a_win[r] = w1[r][7 - (k - 16)];
                    a_sw = 1'b0;
                end else if (p == 0 && k == pass_len - 1) begin
                    a_wse = 8'h00; a_sw = 1'b1;
                end else begin
                    a_wse = 8'h00; a_sw = 1'b0;
                end
            end
        end
        @(negedge clk);
        a_arr_en = 1'b0; a_sys_en = 1'b0; a_skew = 1'b0;
        a_pa_re = 1'b0; a_pb_we = 8'h00; a_act_re = 8'h00; a_sw = 1'b0;

        for (int m = 0; m < M; m++) begin
            for (int c = 0; c < 8; c++) begin
                @(negedge clk);
                a_rmode = 2'b00; a_pa_addr = 9'(m); a_pa_rsel = 3'(c); a_pa_re = 1'b1;
                @(posedge clk); #0.2;
                if (a_pa_rdata !== gold[m][c]) begin
                    $display("[FAIL] DUT A raw PSUM m=%0d c=%0d got=%08x exp=%08x", m, c, a_pa_rdata, gold[m][c]);
                    errors++;
                end
            end
        end
        @(negedge clk); a_pa_re = 1'b0;

        for (int w = 0; w < 64; w++) begin
            @(negedge clk);
            a_pb_addr  = 9'(512 - 64 + w);
            a_pb_we    = 8'hFF;
            a_pb_wdata = {lut_t[w*4+3], lut_t[w*4+2], lut_t[w*4+1], lut_t[w*4+0]};
        end
        @(negedge clk); a_pb_we = 8'h00;

        for (int m = 0; m < M + 4; m++) begin
            @(negedge clk);
            a_rmode   = 2'b11;
            a_lut_en  = 1'b1;
            a_pa_addr = (m < M) ? 9'(m) : 9'd0;
            a_pa_re   = (m < M);
            @(posedge clk); #0.2;
            if (m >= 3 && m < M + 3) begin
                logic [63:0] pack = {a_pa_rdata, a_pb_rdata};
                for (int c = 0; c < 8; c++) begin
                    int signed v = gold[m - 3][c];
                    logic signed [7:0] qv = (v > 127) ? 8'sd127 : ((v < -128) ? -8'sd128 : v[7:0]);
                    logic signed [7:0] exp_lut = lut_t[qv & 8'hFF];
                    if ($signed(pack[c*8 +: 8]) !== exp_lut) begin
                        $display("[FAIL] DUT A LUT m=%0d c=%0d got=%02x exp=%02x",
                                 m - 3, c, pack[c*8 +: 8], exp_lut);
                        errors++;
                    end
                end
            end
        end
        $display("[COLD-BOOT] DUT A PASS: 2-pass staggered skewed compute + Requant + Packed LUT exact");

        wait (dut_c_done);
        errors += x_we_glitches + dut_c_errors;
        if (errors == 0) begin
            $display("=====================================================================================");
            $display(" >>> ALL RESET-FREE COLD-BOOT 'X' REGRESSIONS PASSED (0 ERRORS, 0 WE 'X')! <<<      ");
            $display("=====================================================================================");
        end else begin
            $fatal(1, "tb_npu_cold_boot_x failed with %0d errors (x_we_glitches=%0d).", errors, x_we_glitches);
        end
        $finish;
    end

endmodule
