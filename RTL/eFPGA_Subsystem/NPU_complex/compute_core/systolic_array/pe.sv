`timescale 1ns / 1ps

module pe #(
    parameter int ACTIVATION_WIDTH = 8,
    parameter int WEIGHT_WIDTH     = 8,
    parameter int PSUM_WIDTH       = 32
)(
    input  wire                                clk_i,
    input  wire                                clk_compute,
    input  wire                                rst_n,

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

    localparam int NIBBLE_WIDTH  = ACTIVATION_WIDTH / 2;
    localparam int PROD_8B_WIDTH = ACTIVATION_WIDTH + WEIGHT_WIDTH + 2;
    localparam int PROD_4B_WIDTH = (2 * NIBBLE_WIDTH) + 3;

    reg signed [WEIGHT_WIDTH-1:0] shadow_weight;
    reg signed [WEIGHT_WIDTH-1:0] active_weight;

    always_ff @(posedge clk_i or negedge rst_n) begin
        if (!rst_n) begin
            shadow_weight <= '0;
        end else if (weight_shift_en) begin
            shadow_weight <= weight_shift_in;
        end
    end

    assign weight_shift_out = shadow_weight;

    always_ff @(posedge clk_i or negedge rst_n) begin
        if (!rst_n) begin
            active_weight <= '0;
        end else if (swap_weights) begin
            active_weight <= shadow_weight;
        end
    end

    wire act_sign_en    = ~act_unsigned;
    wire weight_sign_en = ~weight_unsigned;

    // Full 8x8 signed/unsigned product (INT8, UINT8, W4A8, and 16b/32b byte-slices; map with Yosys synth -booth)
    wire signed [ACTIVATION_WIDTH:0] act_ext_8b    = {act_sign_en    & act_in[ACTIVATION_WIDTH-1],        act_in};
    wire signed [WEIGHT_WIDTH:0]     weight_ext_8b = {weight_sign_en & active_weight[WEIGHT_WIDTH-1], active_weight};
    wire signed [PROD_8B_WIDTH-1:0]  prod_8b       = act_ext_8b * weight_ext_8b;

    // Dual 4x4 signed/unsigned dot product (W4A4: 2 packed INT4/UINT4 MACs per PE per cycle)
    wire signed [NIBBLE_WIDTH:0]     act_lo_4b     = {act_sign_en    & act_in[NIBBLE_WIDTH-1],        act_in[NIBBLE_WIDTH-1:0]};
    wire signed [NIBBLE_WIDTH:0]     weight_lo_4b  = {weight_sign_en & active_weight[NIBBLE_WIDTH-1], active_weight[NIBBLE_WIDTH-1:0]};
    wire signed [NIBBLE_WIDTH:0]     act_hi_4b     = {act_sign_en    & act_in[ACTIVATION_WIDTH-1],    act_in[ACTIVATION_WIDTH-1:NIBBLE_WIDTH]};
    wire signed [NIBBLE_WIDTH:0]     weight_hi_4b  = {weight_sign_en & active_weight[WEIGHT_WIDTH-1], active_weight[WEIGHT_WIDTH-1:NIBBLE_WIDTH]};

    wire signed [PROD_4B_WIDTH-2:0]  prod_lo_4b    = act_lo_4b * weight_lo_4b;
    wire signed [PROD_4B_WIDTH-2:0]  prod_hi_4b    = act_hi_4b * weight_hi_4b;
    wire signed [PROD_4B_WIDTH-1:0]  prod_w4a4     = {prod_hi_4b[PROD_4B_WIDTH-2], prod_hi_4b}
                                                   + {prod_lo_4b[PROD_4B_WIDTH-2], prod_lo_4b};

    wire signed [PROD_8B_WIDTH-1:0]  prod_sel      = act_int4_en
        ? {{(PROD_8B_WIDTH-PROD_4B_WIDTH){prod_w4a4[PROD_4B_WIDTH-1]}}, prod_w4a4}
        : prod_8b;

    always_ff @(posedge clk_compute or negedge rst_n) begin
        if (!rst_n) begin
            act_out  <= '0;
            psum_out <= '0;
        end else begin
            act_out  <= act_in;
            psum_out <= psum_in + {{(PSUM_WIDTH-PROD_8B_WIDTH){prod_sel[PROD_8B_WIDTH-1]}}, prod_sel};
        end
    end

endmodule