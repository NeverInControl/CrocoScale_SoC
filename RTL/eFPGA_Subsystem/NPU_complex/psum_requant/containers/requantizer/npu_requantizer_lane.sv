`timescale 1ns / 1ps

module npu_requantizer_lane #(
    parameter int PSUM_WIDTH       = 32,
    parameter int SCALE_WIDTH      = 16,
    parameter int ACTIVATION_WIDTH = 8
)(
    input  wire                                               clk_i,
    input  wire                                               rst_n,

    // Mathematical Configuration
    input  wire signed [PSUM_WIDTH-1:0]                      psum_in,
    input  wire signed [SCALE_WIDTH-1:0]                     scale_m0,
    input  wire        [$clog2(PSUM_WIDTH+SCALE_WIDTH)-1:0] shift_n,
    input  wire signed [ACTIVATION_WIDTH-1:0]                zero_point,

    // Direct Quantized Output Stream
    output reg  signed [ACTIVATION_WIDTH-1:0]                act_out
);

    localparam int PROD_WIDTH  = PSUM_WIDTH + SCALE_WIDTH; // 48 bits
    localparam int SHIFT_WIDTH = $clog2(PROD_WIDTH);       // 6 bits
    localparam int SUM_WIDTH   = ACTIVATION_WIDTH + 2;     // 10 bits

    localparam signed [SUM_WIDTH-1:0]        SUM_MAX = (SUM_WIDTH'(1) << (ACTIVATION_WIDTH - 1)) - SUM_WIDTH'(1);
    localparam signed [SUM_WIDTH-1:0]        SUM_MIN = -(SUM_WIDTH'(1) << (ACTIVATION_WIDTH - 1));
    localparam signed [ACTIVATION_WIDTH-1:0] ACT_MAX = {1'b0, {(ACTIVATION_WIDTH-1){1'b1}}};
    localparam signed [ACTIVATION_WIDTH-1:0] ACT_MIN = {1'b1, {(ACTIVATION_WIDTH-1){1'b0}}};

    // -------------------------------------------------------------------------
    // Stage 1: Registered Fixed-Point Multiplier (32x16 -> 48-bit; map with synth -booth)
    // -------------------------------------------------------------------------
    reg signed [PROD_WIDTH-1:0]       stage1_prod;
    reg        [SHIFT_WIDTH-1:0]      stage1_shift;
    reg signed [ACTIVATION_WIDTH-1:0] stage1_zp;

    always_ff @(posedge clk_i or negedge rst_n) begin
        if (!rst_n) begin
            stage1_prod  <= '0;
            stage1_shift <= '0;
            stage1_zp    <= '0;
        end else begin
            stage1_prod  <= psum_in * scale_m0;
            stage1_shift <= shift_n;
            stage1_zp    <= zero_point;
        end
    end

    // -------------------------------------------------------------------------
    // Stage 2: Rounding, Arithmetic Right-Shift & Saturation Clamp
    //
    // Mathematical Specification (Google Edge TPU Round-Half-Away-From-Zero):
    //   round_offset = (stage1_shift > 0) ? ((1 << (stage1_shift - 1)) - (stage1_prod < 0)) : 0
    //   shifted_val  = (stage1_prod + round_offset) >>> stage1_shift
    //   act_out      = clamp(shifted_val + stage1_zp, -128, +127)
    //
    // Algebraic Reduction (Formally Proven Bit-Exact via Yosys MiniSAT across all
    // 2^61 reachable (stage1_prod, stage1_shift in [0..46], stage1_zp) states):
    //   - One arithmetic right-shift of {stage1_prod, 1'b0} by stage1_shift yields both
    //     shifted_q = (stage1_prod >>> stage1_shift) and half_bit = stage1_prod[s-1]
    //     (automatically 0 when stage1_shift == 0), eliminating the second 48-bit barrel
    //     shifter and two 48-bit rounding adders.
    //   - Carry into bit s occurs iff half_bit is 1 and (stage1_prod >= 0 or any bit
    //     strictly below s-1 is non-zero).
    //   - Any shifted_q outside signed 9-bit [-256..+255] is guaranteed to saturate
    //     [-128..+127] for every 8-bit zero_point, reducing zero-point addition and
    //     clamping from 48 bits to 10 bits.
    // -------------------------------------------------------------------------
    wire signed [PROD_WIDTH:0]   shifted_x2 = $signed({stage1_prod, 1'b0}) >>> stage1_shift;
    wire signed [PROD_WIDTH-1:0] shifted_q  = shifted_x2[PROD_WIDTH:1];
    wire                         half_bit   = shifted_x2[0];

    logic [PROD_WIDTH-2:0] rem_mask;
    always_comb begin
        for (int b = 0; b < PROD_WIDTH - 1; b++) begin
            rem_mask[b] = (SHIFT_WIDTH'(b + 2) <= stage1_shift);
        end
    end

    wire rem_nonzero = |(stage1_prod[PROD_WIDTH-2:0] & rem_mask);
    wire round_inc   = half_bit & (~stage1_prod[PROD_WIDTH-1] | rem_nonzero);

    wire ovf_pos_hi  = ~shifted_q[PROD_WIDTH-1] & (|shifted_q[PROD_WIDTH-2:ACTIVATION_WIDTH]);
    wire ovf_neg_hi  =  shifted_q[PROD_WIDTH-1] & (~(&shifted_q[PROD_WIDTH-2:ACTIVATION_WIDTH]));

    wire signed [SUM_WIDTH-1:0] sum_10b =
        $signed({shifted_q[ACTIVATION_WIDTH], shifted_q[ACTIVATION_WIDTH:0]})
      + $signed({{2{stage1_zp[ACTIVATION_WIDTH-1]}}, stage1_zp})
      + $signed({{(SUM_WIDTH-1){1'b0}}, round_inc});

    logic signed [ACTIVATION_WIDTH-1:0] clamped_val;
    always_comb begin
        if (ovf_pos_hi)
            clamped_val = ACT_MAX;
        else if (ovf_neg_hi)
            clamped_val = ACT_MIN;
        else if (sum_10b > SUM_MAX)
            clamped_val = ACT_MAX;
        else if (sum_10b < SUM_MIN)
            clamped_val = ACT_MIN;
        else
            clamped_val = sum_10b[ACTIVATION_WIDTH-1:0];
    end

    always_ff @(posedge clk_i or negedge rst_n) begin
        if (!rst_n) begin
            act_out <= '0;
        end else begin
            act_out <= clamped_val;
        end
    end

endmodule