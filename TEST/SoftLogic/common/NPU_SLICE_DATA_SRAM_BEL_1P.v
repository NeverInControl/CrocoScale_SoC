`timescale 1ns / 1ps

(* FABulous, BelMap,
    FORCE_ZERO_XBAR   = 0,
    STATIC_XBAR_EN    = 1,
    STATIC_XBAR_VAL   = 2,
    STATIC_XBAR_VAL_1 = 3,
    STATIC_XBAR_VAL_2 = 4,
    WRITE_LOCK        = 5,
    WEIGHT_LOCK       = 6,
    BYPASS_IN_REG     = 7,
    BYPASS_OUT_REG    = 8,
    STATIC_RE_EN      = 9,
    STATIC_RE_VAL     = 10
*)
module NPU_SLICE_DATA_SRAM_BEL_1P #(
    parameter integer NoConfigBits = 11
)(
    // =========================================================================
    // NPU / ASIC Facing Pins (External Macro Boundary - East Edge Slice, 1P)
    // =========================================================================
    (* FABulous, EXTERNAL *) output wire [9:0] NPU_ACT_ADDR,
    (* FABulous, EXTERNAL *) output wire [7:0] NPU_ACT_WDATA,
    (* FABulous, EXTERNAL *) input  wire [7:0] NPU_ACT_RDATA,
    (* FABulous, EXTERNAL *) output wire       NPU_ACT_WE,
    (* FABulous, EXTERNAL *) output wire       NPU_ACT_RE,
    (* FABulous, EXTERNAL *) output wire [7:0] NPU_WEIGHT_IN,
    (* FABulous, EXTERNAL *) output wire       NPU_WEIGHT_SHIFT_EN,
    (* FABulous, EXTERNAL *) output wire [3:0] NPU_XBAR_SEL,
    (* FABulous, EXTERNAL *) output wire       FAB_USER_CLK,

    // =========================================================================
    // Fabric Facing Pins (Switch Matrix Routing)
    // =========================================================================
    input  wire [9:0] FAB_ACT_ADDR,
    input  wire [7:0] FAB_ACT_WDATA,
    output wire [7:0] FAB_ACT_RDATA,
    input  wire       FAB_ACT_WE,
    input  wire       FAB_ACT_RE,
    input  wire [7:0] FAB_WEIGHT_IN,
    input  wire       FAB_WEIGHT_SHIFT_EN,
    input  wire [3:0] FAB_XBAR_SEL,

    // =========================================================================
    // Global User Clock (Dedicated Fabric Net)
    // =========================================================================
    (* FABulous, EXTERNAL, SHARED_PORT *) input wire UserCLK,

    // =========================================================================
    // Static Configuration Bits
    // =========================================================================
    (* FABulous, GLOBAL *) input wire [NoConfigBits-1:0] ConfigBits
);

    assign FAB_USER_CLK = UserCLK;

    // -------------------------------------------------------------------------
    // Bit 0:    FORCE_ZERO_XBAR      -> Clamps [3] to 1'b1 (0 = dynamic)
    // Bit 1:    STATIC_XBAR_EN       -> Clamps [2:0] to STATIC_XBAR_VAL (0 = dynamic)
    // Bits 4:2: STATIC_XBAR_VAL[2:0] -> Static 3-bit crossbar select value
    // Bit 5:    WRITE_LOCK           -> Clamps NPU_ACT_WE to 1'b0 (0 = dynamic)
    // Bit 6:    WEIGHT_LOCK          -> Clamps NPU_WEIGHT_SHIFT_EN to 1'b0 (0 = dynamic)
    // Bit 7:    BYPASS_IN_REG        -> Register bypass on NPU_ACT_RDATA -> FAB_ACT_RDATA (0 = reg)
    // Bit 8:    BYPASS_OUT_REG       -> Register bypass on all FAB_* -> NPU_* outputs (0 = reg)
    // Bit 9:    STATIC_RE_EN         -> Overrides FAB_ACT_RE with STATIC_RE_VAL (0 = dynamic)
    // Bit 10:   STATIC_RE_VAL        -> Static RE value when STATIC_RE_EN=1 (0 = READ_LOCK, 1 = ALWAYS_RE)
    // -------------------------------------------------------------------------
    wire       FORCE_ZERO_XBAR = ConfigBits[0];
    wire       STATIC_XBAR_EN  = ConfigBits[1];
    wire [2:0] STATIC_XBAR_VAL = ConfigBits[4:2];
    wire       WRITE_LOCK      = ConfigBits[5];
    wire       WEIGHT_LOCK     = ConfigBits[6];
    wire       BYPASS_IN_REG   = ConfigBits[7];
    wire       BYPASS_OUT_REG  = ConfigBits[8];
    wire       STATIC_RE_EN    = ConfigBits[9];
    wire       STATIC_RE_VAL   = ConfigBits[10];

    wire [3:0] active_xbar_sel;
    assign active_xbar_sel[3]   = FORCE_ZERO_XBAR ? 1'b1            : FAB_XBAR_SEL[3];
    assign active_xbar_sel[2:0] = STATIC_XBAR_EN  ? STATIC_XBAR_VAL : FAB_XBAR_SEL[2:0];

    wire active_act_we          = WRITE_LOCK   ? 1'b0          : FAB_ACT_WE;
    wire active_act_re          = STATIC_RE_EN ? STATIC_RE_VAL : FAB_ACT_RE;
    wire active_weight_shift_en = WEIGHT_LOCK  ? 1'b0          : FAB_WEIGHT_SHIFT_EN;

    reg [9:0] reg_npu_act_addr;
    reg [7:0] reg_npu_act_wdata;
    reg       reg_npu_act_we;
    reg       reg_npu_act_re;
    reg [7:0] reg_npu_weight_in;
    reg       reg_npu_weight_shift_en;
    reg [3:0] reg_npu_xbar_sel;
    reg [7:0] reg_fab_act_rdata;

    // -------------------------------------------------------------------------
    // Outbound Launch Pipeline Registers (Fabric -> NPU: +1 Clock Cycle)
    // -------------------------------------------------------------------------
    always @(posedge UserCLK) begin
        reg_npu_act_addr        <= FAB_ACT_ADDR;
        reg_npu_act_wdata       <= FAB_ACT_WDATA;
        reg_npu_act_we          <= active_act_we;
        reg_npu_act_re          <= active_act_re;
        reg_npu_weight_in       <= FAB_WEIGHT_IN;
        reg_npu_weight_shift_en <= active_weight_shift_en;
        reg_npu_xbar_sel        <= active_xbar_sel;
    end

    // -------------------------------------------------------------------------
    // Inbound Capture Pipeline Registers (NPU -> Fabric: +1 Clock Cycle)
    // -------------------------------------------------------------------------
    always @(posedge UserCLK) begin
        reg_fab_act_rdata <= NPU_ACT_RDATA;
    end

    assign NPU_ACT_ADDR        = BYPASS_OUT_REG ? FAB_ACT_ADDR           : reg_npu_act_addr;
    assign NPU_ACT_WDATA       = BYPASS_OUT_REG ? FAB_ACT_WDATA          : reg_npu_act_wdata;
    assign NPU_ACT_WE          = BYPASS_OUT_REG ? active_act_we          : reg_npu_act_we;
    assign NPU_ACT_RE          = BYPASS_OUT_REG ? active_act_re          : reg_npu_act_re;
    assign NPU_WEIGHT_IN       = BYPASS_OUT_REG ? FAB_WEIGHT_IN          : reg_npu_weight_in;
    assign NPU_WEIGHT_SHIFT_EN = BYPASS_OUT_REG ? active_weight_shift_en : reg_npu_weight_shift_en;
    assign NPU_XBAR_SEL        = BYPASS_OUT_REG ? active_xbar_sel        : reg_npu_xbar_sel;
    assign FAB_ACT_RDATA       = BYPASS_IN_REG  ? NPU_ACT_RDATA          : reg_fab_act_rdata;

endmodule
