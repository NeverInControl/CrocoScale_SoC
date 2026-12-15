`timescale 1ns / 1ps

module systolic_array #(
    parameter int ARRAY_HEIGHT     = 8,
    parameter int ARRAY_WIDTH      = 8,
    parameter int ACTIVATION_WIDTH = 8,
    parameter int WEIGHT_WIDTH     = 8,
    parameter int PSUM_WIDTH       = 32,
    parameter bit ENABLE_INT4_MAC  = 1'b1
)(
    input  wire                                                          clk_i,
    input  wire                                                          array_en,
    input  wire                                                          swap_step_en,
    output wire                                                          clk_compute_o,
    input  wire                                                          act_unsigned,
    input  wire                                                          weight_unsigned,
    input  wire                                                          act_int4_en,
    
    // Compute Data Stream
    input  wire signed [ARRAY_HEIGHT-1:0][ACTIVATION_WIDTH-1:0]          act_in,
    input  wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]                 psum_in,
    output wire signed [ARRAY_WIDTH-1:0][PSUM_WIDTH-1:0]                 psum_out,
    
    // Per-Row Horizontal Weight Shift Chain
    input  wire signed [ARRAY_HEIGHT-1:0][WEIGHT_WIDTH-1:0]              weight_shift_in,
    input  wire        [ARRAY_HEIGHT-1:0]                                weight_shift_en,
    input  wire                                                          swap_weights
);

    wire clk_compute;

    cg_cell cg_compute_inst (
        .clk_i    (clk_i),
        .enable_i (array_en),
        .clk_o    (clk_compute)
    );

    assign clk_compute_o = clk_compute;

    wire signed [ACTIVATION_WIDTH-1:0] act_wire   [ARRAY_HEIGHT][ARRAY_WIDTH+1];
    wire signed [PSUM_WIDTH-1:0]       psum_wire  [ARRAY_HEIGHT+1][ARRAY_WIDTH];
    wire signed [WEIGHT_WIDTH-1:0]     w_chain    [ARRAY_HEIGHT][ARRAY_WIDTH+1];

    // =========================================================================
    // Systolic Weight Swap Diagonal Wavefront Pipeline
    // Skews the swap trigger along anti-diagonals (r + c) across the 2D array
    // =========================================================================
    localparam int NUM_DIAGS = ARRAY_HEIGHT + ARRAY_WIDTH - 1;
    logic [NUM_DIAGS-1:0] swap_diag;

    always_ff @(posedge clk_i) begin
        if (swap_step_en) begin
            swap_diag[0] <= swap_weights;
            for (int d = 1; d < NUM_DIAGS; d++) begin
                swap_diag[d] <= swap_diag[d-1];
            end
        end
    end

    genvar r, c;
    generate
        for (r = 0; r < ARRAY_HEIGHT; r++) begin : gen_row_io
            assign act_wire[r][0] = act_in[r];
            assign w_chain[r][0]  = weight_shift_in[r];
        end

        for (c = 0; c < ARRAY_WIDTH; c++) begin : gen_col_io
            assign psum_wire[0][c] = psum_in[c];
            assign psum_out[c]     = psum_wire[ARRAY_HEIGHT][c];
        end
    endgenerate

    generate
        for (r = 0; r < ARRAY_HEIGHT; r++) begin : gen_row
            for (c = 0; c < ARRAY_WIDTH; c++) begin : gen_col
                pe #(
                    .ACTIVATION_WIDTH(ACTIVATION_WIDTH),
                    .WEIGHT_WIDTH    (WEIGHT_WIDTH),
                    .PSUM_WIDTH      (PSUM_WIDTH),
                    .ENABLE_INT4_MAC (ENABLE_INT4_MAC)
                ) pe_inst (
                    .clk_i           (clk_i),
                    .clk_compute     (clk_compute),
                    .act_unsigned    (act_unsigned),
                    .weight_unsigned (weight_unsigned),
                    .act_int4_en     (act_int4_en),
                    .act_in          (act_wire[r][c]),
                    .psum_in         (psum_wire[r][c]),
                    .act_out         (act_wire[r][c+1]),
                    .psum_out        (psum_wire[r+1][c]),
                    .weight_shift_in (w_chain[r][c]),
                    .weight_shift_out(w_chain[r][c+1]),
                    .weight_shift_en (weight_shift_en[r]),
                    .swap_weights    (swap_diag[r + c] & swap_step_en) // Systolic per-PE swap trigger
                );
            end
        end
    endgenerate

endmodule
