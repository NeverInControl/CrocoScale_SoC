`timescale 1ns / 1ps

/* ===============================================================================================
 * Native Active-Low AASD Reset Synchronizer Stage (soc_aasd_sync_n)
 *
 * Asynchronous-assert, synchronous-deassert active-low reset synchronizer. Both internal stages
 * reset to 1'b0 on active-low arst_ni so every flip-flop maps directly to native active-low clear
 * standard cells (sg13cmos5l_dfrbp_1 in IHP 130nm CMOS5L) with zero boundary inverters on either
 * RESET_B or Q, while preserving hierarchy and ASYNC_REG placement constraints for STA/PnR.
 * =============================================================================================== */

(* keep_hierarchy = "yes" *)
module soc_aasd_sync_n #(
    parameter int SYNC_STAGES = 2
) (
    input  logic clk_i,
    input  logic arst_ni,
    output logic srst_no
);

    (* keep = "true", async_reg = "true", dont_touch = "true" *)
    logic                   rst_meta_n_q;

    (* keep = "true", async_reg = "true", dont_touch = "true" *)
    logic [SYNC_STAGES-2:0] rst_sync_n_q;

    always_ff @(posedge clk_i or negedge arst_ni) begin
        if (!arst_ni) begin
            rst_meta_n_q <= 1'b0;
            rst_sync_n_q <= '0;
        end else begin
            rst_meta_n_q    <= 1'b1;
            rst_sync_n_q[0] <= rst_meta_n_q;
            for (int s = 1; s < (SYNC_STAGES - 1); s = s + 1) begin
                rst_sync_n_q[s] <= rst_sync_n_q[s - 1];
            end
        end
    end

    assign srst_no = rst_sync_n_q[SYNC_STAGES - 2];

endmodule


/* ===============================================================================================
 * Two-Tier Active-Low AASD SoC Reset Controller (soc_rst_ctrl)
 *
 * Implements an OpenTitan-style two-tier root-and-leaf reset distribution tree:
 *   - Tier 1 (Global Root AASD): Synchronizes the external asynchronous power-on / pushbutton
 *     reset (por_rstn_i) once into root_rst_n, resolving metastability onto a single unambiguous
 *     clk_i rising edge.
 *   - Tier 2 (Matched-Depth Leaf AASDs): Distributes root_rst_n across every SoC reset domain
 *     through dedicated 2-stage leaf AASD synchronizers. Software-resettable domains combine
 *     root_rst_n with dedicated flip-flop-sourced active-high CPU GPIO reset requests
 *     (arst_ni = root_rst_n & ~sw_rst_*_i) upstream of each leaf synchronizer so every leaf
 *     reset tree is driven directly from a glitch-free synchronizer flip-flop Q pin, and all
 *     domains wake up on the exact same rising clock edge on cold boot.
 * =============================================================================================== */

module soc_rst_ctrl #(
    parameter int NUM_SLOTS   = 1,
    parameter int SYNC_STAGES = 2
) (
    input  logic                        clk_i,
    input  logic                        por_rstn_i,

    // Active-High Software Reset Requests (Driven directly from CPU GPIO FFs: 1 = Reset, 0 = Run)
    input  logic                        sw_rst_mem_i,
    input  logic                        sw_rst_efpga_conn_i,
    input  logic                        sw_rst_efpga_fabric_i,
    input  logic [NUM_SLOTS-1:0]        sw_rst_efpga_npu_i,
    input  logic [NUM_SLOTS-1:0][3:0]   sw_rst_efpga_slot_i,

    // Active-Low AASD Leaf Reset Outputs
    output logic                        rst_cpu_n_o,
    output logic                        rst_bus_n_o,
    output logic                        rst_mem_n_o,
    output logic                        rst_efpga_connector_n_o,
    output logic                        rst_efpga_fabric_n_o,
    output logic [NUM_SLOTS-1:0]        rst_efpga_npu_n_o,
    output logic [NUM_SLOTS-1:0][3:0]   rst_efpga_slot_n_o
);

    // -------------------------------------------------------------------------------------------
    // Tier 1: Global Root AASD Synchronizer
    // -------------------------------------------------------------------------------------------
    logic root_rst_n;

    soc_aasd_sync_n #(
        .SYNC_STAGES (SYNC_STAGES)
    ) u_root_sync (
        .clk_i   (clk_i),
        .arst_ni (por_rstn_i),
        .srst_no (root_rst_n)
    );

    // -------------------------------------------------------------------------------------------
    // Tier 2: Matched-Depth Leaf AASD Synchronizers
    // -------------------------------------------------------------------------------------------
    soc_aasd_sync_n #(
        .SYNC_STAGES (SYNC_STAGES)
    ) u_leaf_cpu (
        .clk_i   (clk_i),
        .arst_ni (root_rst_n),
        .srst_no (rst_cpu_n_o)
    );

    soc_aasd_sync_n #(
        .SYNC_STAGES (SYNC_STAGES)
    ) u_leaf_bus (
        .clk_i   (clk_i),
        .arst_ni (root_rst_n),
        .srst_no (rst_bus_n_o)
    );

    soc_aasd_sync_n #(
        .SYNC_STAGES (SYNC_STAGES)
    ) u_leaf_mem (
        .clk_i   (clk_i),
        .arst_ni (root_rst_n & ~sw_rst_mem_i),
        .srst_no (rst_mem_n_o)
    );

    soc_aasd_sync_n #(
        .SYNC_STAGES (SYNC_STAGES)
    ) u_leaf_efpga_conn (
        .clk_i   (clk_i),
        .arst_ni (root_rst_n & ~sw_rst_efpga_conn_i),
        .srst_no (rst_efpga_connector_n_o)
    );

    soc_aasd_sync_n #(
        .SYNC_STAGES (SYNC_STAGES)
    ) u_leaf_efpga_fabric (
        .clk_i   (clk_i),
        .arst_ni (root_rst_n & ~sw_rst_efpga_fabric_i),
        .srst_no (rst_efpga_fabric_n_o)
    );

    generate
        for (genvar s = 0; s < NUM_SLOTS; s = s + 1) begin : gen_slots
            soc_aasd_sync_n #(
                .SYNC_STAGES (SYNC_STAGES)
            ) u_leaf_efpga_npu (
                .clk_i   (clk_i),
                .arst_ni (root_rst_n & ~sw_rst_efpga_npu_i[s]),
                .srst_no (rst_efpga_npu_n_o[s])
            );

            for (genvar b = 0; b < 4; b = b + 1) begin : gen_slot_rst
                soc_aasd_sync_n #(
                    .SYNC_STAGES (SYNC_STAGES)
                ) u_leaf_efpga_slot (
                    .clk_i   (clk_i),
                    .arst_ni (root_rst_n & ~sw_rst_efpga_slot_i[s][b]),
                    .srst_no (rst_efpga_slot_n_o[s][b])
                );
            end
        end
    endgenerate

endmodule
