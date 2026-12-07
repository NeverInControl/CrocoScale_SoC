// =============================================================================
// File: SOFT_LOGIC/transformer/npu_xfmr_axi_writer.sv
// Module: npu_xfmr_axi_writer
// Project: CrocoScale SoC — Ultra-Lean Transformer Drain & AXI4 Burst Writer
//
// Description:
//   Multiplier-free, zero-memory-array AXI4 Burst Writer for un-skewed
//   requantized/LUT outputs from PSUM Bank A -> Requantizer -> Optional Bank B
//   LUT -> Inline Causal Mask:
//   - Registered m_axi_wdata (out_word_reg) cleanly isolating the NPU
//     requantizer/LUT path from FABulous AXI_M_BEL routing.
//   - Contiguous 2-beat (8-byte) per-block AXI4 bursts when compact_m1_i=1.
//   - Zero-overhead pointer continuation across autonomous N-tiles.
// =============================================================================

`timescale 1ns / 1ps

module npu_xfmr_axi_writer #(
    parameter int ARRAY_WIDTH      = 8,
    parameter int ACTIVATION_WIDTH = 8,
    parameter int AXI_ADDR_WIDTH   = 32,
    parameter int AXI_DATA_WIDTH   = 32
) (
    input  wire                                         clk_i,
    input  wire                                         rst_n,

    // Control & Drain Sub-Block Triggers
    input  wire                                         start_i,
    input  wire                                         next_tn_pulse_i,
    input  wire                                         start_drain_i,
    input  wire  [2:0]                                  state_i,
    input  wire                                         lut_en_i,
    input  wire                                         causal_mask_en_i,
    input  wire                                         force_full_n_blks_i,
    input  wire                                         compact_m1_i,
    input  wire  [2:0]                                  n_blks_m1_i,
    input  wire  [2:0]                                  drain_blk_i,
    input  wire                                         drain_wb_req_i,

    // Geometry & Output Base Address
    input  wire  [15:0]                                 cfg_n_i,
    input  wire  [7:0]                                  tile_m_i,
    input  wire  [7:0]                                  tile_n_i,
    input  wire  [5:0]                                  valid_m_i,
    input  wire  [31:0]                                 m_stride_bytes_i,
    input  wire  [31:0]                                 out_base_i,

    // Autonomous Tile-N Geometry Feedback to CSR & FSM
    output wire                                         is_last_tn_o,
    output wire  [2:0]                                  auto_n_blks_m1_o,

    // Direct PSUM Bank A Read Address & Sub-Block Completion Pulse
    output wire  [7:0]                                  drain_psum_addr_o,
    output logic                                        blk_wb_done_o,

    // NPU Requantized/LUT Output Stream
    input  wire  [ARRAY_WIDTH-1:0][ACTIVATION_WIDTH-1:0] out_act_i,

    // AXI4 Write Master Interface
    output logic [AXI_ADDR_WIDTH-1:0]                   m_axi_awaddr,
    output logic [7:0]                                  m_axi_awlen,
    output logic                                        m_axi_awvalid,
    input  wire                                         m_axi_awready,

    output logic [AXI_DATA_WIDTH-1:0]                   m_axi_wdata,
    output logic [(AXI_DATA_WIDTH/8)-1:0]               m_axi_wstrb,
    output logic                                        m_axi_wlast,
    output logic                                        m_axi_wvalid,
    input  wire                                         m_axi_wready,

    input  wire  [1:0]                                  m_axi_bresp,
    input  wire                                         m_axi_bvalid,
    output logic                                        m_axi_bready
);

    localparam logic [2:0] WB_IDLE      = 3'd0;
    localparam logic [2:0] WB_INIT_ADDR = 3'd1;
    localparam logic [2:0] WB_WAIT_TRIG = 3'd2;
    localparam logic [2:0] WB_STREAM    = 3'd3;
    localparam logic [2:0] WB_WAIT_B    = 3'd4;
    localparam logic [2:0] WB_BLK_DONE  = 3'd5;

    wire unused_ok = &{1'b0, state_i, m_axi_bresp};

    logic [2:0] wb_state;

    // Valid output column & strip count within the current 64-col N-tile
    wire [15:0] col_tile_base    = {2'd0, tile_n_i, 6'd0};
    wire [15:0] rem_n            = (cfg_n_i > col_tile_base) ? (cfg_n_i - col_tile_base) : 16'd0;
    wire [5:0]  rem_n_m1         = rem_n[5:0] - 6'd1;
    wire [6:0]  tile_col_cap     = ({1'b0, n_blks_m1_i} + 4'd1) << 3;
    wire [6:0]  valid_n_cols     = (rem_n >= {9'd0, tile_col_cap}) ? tile_col_cap : rem_n[6:0];
    wire [4:0]  valid_out_strips = (valid_n_cols + 7'd3) >> 2;
    wire        eff_compact_m1   = compact_m1_i && (valid_m_i == 6'd1);

    assign is_last_tn_o     = (rem_n <= 16'd64);
    assign auto_n_blks_m1_o = (force_full_n_blks_i || (rem_n >= 16'd64) || (rem_n == 16'd0))
                              ? 3'd7 : rem_n_m1[5:3];

    logic [31:0] wb_strip_addr;
    logic [7:0]  tn_cnt;
    logic        strip_half;
    logic [5:0]  rd_row;
    logic [4:0]  arr_row;
    logic [5:0]  tx_cnt;
    logic        aw_pending;

    logic        req_inflight;
    logic [2:0]  pipe_cnt;
    logic        word_valid;
    logic [31:0] out_word_reg;

    wire [4:0] lo_strip_idx    = {1'b0, drain_blk_i, 1'b0};
    wire [4:0] hi_strip_idx    = {1'b0, drain_blk_i, 1'b1};
    wire       lo_strip_valid  = (valid_m_i > 6'd0) && (lo_strip_idx < valid_out_strips);
    wire       has_upper_strip = (valid_m_i > 6'd0) && (hi_strip_idx < valid_out_strips);
    wire [5:0] burst_beats     = eff_compact_m1 ? (has_upper_strip ? 6'd2 : 6'd1) : valid_m_i;

    wire       arr_vld         = (wb_state == WB_STREAM) && req_inflight && (pipe_cnt == 3'd0);
    wire       can_issue_rd    = !req_inflight && (!word_valid || m_axi_wready);
    wire       issue_psum_rd   = (wb_state == WB_STREAM) && (rd_row < burst_beats) && can_issue_rd;

    assign drain_psum_addr_o = {drain_blk_i, eff_compact_m1 ? 5'd0 : rd_row[4:0]};

    wire        eff_strip_half = eff_compact_m1 ? arr_row[0] : strip_half;
    wire [7:0]  mask_fill      = lut_en_i ? 8'h00 : 8'h80;
    wire [15:0] row_glob       = {3'd0, tile_m_i, eff_compact_m1 ? 5'd0 : arr_row};
    wire [6:0]  cur_col0       = {1'b0, drain_blk_i, eff_strip_half, 2'b00};

    logic [3:0][7:0] lane_bytes;
    always_comb begin
        for (int j = 0; j < 4; j++) begin
            logic [2:0]  ch_idx;
            logic        col_ok;
            logic [15:0] col_glob;
            logic [7:0]  raw_b;

            ch_idx        = {eff_strip_half, 2'(j)};
            col_ok        = (cur_col0 + 7'(j)) < valid_n_cols;
            col_glob      = {2'd0, tile_n_i, drain_blk_i, ch_idx};
            raw_b         = (causal_mask_en_i && (col_glob > row_glob)) ? mask_fill : out_act_i[ch_idx];
            lane_bytes[j] = col_ok ? raw_b : 8'd0;
        end
    end

    wire [31:0] arrived_word = {lane_bytes[3], lane_bytes[2], lane_bytes[1], lane_bytes[0]};

    assign m_axi_awaddr  = wb_strip_addr;
    assign m_axi_awlen   = {2'd0, burst_beats - 6'd1};
    assign m_axi_awvalid = aw_pending;

    assign m_axi_wvalid  = (wb_state == WB_STREAM) && word_valid;
    assign m_axi_wdata   = out_word_reg;
    assign m_axi_wstrb   = 4'b1111;
    assign m_axi_wlast   = ((tx_cnt + 6'd1) == burst_beats);

    wire w_beat_fire     = m_axi_wvalid && m_axi_wready;

    assign m_axi_bready  = (wb_state == WB_WAIT_B) && !aw_pending;
    assign blk_wb_done_o = (wb_state == WB_BLK_DONE);

    always_ff @(posedge clk_i) begin
        if (!rst_n) begin
            wb_state      <= WB_IDLE;
            wb_strip_addr <= 32'd0;
            tn_cnt        <= 8'd0;
            strip_half    <= 1'b0;
            rd_row        <= 6'd0;
            arr_row       <= 5'd0;
            tx_cnt        <= 6'd0;
            aw_pending    <= 1'b0;
            req_inflight  <= 1'b0;
            pipe_cnt      <= 3'd0;
            word_valid    <= 1'b0;
            out_word_reg  <= 32'd0;
        end else begin
            if (m_axi_awvalid && m_axi_awready) begin
                aw_pending <= 1'b0;
            end

            if (wb_state != WB_STREAM) begin
                req_inflight <= 1'b0;
                pipe_cnt     <= 3'd0;
                word_valid   <= 1'b0;
            end else begin
                if (issue_psum_rd) begin
                    req_inflight <= 1'b1;
                    pipe_cnt     <= lut_en_i ? 3'd5 : 3'd4;
                end else if (req_inflight) begin
                    if (pipe_cnt == 3'd0) begin
                        req_inflight <= 1'b0;
                        arr_row      <= arr_row + 5'd1;
                    end else begin
                        pipe_cnt <= pipe_cnt - 3'd1;
                    end
                end

                if (arr_vld) begin
                    out_word_reg <= arrived_word;
                    word_valid   <= 1'b1;
                end else if (word_valid && m_axi_wready) begin
                    word_valid   <= 1'b0;
                end
            end

            if (start_i || start_drain_i) begin
                wb_strip_addr <= out_base_i + (eff_compact_m1 ? 32'd0 : {17'd0, tile_m_i, 7'd0});
                tn_cnt        <= tile_n_i;
                aw_pending    <= 1'b0;
                wb_state      <= (tile_n_i != 8'd0) ? WB_INIT_ADDR : WB_WAIT_TRIG;
            end else begin
                case (wb_state)
                    WB_INIT_ADDR: begin
                        wb_strip_addr <= wb_strip_addr + {m_stride_bytes_i[27:0], 4'd0};
                        if (tn_cnt == 8'd1) begin
                            tn_cnt   <= 8'd0;
                            wb_state <= WB_WAIT_TRIG;
                        end else begin
                            tn_cnt   <= tn_cnt - 8'd1;
                        end
                    end

                    WB_IDLE, WB_WAIT_TRIG: begin
                        if (drain_wb_req_i) begin
                            if (lo_strip_valid) begin
                                strip_half <= 1'b0;
                                rd_row     <= 6'd0;
                                arr_row    <= 5'd0;
                                tx_cnt     <= 6'd0;
                                aw_pending <= 1'b1;
                                wb_state   <= WB_STREAM;
                            end else begin
                                wb_state   <= WB_BLK_DONE;
                            end
                        end
                    end

                    WB_STREAM: begin
                        if (issue_psum_rd) begin
                            rd_row <= rd_row + 6'd1;
                        end
                        if (w_beat_fire) begin
                            if (m_axi_wlast) begin
                                wb_state <= WB_WAIT_B;
                            end else begin
                                tx_cnt <= tx_cnt + 6'd1;
                            end
                        end
                    end

                    WB_WAIT_B: begin
                        if (m_axi_bvalid && m_axi_bready) begin
                            if (eff_compact_m1) begin
                                wb_strip_addr <= wb_strip_addr + (has_upper_strip ? 32'd8 : 32'd4);
                                wb_state      <= WB_BLK_DONE;
                            end else begin
                                wb_strip_addr <= wb_strip_addr + m_stride_bytes_i;
                                if (!strip_half && has_upper_strip) begin
                                    strip_half <= 1'b1;
                                    rd_row     <= 6'd0;
                                    arr_row    <= 5'd0;
                                    tx_cnt     <= 6'd0;
                                    aw_pending <= 1'b1;
                                    wb_state   <= WB_STREAM;
                                end else begin
                                    wb_state   <= WB_BLK_DONE;
                                end
                            end
                        end
                    end

                    WB_BLK_DONE: begin
                        wb_state <= ((drain_blk_i == n_blks_m1_i) && !next_tn_pulse_i)
                                    ? WB_IDLE : WB_WAIT_TRIG;
                    end

                    default: wb_state <= WB_IDLE;
                endcase
            end
        end
    end

endmodule
