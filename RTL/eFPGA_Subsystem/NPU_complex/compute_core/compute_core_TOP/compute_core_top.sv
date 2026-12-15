`timescale 1ns / 1ps

module compute_core_top #(
    parameter int ARRAY_HEIGHT     = 8,
    parameter int ARRAY_WIDTH      = 8,
    parameter int TILE_SIZE        = 16,
    parameter int ACT_HALO_PAD     = 2,
    parameter int PSUM_WORDS       = 512,
    parameter int ACT_WORDS        = 512,
    parameter int ACTIVATION_WIDTH = 8,
    parameter int WEIGHT_WIDTH     = 8,
    parameter int PSUM_WIDTH       = 32,
    parameter int SCALE_WIDTH      = 16,
    parameter bit ENABLE_INT4_MAC  = 1'b1,

    localparam int PSUM_ADDR_WIDTH = $clog2(PSUM_WORDS),
    localparam int ACT_ADDR_WIDTH  = $clog2(ACT_WORDS),
    localparam int NUM_ACT_BANKS   = ARRAY_HEIGHT,
    localparam int XBAR_SEL_WIDTH  = $clog2(ARRAY_HEIGHT) + 1,
    localparam int BANK_SEL_WIDTH  = $clog2(ARRAY_WIDTH),
    localparam int PROD_WIDTH      = PSUM_WIDTH + SCALE_WIDTH,
    localparam int SHIFT_WIDTH     = $clog2(PROD_WIDTH),
    localparam int QUANT_CFG_WIDTH = SCALE_WIDTH + SHIFT_WIDTH + ACTIVATION_WIDTH
)(
    input  wire                                                              clk_i,

    // Core Execution & Multi-Precision Controls
    input  wire                                                              array_en,
    input  wire                                                              psum_systolic_en,
    input  wire                                                              psum_lut_en,
    input  wire                                                              act_unsigned,
    input  wire                                                              weight_unsigned,
    input  wire                                                              act_int4_en,
    input  wire        [1:0]                                                 psum_in_shift,

    // Crossbar Routing
    input  wire        [ARRAY_HEIGHT-1:0][XBAR_SEL_WIDTH-1:0]                crossbar_sel,

    // Per-Row Weight Shift Interface
    input  wire signed [ARRAY_HEIGHT-1:0][WEIGHT_WIDTH-1:0]                  weight_shift_in,
    input  wire        [ARRAY_HEIGHT-1:0]                                    weight_shift_en,
    input  wire                                                              swap_weights,

    // Quantizer Shift Chain Configuration
    input  wire        [QUANT_CFG_WIDTH-1:0]                                 quant_shift_in,
    input  wire                                                              quant_shift_en,

    // PSum Datapath & Mode Controls
    input  wire                                                              psum_skew_en,
    input  wire                                                              compute_bank_swap,
    input  wire        [1:0]                                                 psum_rdata_mode,

    // Fabric PSum Port A Interface
    input  wire        [PSUM_ADDR_WIDTH-1:0]                                 psum_A_addr,
    input  wire        [ARRAY_WIDTH-1:0]                                     psum_A_we,
    input  wire                                                              psum_A_re,
    input  wire signed [PSUM_WIDTH-1:0]                                      psum_A_wdata,
    input  wire        [BANK_SEL_WIDTH-1:0]                                  psum_A_read_bank_sel,
    output logic signed [PSUM_WIDTH-1:0]                                     psum_A_rdata,

    // Fabric PSum Port B Interface
    input  wire        [PSUM_ADDR_WIDTH-1:0]                                 psum_B_addr,
    input  wire        [ARRAY_WIDTH-1:0]                                     psum_B_we,
    input  wire                                                              psum_B_re,
    input  wire signed [PSUM_WIDTH-1:0]                                      psum_B_wdata,
    input  wire        [BANK_SEL_WIDTH-1:0]                                  psum_B_read_bank_sel,
    output logic signed [PSUM_WIDTH-1:0]                                     psum_B_rdata,

    // Physical Interface to Activation Buffer Block (Slice 3)
    input  wire signed [NUM_ACT_BANKS-1:0][ACTIVATION_WIDTH-1:0]             act_sram_rdata,

    // Physical Interface to PSum Requant Block Bank A (Slice 5)
    output logic       [ARRAY_WIDTH-1:0][PSUM_ADDR_WIDTH-1:0]                psum_A_sram_addr,
    output logic       [ARRAY_WIDTH-1:0]                                     psum_A_sram_we,
    output logic       [ARRAY_WIDTH-1:0]                                     psum_A_sram_re,
    output logic signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]                    psum_A_sram_wdata,
    input  wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]                     psum_A_sram_rdata,

    // Physical Interface to PSum Container Block Bank B (Slice 5)
    output logic       [ARRAY_WIDTH-1:0][PSUM_ADDR_WIDTH-1:0]                psum_B_sram_addr,
    output logic       [ARRAY_WIDTH-1:0]                                     psum_B_sram_we,
    output logic       [ARRAY_WIDTH-1:0]                                     psum_B_sram_re,
    output logic signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]                    psum_B_sram_wdata,
    input  wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]                     psum_B_sram_rdata
);

    wire clk_compute;
    wire swap_step_en = !psum_systolic_en || array_en;

    // =========================================================================
    // Crossbar Pipeline & Instance (Frozen by clk_compute on array_en = 0)
    // =========================================================================
    logic [ARRAY_HEIGHT-1:0][XBAR_SEL_WIDTH-1:0] crossbar_sel_pipe;

    always_ff @(posedge clk_compute) begin
        crossbar_sel_pipe <= crossbar_sel;
    end

    wire signed [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0] xbar_out;

    npu_crossbar #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH)
    ) xbar_inst (
        .in_data     (act_sram_rdata),
        .crossbar_sel(crossbar_sel_pipe),
        .out_data    (xbar_out)
    );

    // =========================================================================
    // Precision, Pre-Shift & Skew Control Pipeline (Frozen by clk_compute)
    // =========================================================================
    logic       act_unsigned_reg;
    logic       weight_unsigned_reg;
    logic       act_int4_en_reg;
    logic [1:0] psum_in_shift_reg;
    logic       psum_skew_en_q;

    always_ff @(posedge clk_compute) begin
        act_unsigned_reg    <= act_unsigned;
        weight_unsigned_reg <= weight_unsigned;
        act_int4_en_reg     <= ENABLE_INT4_MAC ? act_int4_en : 1'b0;
        psum_in_shift_reg   <= psum_in_shift;
        psum_skew_en_q      <= psum_skew_en;
    end

    // =========================================================================
    // Systolic Array Core
    // =========================================================================
    logic signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0] array_psum_in;
    wire  signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0] array_psum_out;

    systolic_array #(
        .ARRAY_HEIGHT    (ARRAY_HEIGHT),
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .WEIGHT_WIDTH    (WEIGHT_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH),
        .ENABLE_INT4_MAC (ENABLE_INT4_MAC)
    ) array_inst (
        .clk_i          (clk_i),
        .array_en       (array_en),
        .swap_step_en   (swap_step_en),
        .clk_compute_o  (clk_compute),
        .act_unsigned   (act_unsigned_reg),
        .weight_unsigned(weight_unsigned_reg),
        .act_int4_en    (act_int4_en_reg),
        .act_in         (xbar_out),
        .psum_in        (array_psum_in),
        .psum_out       (array_psum_out),
        .weight_shift_in(weight_shift_in),
        .weight_shift_en(weight_shift_en),
        .swap_weights   (swap_weights)
    );

    // =========================================================================
    // Address, Bank Swap & Pre-Shift Skew Pipeline Registers (clk_compute)
    // =========================================================================
    logic [PSUM_ADDR_WIDTH-1:0] psum_A_addr_col [ARRAY_WIDTH];
    logic [PSUM_ADDR_WIDTH-1:0] psum_B_addr_col [ARRAY_WIDTH];
    logic                       addr_swap_col   [ARRAY_WIDTH];
    logic                       rdata_swap_col  [ARRAY_WIDTH];
    logic [1:0]                 psum_shift_col  [ARRAY_WIDTH];

    reg   [PSUM_ADDR_WIDTH-1:0] pipe_A_addr     [1:ARRAY_WIDTH-1];
    reg   [PSUM_ADDR_WIDTH-1:0] pipe_B_addr     [1:ARRAY_WIDTH-1];
    reg                         pipe_bank_swap  [1:ARRAY_WIDTH];
    reg   [1:0]                 pipe_psum_shift [1:ARRAY_WIDTH-1];

    assign psum_A_addr_col[0] = psum_A_addr;
    assign psum_B_addr_col[0] = psum_B_addr;
    assign addr_swap_col[0]   = compute_bank_swap;
    assign rdata_swap_col[0]  = pipe_bank_swap[1];
    assign psum_shift_col[0]  = psum_in_shift_reg;

    always_ff @(posedge clk_compute) begin
        pipe_A_addr[1]     <= psum_A_addr;
        pipe_B_addr[1]     <= psum_B_addr;
        pipe_bank_swap[1]  <= compute_bank_swap;
        pipe_psum_shift[1] <= psum_in_shift_reg;

        for (int col = 2; col < ARRAY_WIDTH; col++) begin
            pipe_A_addr[col]     <= pipe_A_addr[col-1];
            pipe_B_addr[col]     <= pipe_B_addr[col-1];
            pipe_psum_shift[col] <= pipe_psum_shift[col-1];
        end
        for (int col = 2; col <= ARRAY_WIDTH; col++) begin
            pipe_bank_swap[col]  <= pipe_bank_swap[col-1];
        end
    end

    genvar col;
    generate
        for (col = 1; col < ARRAY_WIDTH; col++) begin : gen_col_skew_mux
            assign psum_A_addr_col[col] = psum_skew_en   ? pipe_A_addr[col]      : psum_A_addr;
            assign psum_B_addr_col[col] = psum_skew_en   ? pipe_B_addr[col]      : psum_B_addr;
            assign addr_swap_col[col]   = psum_skew_en   ? pipe_bank_swap[col]   : compute_bank_swap;
            assign rdata_swap_col[col]  = psum_skew_en_q ? pipe_bank_swap[col+1] : pipe_bank_swap[1];
            assign psum_shift_col[col]  = psum_skew_en_q ? pipe_psum_shift[col]  : psum_in_shift_reg;
        end
    endgenerate

    // =========================================================================
    // Memory Routing & Multi-Precision PSum Pre-Shift Multiplexers
    // =========================================================================
    wire [BANK_SEL_WIDTH-1:0] sel_a = BANK_SEL_WIDTH'(psum_A_read_bank_sel);
    wire [BANK_SEL_WIDTH-1:0] sel_b = BANK_SEL_WIDTH'(psum_B_read_bank_sel);

    wire        [ARRAY_WIDTH-1:0][QUANT_CFG_WIDTH-1:0]  quant_cfg;
    wire signed [ARRAY_WIDTH-1:0][ACTIVATION_WIDTH-1:0] quant_direct_act;
    wire signed [ARRAY_WIDTH-1:0][ACTIVATION_WIDTH-1:0] requant_out_act;
    wire        [ARRAY_WIDTH-1:0][PSUM_ADDR_WIDTH-1:0]  lut_bank_B_addr;

    logic signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0] raw_psum_in;

    always_comb begin : blk_mem_routing
        for (int i = 0; i < ARRAY_WIDTH; i++) begin
            raw_psum_in[i] = (!rdata_swap_col[i]) ? psum_A_sram_rdata[i] : psum_B_sram_rdata[i];

            case (psum_shift_col[i])
                2'b00:   array_psum_in[i] = raw_psum_in[i];
                2'b01:   array_psum_in[i] = {raw_psum_in[i][PSUM_WIDTH-ACTIVATION_WIDTH-1:0], {ACTIVATION_WIDTH{1'b0}}};
                2'b10:   array_psum_in[i] = {{ACTIVATION_WIDTH{raw_psum_in[i][PSUM_WIDTH-1]}}, raw_psum_in[i][PSUM_WIDTH-1:ACTIVATION_WIDTH]};
                default: array_psum_in[i] = {{ACTIVATION_WIDTH{1'b0}}, raw_psum_in[i][PSUM_WIDTH-1:ACTIVATION_WIDTH]};
            endcase

            // Symmetric 2-Port Systolic Routing:
            //   - psum_systolic_en = 0: Port A <-> Physical Bank A, Port B <-> Physical Bank B
            //   - psum_systolic_en = 1: Port A = Systolic Read, Port B = Systolic Write
            // Explicit bitwise AND gating on WE/RE ensures 0 & 'X' === 0 at the gate level,
            // preventing unknown select values from corrupting SRAMs during cold-boot flush.
            if (psum_systolic_en) begin
                psum_A_sram_addr[i]  = (!addr_swap_col[i]) ? psum_A_addr_col[i] : psum_B_addr_col[i];
                psum_B_sram_addr[i]  = (!addr_swap_col[i]) ? psum_B_addr_col[i] : psum_A_addr_col[i];
                psum_A_sram_wdata[i] = (!addr_swap_col[i]) ? psum_A_wdata       : array_psum_out[i];
                psum_B_sram_wdata[i] = (!addr_swap_col[i]) ? array_psum_out[i]  : psum_B_wdata;

                psum_A_sram_we[i]    = psum_B_we[i] &  addr_swap_col[i];
                psum_B_sram_we[i]    = psum_B_we[i] & ~addr_swap_col[i];
                psum_A_sram_re[i]    = psum_A_re    & ~addr_swap_col[i];
                psum_B_sram_re[i]    = psum_A_re    &  addr_swap_col[i];
            end else begin
                psum_A_sram_addr[i]  = psum_A_addr_col[i];
                psum_A_sram_we[i]    = psum_A_we[i];
                psum_A_sram_wdata[i] = psum_A_wdata;

                psum_B_sram_addr[i]  = psum_B_addr_col[i];
                psum_B_sram_we[i]    = psum_B_we[i];
                psum_B_sram_wdata[i] = psum_B_wdata;

                case (psum_rdata_mode)
                    2'b00: begin
                        psum_A_sram_re[i] = psum_A_re && (BANK_SEL_WIDTH'(i) == sel_a);
                        psum_B_sram_re[i] = psum_B_re && (BANK_SEL_WIDTH'(i) == sel_b);
                    end
                    2'b01: begin
                        psum_A_sram_re[i] = psum_A_re && ((BANK_SEL_WIDTH'(i) == sel_a) || (BANK_SEL_WIDTH'(i) == sel_b));
                        psum_B_sram_re[i] = 1'b0;
                    end
                    2'b10: begin
                        psum_A_sram_re[i] = 1'b0;
                        psum_B_sram_re[i] = psum_B_re && ((BANK_SEL_WIDTH'(i) == sel_a) || (BANK_SEL_WIDTH'(i) == sel_b));
                    end
                    default: begin
                        psum_A_sram_re[i] = psum_A_re;
                        psum_B_sram_re[i] = 1'b0;
                    end
                endcase
            end

            // In LUT mode, Bank B serves the packed activation lookup table at
            // the top of Bank B (PSUM_WORDS - 64 .. PSUM_WORDS - 1) and blocks writes.
            if (psum_lut_en) begin
                psum_B_sram_addr[i] = lut_bank_B_addr[i];
                psum_B_sram_we[i]   = 1'b0;
                psum_B_sram_re[i]   = 1'b1;
            end
        end
    end

    // =========================================================================
    // Quantizer Configuration Shift Chain & Relocated Requantizer / Packed LUT
    // =========================================================================
    quant_shift_chain #(
        .ARRAY_WIDTH     (ARRAY_WIDTH),
        .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
        .PSUM_WIDTH      (PSUM_WIDTH),
        .SCALE_WIDTH     (SCALE_WIDTH)
    ) quant_chain_inst (
        .clk_i         (clk_i),
        .quant_shift_in(quant_shift_in),
        .quant_shift_en(quant_shift_en),
        .quant_cfg_out (quant_cfg)
    );

    localparam int LUT_ENTRIES_PER_WORD = PSUM_WIDTH / ACTIVATION_WIDTH;
    localparam int LUT_LANE_SHIFT       = (LUT_ENTRIES_PER_WORD > 1) ? $clog2(LUT_ENTRIES_PER_WORD) : 0;
    localparam int LUT_WORD_ADDR_W      = ACTIVATION_WIDTH - LUT_LANE_SHIFT;

    logic psum_lut_en_q;

    always_ff @(posedge clk_i) begin
        psum_lut_en_q <= psum_lut_en;
    end

    genvar lane;
    generate
        for (lane = 0; lane < ARRAY_WIDTH; lane++) begin : gen_requant_lanes
            wire signed [SCALE_WIDTH-1:0]      lane_scale_m0   = quant_cfg[lane][SCALE_WIDTH-1 : 0];
            wire        [SHIFT_WIDTH-1:0]      lane_shift_n    = quant_cfg[lane][SCALE_WIDTH+SHIFT_WIDTH-1 : SCALE_WIDTH];
            wire signed [ACTIVATION_WIDTH-1:0] lane_zero_point = quant_cfg[lane][QUANT_CFG_WIDTH-1 : SCALE_WIDTH+SHIFT_WIDTH];

            npu_requantizer_lane #(
                .PSUM_WIDTH      (PSUM_WIDTH),
                .SCALE_WIDTH     (SCALE_WIDTH),
                .ACTIVATION_WIDTH(ACTIVATION_WIDTH)
            ) lane_inst (
                .clk_i     (clk_i),
                .psum_in   (psum_A_sram_rdata[lane]),
                .scale_m0  (lane_scale_m0),
                .shift_n   (lane_shift_n),
                .zero_point(lane_zero_point),
                .act_out   (quant_direct_act[lane])
            );

            if (PSUM_ADDR_WIDTH > LUT_WORD_ADDR_W) begin : gen_lut_top_addr
                localparam int LUT_ADDR_PAD_W = PSUM_ADDR_WIDTH - LUT_WORD_ADDR_W;
                assign lut_bank_B_addr[lane] = {
                    {LUT_ADDR_PAD_W{1'b1}},
                    quant_direct_act[lane][ACTIVATION_WIDTH-1 : LUT_LANE_SHIFT]
                };
            end else begin : gen_lut_exact_addr
                assign lut_bank_B_addr[lane] = quant_direct_act[lane][ACTIVATION_WIDTH-1 : LUT_LANE_SHIFT];
            end

            wire signed [ACTIVATION_WIDTH-1:0] lut_byte_rdata;

            if (LUT_ENTRIES_PER_WORD > 1) begin : gen_packed_lut_mux
                reg [LUT_LANE_SHIFT-1:0] lut_lane_sel_q;

                always_ff @(posedge clk_i) begin
                    if (psum_lut_en) begin
                        lut_lane_sel_q <= quant_direct_act[lane][LUT_LANE_SHIFT-1:0];
                    end
                end

                assign lut_byte_rdata = $signed(
                    psum_B_sram_rdata[lane][lut_lane_sel_q * ACTIVATION_WIDTH +: ACTIVATION_WIDTH]
                );
            end else begin : gen_unpacked_lut_mux
                assign lut_byte_rdata = psum_B_sram_rdata[lane][ACTIVATION_WIDTH-1:0];
            end

            assign requant_out_act[lane] = psum_lut_en_q ? lut_byte_rdata
                                                         : quant_direct_act[lane];
        end
    endgenerate

    // =========================================================================
    // Dual-Trunk Fabric Readback & Requantized Drain Multiplexer
    //   2'b00: Normal SRAMs    (rdata_A = Bank_A[sel_A_q], rdata_B = Bank_B[sel_B_q])
    //   2'b01: Dual-Read A     (rdata_A = Bank_A[sel_A_q], rdata_B = Bank_A[sel_B_q])
    //   2'b10: Dual-Read B     (rdata_A = Bank_B[sel_A_q], rdata_B = Bank_B[sel_B_q])
    //   2'b11: Requant Drain   (rdata_A = out_act[7:4],    rdata_B = out_act[3:0])
    //
    // sel_a_q, sel_b_q, and psum_rdata_mode_q align the readback muxes to the
    // 1-cycle synchronous SRAM read latency for zero-bubble streaming.
    // =========================================================================
    localparam int TOTAL_ACT_BITS = ARRAY_WIDTH * ACTIVATION_WIDTH;
    localparam int HALF_ACT_BITS  = TOTAL_ACT_BITS / 2;

    wire [TOTAL_ACT_BITS-1:0] flat_out_act = requant_out_act;

    logic [BANK_SEL_WIDTH-1:0] sel_a_q;
    logic [BANK_SEL_WIDTH-1:0] sel_b_q;
    logic [1:0]                psum_rdata_mode_q;

    wire sel_a_load = !psum_systolic_en && (
        ((psum_rdata_mode == 2'b00 || psum_rdata_mode == 2'b01) && psum_A_re) ||
        ((psum_rdata_mode == 2'b10) && psum_B_re)
    );
    wire sel_b_load = !psum_systolic_en && (
        ((psum_rdata_mode == 2'b00 || psum_rdata_mode == 2'b10) && psum_B_re) ||
        ((psum_rdata_mode == 2'b01) && psum_A_re)
    );

    always_ff @(posedge clk_i) begin
        if (sel_a_load) sel_a_q <= sel_a;
        if (sel_b_load) sel_b_q <= sel_b;
        psum_rdata_mode_q <= psum_rdata_mode;
    end

    always_comb begin : blk_rdata_mux
        case (psum_rdata_mode_q)
            2'b00: begin
                psum_A_rdata = psum_A_sram_rdata[sel_a_q];
                psum_B_rdata = psum_B_sram_rdata[sel_b_q];
            end
            2'b01: begin
                psum_A_rdata = psum_A_sram_rdata[sel_a_q];
                psum_B_rdata = psum_A_sram_rdata[sel_b_q];
            end
            2'b10: begin
                psum_A_rdata = psum_B_sram_rdata[sel_a_q];
                psum_B_rdata = psum_B_sram_rdata[sel_b_q];
            end
            default: begin
                psum_A_rdata = $signed(PSUM_WIDTH'(flat_out_act[TOTAL_ACT_BITS-1 : HALF_ACT_BITS]));
                psum_B_rdata = $signed(PSUM_WIDTH'(flat_out_act[HALF_ACT_BITS-1 : 0]));
            end
        endcase
    end

endmodule

