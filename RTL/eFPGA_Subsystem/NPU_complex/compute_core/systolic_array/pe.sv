`timescale 1ns / 1ps

// =============================================================================
// Parameterizable Systolic Array Processing Element (PE)
//
// Always-on arithmetic support:
//   - Full signed, unsigned, and mixed-signedness MAC (S*S, S*U, U*S, U*U)
//   - W4A8 (via soft-logic weight extension) and 16b..64b multi-pass byte slices
//
// Parameter ENABLE_INT4_MAC:
//   - 1'b1: Dual-mode shared Baugh-Wooley partial-product matrix with operand-
//           level cross-quadrant gating, unified PSUM_WIDTH-bit balanced 3:2
//           Wallace CSA reduction (including psum_in at level 0), folded
//           sign/bias correction, and a single PSUM_WIDTH-bit final CPA.
//           Supports both full-width and packed dual half-width (W4A4) MACs
//           without duplicating multiplier hardware.
//   - 1'b0: Compact behavioral (A+1)x(W+1) signed/unsigned multiplier mapped
//           with Yosys synth -booth (minimum area when W4A4 is not required).
//
// Parameter bounds:
//   - PSUM_WIDTH >= ACTIVATION_WIDTH + WEIGHT_WIDTH + 2
//   - When ENABLE_INT4_MAC == 1'b1: ACTIVATION_WIDTH >= 4 (even),
//     WEIGHT_WIDTH >= 4 (even, <= 64).
//   - When ENABLE_INT4_MAC == 1'b0: ACTIVATION_WIDTH >= 2, WEIGHT_WIDTH >= 2.
// =============================================================================
module pe #(
    parameter int ACTIVATION_WIDTH = 8,
    parameter int WEIGHT_WIDTH     = 8,
    parameter int PSUM_WIDTH       = 32,
    parameter bit ENABLE_INT4_MAC  = 1'b1
)(
    input  wire                                clk_i,
    input  wire                                clk_compute,

    // Operand Precision & Signedness Controls
    input  wire                                act_unsigned,
    input  wire                                weight_unsigned,
    input  wire                                act_int4_en,

    // Compute Data Stream
    input  wire signed [ACTIVATION_WIDTH-1:0]  act_in,
    input  wire signed [PSUM_WIDTH-1:0]        psum_in,
    output reg  signed [ACTIVATION_WIDTH-1:0]  act_out,
    output reg  signed [PSUM_WIDTH-1:0]        psum_out,

    // Weight Shadow Shift Chain & Swap
    input  wire signed [WEIGHT_WIDTH-1:0]      weight_shift_in,
    output wire signed [WEIGHT_WIDTH-1:0]      weight_shift_out,
    input  wire                                weight_shift_en,
    input  wire                                swap_weights
);

    localparam int HA          = ACTIVATION_WIDTH / 2;
    localparam int HW          = WEIGHT_WIDTH / 2;
    localparam int Q_W         = HA + HW;
    localparam int PP_W        = ACTIVATION_WIDTH + WEIGHT_WIDTH;
    localparam int FULL_W      = PP_W + 1;
    localparam int STRIP_LVLS  = 8; // Reduces up to HW = 32 (WEIGHT_WIDTH <= 64) down to 2 rows

    localparam bit INVALID_PSUM_W = (PSUM_WIDTH < (PP_W + 2));
    localparam bit INVALID_INT4_W = ENABLE_INT4_MAC && (
        (ACTIVATION_WIDTH < 4) || ((ACTIVATION_WIDTH % 2) != 0) ||
        (WEIGHT_WIDTH     < 4) || ((WEIGHT_WIDTH     % 2) != 0) ||
        (WEIGHT_WIDTH     > 64)
    );
    localparam bit INVALID_BASE_W = (!ENABLE_INT4_MAC) && (
        (ACTIVATION_WIDTH < 2) || (WEIGHT_WIDTH < 2)
    );
    localparam bit INVALID_PARAMS = INVALID_PSUM_W || INVALID_INT4_W || INVALID_BASE_W;

    generate
        if (INVALID_PARAMS) begin : gen_invalid_params
            pe_invalid_parameter_configuration u_invalid_param_cfg();
        end
    endgenerate

    // Balanced 3:2 Wallace tree depth calculation helper
    function automatic int csa_next_n(input int cur);
        begin
            csa_next_n = (cur <= 2) ? cur : (2 * (cur / 3) + (cur % 3));
        end
    endfunction

    function automatic int csa_lvl_n(input int n_init, input int lvl);
        int i;
        int v;
        begin
            v = n_init;
            for (i = 0; i < lvl; i = i + 1) begin
                v = csa_next_n(v);
            end
            csa_lvl_n = v;
        end
    endfunction

    // =========================================================================
    // Weight Double-Buffering (Shadow Shift Chain -> Active Compute Register)
    // =========================================================================
    reg signed [WEIGHT_WIDTH-1:0] shadow_weight;
    reg signed [WEIGHT_WIDTH-1:0] active_weight;

    always_ff @(posedge clk_i) begin
        if (weight_shift_en) begin
            shadow_weight <= weight_shift_in;
        end
    end

    assign weight_shift_out = shadow_weight;

    always_ff @(posedge clk_i) begin
        if (swap_weights) begin
            active_weight <= shadow_weight;
        end
    end

    // =========================================================================
    // Multiply-Accumulate Datapath
    // =========================================================================
    wire s_a = ~act_unsigned;
    wire s_w = ~weight_unsigned;

    wire signed [PSUM_WIDTH-1:0] mac_next;

    generate
        if (ENABLE_INT4_MAC) begin : gen_bw_shared
            localparam logic [PSUM_WIDTH-1:0] PSUM_ONE  = {{(PSUM_WIDTH-1){1'b0}}, 1'b1};
            localparam int                    PROD_N    = (HA == HW) ? 7 : 8;
            localparam int                    PROD_LVLS = 4; // Both 7->5->4->3->2 and 8->6->4->3->2 reduce in 4 CSA levels

            wire [ACTIVATION_WIDTH-1:0] a = act_in;
            wire [WEIGHT_WIDTH-1:0]     w = active_weight;

            wire m8     = ~act_int4_en;
            wire s_a_lo = act_int4_en & s_a;
            wire s_w_lo = act_int4_en & s_w;
            wire s_a_m8 = m8 & s_a;
            wire s_w_m8 = m8 & s_w;
            wire any_s  = s_a | s_w;

            // Operand-level gating zeroes cross quadrants Q_HL and Q_LH in half-width mode
            wire [HA-1:0] a_lo_m8 = a[HA-1:0] & {HA{m8}};
            wire [HW-1:0] w_lo_m8 = w[HW-1:0] & {HW{m8}};

            wire [Q_W-1:0]  q_stg  [0:1][0:STRIP_LVLS][0:HW-1];
            wire [PP_W-1:0] lo_stg [0:STRIP_LVLS][0:HW-1];

            genvar r, c, k, g, s;
            for (r = 0; r < HW; r = r + 1) begin : gen_pp_row
                wire [HA-1:0] q_ll_r;
                wire [HA-1:0] q_hh_r;
                wire [HA-1:0] q_hl_r;
                wire [HA-1:0] q_lh_r;

                for (c = 0; c < HA; c = c + 1) begin : gen_pp_col
                    wire ll_raw = a[c] & w[r];
                    if (c == HA-1 && r == HW-1) assign q_ll_r[c] = ll_raw ^ (s_a_lo ^ s_w_lo);
                    else if (c == HA-1)         assign q_ll_r[c] = ll_raw ^ s_a_lo;
                    else if (r == HW-1)         assign q_ll_r[c] = ll_raw ^ s_w_lo;
                    else                        assign q_ll_r[c] = ll_raw;

                    wire hh_raw = a[c+HA] & w[r+HW];
                    if (c == HA-1 && r == HW-1) assign q_hh_r[c] = hh_raw ^ (s_a ^ s_w);
                    else if (c == HA-1)         assign q_hh_r[c] = hh_raw ^ s_a;
                    else if (r == HW-1)         assign q_hh_r[c] = hh_raw ^ s_w;
                    else                        assign q_hh_r[c] = hh_raw;

                    wire hl_raw = a[c+HA] & w_lo_m8[r];
                    if (c == HA-1)              assign q_hl_r[c] = hl_raw ^ s_a_m8;
                    else                        assign q_hl_r[c] = hl_raw;

                    wire lh_raw = a_lo_m8[c] & w[r+HW];
                    if (r == HW-1)              assign q_lh_r[c] = lh_raw ^ s_w_m8;
                    else                        assign q_lh_r[c] = lh_raw;
                end

                assign q_stg[0][0][r] = {{(Q_W-HA){1'b0}}, q_hh_r} << r;
                assign q_stg[1][0][r] = {{(Q_W-HA){1'b0}}, q_lh_r} << r;
                assign lo_stg[0][r]   = {{(PP_W-ACTIVATION_WIDTH){1'b0}}, q_hl_r, q_ll_r} << r;
            end

            // Parallel balanced Wallace 3:2 reduction for Q_HH (s=0) and Q_LH (s=1) strips
            for (s = 0; s < 2; s = s + 1) begin : gen_q_tree
                for (k = 0; k < STRIP_LVLS; k = k + 1) begin : gen_lvl
                    localparam int CUR_N  = csa_lvl_n(HW, k);
                    localparam int GROUPS = (CUR_N >= 3) ? (CUR_N / 3) : 0;
                    localparam int REM    = (CUR_N >= 3) ? (CUR_N % 3) : CUR_N;
                    localparam int NEXT_N = 2 * GROUPS + REM;

                    for (g = 0; g < GROUPS; g = g + 1) begin : gen_csa
                        wire [Q_W-1:0] xa = q_stg[s][k][3*g + 0];
                        wire [Q_W-1:0] xb = q_stg[s][k][3*g + 1];
                        wire [Q_W-1:0] xc = q_stg[s][k][3*g + 2];
                        assign q_stg[s][k+1][2*g + 0] = xa ^ xb ^ xc;
                        assign q_stg[s][k+1][2*g + 1] = ((xa & xb) | (xa & xc) | (xb & xc)) << 1;
                    end
                    for (g = 0; g < REM; g = g + 1) begin : gen_pass
                        assign q_stg[s][k+1][2*GROUPS + g] = q_stg[s][k][3*GROUPS + g];
                    end
                    for (g = NEXT_N; g < HW; g = g + 1) begin : gen_zero
                        assign q_stg[s][k+1][g] = {Q_W{1'b0}};
                    end
                end
            end

            // Balanced Wallace 3:2 reduction for combined low strip (Q_HL, Q_LL)
            for (k = 0; k < STRIP_LVLS; k = k + 1) begin : gen_lo_tree
                localparam int CUR_N  = csa_lvl_n(HW, k);
                localparam int GROUPS = (CUR_N >= 3) ? (CUR_N / 3) : 0;
                localparam int REM    = (CUR_N >= 3) ? (CUR_N % 3) : CUR_N;
                localparam int NEXT_N = 2 * GROUPS + REM;

                for (g = 0; g < GROUPS; g = g + 1) begin : gen_csa
                    wire [PP_W-1:0] xa = lo_stg[k][3*g + 0];
                    wire [PP_W-1:0] xb = lo_stg[k][3*g + 1];
                    wire [PP_W-1:0] xc = lo_stg[k][3*g + 2];
                    assign lo_stg[k+1][2*g + 0] = xa ^ xb ^ xc;
                    assign lo_stg[k+1][2*g + 1] = ((xa & xb) | (xa & xc) | (xb & xc)) << 1;
                end
                for (g = 0; g < REM; g = g + 1) begin : gen_pass
                    assign lo_stg[k+1][2*GROUPS + g] = lo_stg[k][3*GROUPS + g];
                end
                for (g = NEXT_N; g < HW; g = g + 1) begin : gen_zero
                    assign lo_stg[k+1][g] = {PP_W{1'b0}};
                end
            end

            wire [Q_W-1:0]  hh_s = q_stg[0][STRIP_LVLS][0];
            wire [Q_W-1:0]  hh_c = q_stg[0][STRIP_LVLS][1];
            wire [Q_W-1:0]  lh_s = q_stg[1][STRIP_LVLS][0];
            wire [Q_W-1:0]  lh_c = q_stg[1][STRIP_LVLS][1];
            wire [PP_W-1:0] lo_s = lo_stg[STRIP_LVLS][0];
            wire [PP_W-1:0] lo_c = lo_stg[STRIP_LVLS][1];

            // Unified PSUM_WIDTH-bit balanced Wallace reduction (psum_in enters at level 0)
            wire [PSUM_WIDTH-1:0] v0 = {{(PSUM_WIDTH-PP_W){1'b0}}, lo_s};
            wire [PSUM_WIDTH-1:0] v1 = {{(PSUM_WIDTH-PP_W){1'b0}}, lo_c};
            wire [PSUM_WIDTH-1:0] v2 = act_int4_en
                ? {{(PSUM_WIDTH-Q_W){1'b0}}, hh_s}
                : (({{(PSUM_WIDTH-Q_W){1'b0}}, hh_s} << Q_W) | ({{(PSUM_WIDTH-HA){1'b0}}, lh_s[HA-1:0]} << HW));
            wire [PSUM_WIDTH-1:0] v3 = act_int4_en
                ? {{(PSUM_WIDTH-Q_W){1'b0}}, hh_c}
                : (({{(PSUM_WIDTH-Q_W){1'b0}}, hh_c} << Q_W) | ({{(PSUM_WIDTH-HA){1'b0}}, lh_c[HA-1:0]} << HW));

            wire [PSUM_WIDTH-1:0] prod_stg [0:PROD_LVLS][0:PROD_N-1];

            assign prod_stg[0][0] = v0;
            assign prod_stg[0][1] = v1;
            assign prod_stg[0][2] = v2;
            assign prod_stg[0][3] = v3;

            if (HA == HW) begin : gen_fold_bias
                // Symmetric widths: fold Baugh-Wooley two's-complement bias into unused lanes of v4/v5
                wire [PSUM_WIDTH-1:0] c_half_a = {{(PSUM_WIDTH-Q_W){any_s}}, {Q_W{1'b0}}}
                                               | (s_a ? (PSUM_ONE << HA) : {PSUM_WIDTH{1'b0}});
                wire [PSUM_WIDTH-1:0] c_half_w = (s_w ? (PSUM_ONE << HW) : {PSUM_WIDTH{1'b0}});

                wire [PSUM_WIDTH-1:0] v4_full  = {{(PSUM_WIDTH-PP_W+1){any_s}}, {(PP_W-1){1'b0}}}
                                               | ({{(PSUM_WIDTH-HW){1'b0}}, lh_s[Q_W-1:HA]} << Q_W)
                                               | (s_a ? (PSUM_ONE << (ACTIVATION_WIDTH - 1)) : {PSUM_WIDTH{1'b0}});
                wire [PSUM_WIDTH-1:0] v5_full  = ({{(PSUM_WIDTH-HW){1'b0}}, lh_c[Q_W-1:HA]} << Q_W)
                                               | (s_w ? (PSUM_ONE << (WEIGHT_WIDTH - 1)) : {PSUM_WIDTH{1'b0}});

                assign prod_stg[0][4] = act_int4_en ? c_half_a : v4_full;
                assign prod_stg[0][5] = act_int4_en ? c_half_w : v5_full;
                assign prod_stg[0][6] = psum_in;
            end else begin : gen_general_bias
                wire [PSUM_WIDTH-1:0] c_full = {{(PSUM_WIDTH-PP_W+1){any_s}}, {(PP_W-1){1'b0}}}
                                             | (s_a ? (PSUM_ONE << (ACTIVATION_WIDTH - 1)) : {PSUM_WIDTH{1'b0}})
                                             | (s_w ? (PSUM_ONE << (WEIGHT_WIDTH - 1))     : {PSUM_WIDTH{1'b0}});
                wire [PSUM_WIDTH-1:0] c_half = {{(PSUM_WIDTH-Q_W){any_s}}, {Q_W{1'b0}}}
                                             | (s_a ? (PSUM_ONE << HA)                     : {PSUM_WIDTH{1'b0}})
                                             | (s_w ? (PSUM_ONE << HW)                     : {PSUM_WIDTH{1'b0}});

                assign prod_stg[0][4] = {{(PSUM_WIDTH-HW){1'b0}}, lh_s[Q_W-1:HA]} << Q_W;
                assign prod_stg[0][5] = {{(PSUM_WIDTH-HW){1'b0}}, lh_c[Q_W-1:HA]} << Q_W;
                assign prod_stg[0][6] = act_int4_en ? c_half : c_full;
                assign prod_stg[0][7] = psum_in;
            end

            for (k = 0; k < PROD_LVLS; k = k + 1) begin : gen_prod_tree
                localparam int CUR_N  = csa_lvl_n(PROD_N, k);
                localparam int GROUPS = (CUR_N >= 3) ? (CUR_N / 3) : 0;
                localparam int REM    = (CUR_N >= 3) ? (CUR_N % 3) : CUR_N;
                localparam int NEXT_N = 2 * GROUPS + REM;

                for (g = 0; g < GROUPS; g = g + 1) begin : gen_csa
                    wire [PSUM_WIDTH-1:0] xa = prod_stg[k][3*g + 0];
                    wire [PSUM_WIDTH-1:0] xb = prod_stg[k][3*g + 1];
                    wire [PSUM_WIDTH-1:0] xc = prod_stg[k][3*g + 2];
                    assign prod_stg[k+1][2*g + 0] = xa ^ xb ^ xc;
                    assign prod_stg[k+1][2*g + 1] = ((xa & xb) | (xa & xc) | (xb & xc)) << 1;
                end
                for (g = 0; g < REM; g = g + 1) begin : gen_pass
                    assign prod_stg[k+1][2*GROUPS + g] = prod_stg[k][3*GROUPS + g];
                end
                for (g = NEXT_N; g < PROD_N; g = g + 1) begin : gen_zero
                    assign prod_stg[k+1][g] = {PSUM_WIDTH{1'b0}};
                end
            end

            assign mac_next = prod_stg[PROD_LVLS][0] + prod_stg[PROD_LVLS][1];
        end else begin : gen_no_int4
            // Compact (A+1)x(W+1) signed/unsigned multiplier (map with Yosys synth -booth)
            wire signed [ACTIVATION_WIDTH:0] act_ext    = {s_a & act_in[ACTIVATION_WIDTH-1],        act_in};
            wire signed [WEIGHT_WIDTH:0]     weight_ext = {s_w & active_weight[WEIGHT_WIDTH-1], active_weight};
            wire signed [FULL_W-1:0]         prod       = act_ext * weight_ext;
            assign mac_next = psum_in + {{(PSUM_WIDTH-FULL_W){prod[FULL_W-1]}}, prod};
        end
    endgenerate

    always_ff @(posedge clk_compute) begin
        act_out  <= act_in;
        psum_out <= mac_next;
    end

endmodule
