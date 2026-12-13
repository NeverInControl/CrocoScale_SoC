/* ==============================================================================
   Module: efpga_connector
   Description:
     AXI4 / AXI4-Lite eFPGA Slot Connector for CrocoScale SoC.

     Architecture per slot:
       - Management & CSR Control: efpga_manager (split AW/W, bitstream
         auto-isolation, pure-FF directional kills, debug/fault clamping).
       - Control Path (Trusted SoC -> Untrusted Fabric Slave):
         axil_decoupler (UNTRUSTED_MASTER=0, UNTRUSTED_SLAVE=1, ERROR_ON_BLOCKED=1)
         with fused 1-deep isolating registers and directional slave kill.
       - DMA Path (Untrusted Fabric Master -> Trusted SoC Crossbar):
         axi_decoupler (UNTRUSTED_MASTER=1, UNTRUSTED_SLAVE=0, ERROR_ON_BLOCKED=0)
         with fabric-edge Stage-0 skid registers, pure-FF pre-commit taps
         (chk_aw_*, chk_w_*, chk_ar_*), Stage-1 bus output registers, and
         directional master kill with zero-strobe flush recovery.
       - External PMP & Watchdogs: pmp_math and axi_watchdog_master_monitor
         inspect the registered pre-commit taps and drive same-cycle squash
         signals (chk_*_deny_i) before any illegal transaction reaches the SoC
         crossbar, while live bus handshake snapshots keep fabric-pin logic
         depth minimal with zero combinational loops.
       - Optional Wishbone Bridges (default disabled): Instantiated purely
         within ENABLE_BRIDGE_CTRL / ENABLE_BRIDGE_DMA generate blocks.
============================================================================== */

`timescale 1ns / 1ps

module efpga_connector #(
    parameter int          NUM_SLOTS               = 1,
    parameter int          NUM_PMP_REGIONS         = 2,
    parameter int          AXI_ID_WIDTH            = 8,
    parameter logic [31:0] HW_VERSION              = 32'hFAB00001,
    parameter bit          PAGE_GRANULARITY        = 1'b1,
    parameter int          ADDR_WIDTH              = 32,
    parameter int          WATCHDOG_LIMIT          = 512,
    parameter int          MAX_OUTSTANDING         = 1,

    // IP Feature Parameters
    parameter bit          ENABLE_PMP              = 1'b1,
    parameter bit          ENABLE_WDOG_CTRL_SLAVE  = 1'b1,
    parameter bit          ENABLE_WDOG_DMA_MASTER  = 1'b1,
    parameter bit          ENABLE_WDOG_CTRL_MASTER = 1'b0,
    parameter bit          ENABLE_WDOG_DMA_SLAVE   = 1'b0,
    parameter bit          ENABLE_WDOG_WSTRB       = 1'b0,
    parameter bit          ENABLE_WDOG_OVERFLOW    = 1'b0,
    parameter bit          ENABLE_BRIDGE_CTRL      = 1'b0,
    parameter bit          ENABLE_BRIDGE_DMA       = 1'b0
)(
    input  logic clk_i,
    input  logic rstn_i,

    // Manager AXI4-Lite Slave (From SoC Crossbar)
    input  logic [31:0] mgr_s_awaddr, input  logic [2:0] mgr_s_awprot, input  logic mgr_s_awvalid, output logic mgr_s_awready,
    input  logic [31:0] mgr_s_wdata,  input  logic [3:0] mgr_s_wstrb,  input  logic mgr_s_wvalid,  output logic mgr_s_wready,
    output logic [1:0]  mgr_s_bresp,  output logic       mgr_s_bvalid, input  logic mgr_s_bready,
    input  logic [31:0] mgr_s_araddr, input  logic [2:0] mgr_s_arprot, input  logic mgr_s_arvalid, output logic mgr_s_arready,
    output logic [31:0] mgr_s_rdata,  output logic [1:0] mgr_s_rresp,  output logic mgr_s_rvalid,  input  logic mgr_s_rready,

    // Control Array (SoC Master -> Connector -> Fabric Slave)
    input  logic [NUM_SLOTS*32-1:0] ctrl_s_awaddr, input  logic [NUM_SLOTS*3-1:0] ctrl_s_awprot, input  logic [NUM_SLOTS-1:0] ctrl_s_awvalid, output logic [NUM_SLOTS-1:0] ctrl_s_awready,
    input  logic [NUM_SLOTS*32-1:0] ctrl_s_wdata,  input  logic [NUM_SLOTS*4-1:0] ctrl_s_wstrb,  input  logic [NUM_SLOTS-1:0] ctrl_s_wvalid,  output logic [NUM_SLOTS-1:0] ctrl_s_wready,
    output logic [NUM_SLOTS*2-1:0]  ctrl_s_bresp,  output logic [NUM_SLOTS-1:0]   ctrl_s_bvalid, input  logic [NUM_SLOTS-1:0] ctrl_s_bready,
    input  logic [NUM_SLOTS*32-1:0] ctrl_s_araddr, input  logic [NUM_SLOTS*3-1:0] ctrl_s_arprot, input  logic [NUM_SLOTS-1:0] ctrl_s_arvalid, output logic [NUM_SLOTS-1:0] ctrl_s_arready,
    output logic [NUM_SLOTS*32-1:0] ctrl_s_rdata,  output logic [NUM_SLOTS*2-1:0] ctrl_s_rresp,  output logic [NUM_SLOTS-1:0] ctrl_s_rvalid,  input  logic [NUM_SLOTS-1:0] ctrl_s_rready,

    output logic [NUM_SLOTS*32-1:0] ctrl_m_awaddr, output logic [NUM_SLOTS*3-1:0] ctrl_m_awprot, output logic [NUM_SLOTS-1:0] ctrl_m_awvalid, input  logic [NUM_SLOTS-1:0] ctrl_m_awready,
    output logic [NUM_SLOTS*32-1:0] ctrl_m_wdata,  output logic [NUM_SLOTS*4-1:0] ctrl_m_wstrb,  output logic [NUM_SLOTS-1:0] ctrl_m_wvalid,  input  logic [NUM_SLOTS-1:0] ctrl_m_wready,
    input  logic [NUM_SLOTS*2-1:0]  ctrl_m_bresp,  input  logic [NUM_SLOTS-1:0]   ctrl_m_bvalid, output logic [NUM_SLOTS-1:0] ctrl_m_bready,
    output logic [NUM_SLOTS*32-1:0] ctrl_m_araddr, output logic [NUM_SLOTS*3-1:0] ctrl_m_arprot, output logic [NUM_SLOTS-1:0] ctrl_m_arvalid, input  logic [NUM_SLOTS-1:0] ctrl_m_arready,
    input  logic [NUM_SLOTS*32-1:0] ctrl_m_rdata,  input  logic [NUM_SLOTS*2-1:0] ctrl_m_rresp,  input  logic [NUM_SLOTS-1:0] ctrl_m_rvalid,  output logic [NUM_SLOTS-1:0] ctrl_m_rready,

    // DMA Array (Fabric Master -> Connector -> SoC Crossbar)
    input  logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_s_awid,    input  logic [NUM_SLOTS*32-1:0] dma_s_awaddr,  input  logic [NUM_SLOTS*8-1:0] dma_s_awlen,      input  logic [NUM_SLOTS*3-1:0] dma_s_awsize,
    input  logic [NUM_SLOTS*2-1:0]            dma_s_awburst, input  logic [NUM_SLOTS-1:0]    dma_s_awlock,  input  logic [NUM_SLOTS*4-1:0] dma_s_awcache,    input  logic [NUM_SLOTS*3-1:0] dma_s_awprot,
    input  logic [NUM_SLOTS-1:0]              dma_s_awvalid, output logic [NUM_SLOTS-1:0]    dma_s_awready, input  logic [NUM_SLOTS*32-1:0] dma_s_wdata,     input  logic [NUM_SLOTS*4-1:0] dma_s_wstrb,
    input  logic [NUM_SLOTS-1:0]              dma_s_wlast,   input  logic [NUM_SLOTS-1:0]    dma_s_wvalid,  output logic [NUM_SLOTS-1:0]    dma_s_wready,    output logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_s_bid,
    output logic [NUM_SLOTS*2-1:0]            dma_s_bresp,   output logic [NUM_SLOTS-1:0]    dma_s_bvalid,  input  logic [NUM_SLOTS-1:0]    dma_s_bready,    input  logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_s_arid,
    input  logic [NUM_SLOTS*32-1:0]           dma_s_araddr,  input  logic [NUM_SLOTS*8-1:0]  dma_s_arlen,   input  logic [NUM_SLOTS*3-1:0]  dma_s_arsize,    input  logic [NUM_SLOTS*2-1:0] dma_s_arburst,
    input  logic [NUM_SLOTS-1:0]              dma_s_arlock,  input  logic [NUM_SLOTS*4-1:0]  dma_s_arcache, input  logic [NUM_SLOTS*3-1:0]  dma_s_arprot,    input  logic [NUM_SLOTS-1:0] dma_s_arvalid,
    output logic [NUM_SLOTS-1:0]              dma_s_arready, output logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_s_rid, output logic [NUM_SLOTS*32-1:0] dma_s_rdata,  output logic [NUM_SLOTS*2-1:0] dma_s_rresp,
    output logic [NUM_SLOTS-1:0]              dma_s_rlast,   output logic [NUM_SLOTS-1:0]    dma_s_rvalid,  input  logic [NUM_SLOTS-1:0]    dma_s_rready,

    output logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_m_awid,    output logic [NUM_SLOTS*32-1:0] dma_m_awaddr,  output logic [NUM_SLOTS*8-1:0]  dma_m_awlen,    output logic [NUM_SLOTS*3-1:0] dma_m_awsize,
    output logic [NUM_SLOTS*2-1:0]            dma_m_awburst, output logic [NUM_SLOTS-1:0]    dma_m_awlock,  output logic [NUM_SLOTS*4-1:0]  dma_m_awcache,  output logic [NUM_SLOTS*3-1:0] dma_m_awprot,
    output logic [NUM_SLOTS-1:0]              dma_m_awvalid, input  logic [NUM_SLOTS-1:0]    dma_m_awready, output logic [NUM_SLOTS*32-1:0] dma_m_wdata,    output logic [NUM_SLOTS*4-1:0] dma_m_wstrb,
    output logic [NUM_SLOTS-1:0]              dma_m_wlast,   output logic [NUM_SLOTS-1:0]    dma_m_wvalid,  input  logic [NUM_SLOTS-1:0]    dma_m_wready,   input  logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_m_bid,
    input  logic [NUM_SLOTS*2-1:0]            dma_m_bresp,   input  logic [NUM_SLOTS-1:0]    dma_m_bvalid,  output logic [NUM_SLOTS-1:0]    dma_m_bready,   output logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_m_arid,
    output logic [NUM_SLOTS*32-1:0]           dma_m_araddr,  output logic [NUM_SLOTS*8-1:0]  dma_m_arlen,   output logic [NUM_SLOTS*3-1:0]  dma_m_arsize,   output logic [NUM_SLOTS*2-1:0] dma_m_arburst,
    output logic [NUM_SLOTS-1:0]              dma_m_arlock,  output logic [NUM_SLOTS*4-1:0]  dma_m_arcache, output logic [NUM_SLOTS*3-1:0]  dma_m_arprot,   output logic [NUM_SLOTS-1:0] dma_m_arvalid,
    input  logic [NUM_SLOTS-1:0]              dma_m_arready, input  logic [NUM_SLOTS*AXI_ID_WIDTH-1:0] dma_m_rid, input  logic [NUM_SLOTS*32-1:0] dma_m_rdata,  input  logic [NUM_SLOTS*2-1:0] dma_m_rresp,
    input  logic [NUM_SLOTS-1:0]              dma_m_rlast,   input  logic [NUM_SLOTS-1:0]    dma_m_rvalid,  output logic [NUM_SLOTS-1:0]    dma_m_rready,

    // Direct eFPGA Control & Configuration Status Wires
    output logic                       efpga_config_we_o,
    output logic [31:0]                efpga_config_data_o,
    output logic                       efpga_axi_cfg_clr_o,
    output logic                       efpga_uart_cfg_clr_o,
    input  logic                       efpga_axi_cfg_in_progress_i,
    input  logic                       efpga_uart_cfg_in_progress_i,
    input  logic                       efpga_axi_configured_i,
    input  logic                       efpga_uart_configured_i,
    input  logic                       efpga_last_cfg_src_i,
    input  logic [1:0]                 efpga_cfg_fsm_state_i,
    input  logic [NUM_SLOTS-1:0][31:0] slot_debug_in_i,
    output logic [NUM_SLOTS-1:0][31:0] slot_debug_out_o,

    // User Interrupts & PMOD Enable
    input  logic [NUM_SLOTS-1:0][3:0]  slot_usr_irq_i,
    output logic [NUM_SLOTS-1:0][3:0]  slot_usr_irq_o,
    output logic [NUM_SLOTS-1:0]       slot_pmod_en_o,

    // Fault Interrupt Output
    output logic [NUM_SLOTS-1:0]       fault_irq_o,

    // Host-Configured DMA Protection Levels
    output logic [NUM_SLOTS*3-1:0]     slot_dma_awprot_o,
    output logic [NUM_SLOTS*3-1:0]     slot_dma_arprot_o
);

    // -------------------------------------------------------------------------
    // Internal Manager <-> Slot Wires
    // -------------------------------------------------------------------------
    logic [NUM_SLOTS-1:0] dec_req, dec_force, dec_force_m, dec_force_s;
    logic [NUM_SLOTS-1:0] dec_ctrl_is_dec, dec_dma_is_dec, dec_is_dec;
    logic [NUM_SLOTS-1:0] dec_host_act, dec_dma_act;
    logic [NUM_SLOTS-1:0] slot_usr_irq_en;
    logic [NUM_SLOTS-1:0] pmp_r_violation, pmp_w_violation;
    logic [NUM_SLOTS-1:0] slot_wb_s_en, slot_wb_m_en;
    localparam bit PMP_ACTIVE       = ENABLE_PMP && (NUM_PMP_REGIONS > 0);
    localparam int PMP_PORT_REGIONS = (NUM_PMP_REGIONS > 0) ? NUM_PMP_REGIONS : 1;

    logic [NUM_SLOTS-1:0] p_g_en;
    logic [NUM_SLOTS-1:0][PMP_PORT_REGIONS-1:0][31:0] p_base;
    logic [NUM_SLOTS-1:0][PMP_PORT_REGIONS-1:0][31:0] p_limit;

    logic [NUM_SLOTS-1:0] wdog_cs_to_w, wdog_cs_to_r, wdog_cs_pr_w, wdog_cs_pr_r;
    logic [NUM_SLOTS-1:0] wdog_dm_to_w, wdog_dm_to_r, wdog_dm_pr_w, wdog_dm_pr_r;
    logic [NUM_SLOTS-1:0] wdog_cm_to_w, wdog_cm_to_r, wdog_cm_pr_w, wdog_cm_pr_r;
    logic [NUM_SLOTS-1:0] wdog_ds_to_w, wdog_ds_to_r, wdog_ds_pr_w, wdog_ds_pr_r;

    // -------------------------------------------------------------------------
    // Management CSRs, Auto-Isolation & Directional Kill Aggregator
    // -------------------------------------------------------------------------
    efpga_manager #(
        .NUM_SLOTS               (NUM_SLOTS),
        .NUM_PMP_REGIONS         (NUM_PMP_REGIONS),
        .HW_VERSION              (HW_VERSION),
        .PAGE_GRANULARITY        (PAGE_GRANULARITY),
        .ADDR_WIDTH              (ADDR_WIDTH),
        .ENABLE_PMP              (ENABLE_PMP),
        .ENABLE_WDOG_CTRL_SLAVE  (ENABLE_WDOG_CTRL_SLAVE),
        .ENABLE_WDOG_DMA_MASTER  (ENABLE_WDOG_DMA_MASTER),
        .ENABLE_WDOG_CTRL_MASTER (ENABLE_WDOG_CTRL_MASTER),
        .ENABLE_WDOG_DMA_SLAVE   (ENABLE_WDOG_DMA_SLAVE),
        .ENABLE_BRIDGE_CTRL      (ENABLE_BRIDGE_CTRL),
        .ENABLE_BRIDGE_DMA       (ENABLE_BRIDGE_DMA)
    ) manager_inst (
        .clk_i                   (clk_i),
        .rstn_i                  (rstn_i),
        .s_axil_awaddr           (mgr_s_awaddr), .s_axil_awprot (mgr_s_awprot), .s_axil_awvalid (mgr_s_awvalid), .s_axil_awready (mgr_s_awready),
        .s_axil_wdata            (mgr_s_wdata),  .s_axil_wstrb  (mgr_s_wstrb),  .s_axil_wvalid  (mgr_s_wvalid),  .s_axil_wready  (mgr_s_wready),
        .s_axil_bresp            (mgr_s_bresp),  .s_axil_bvalid (mgr_s_bvalid), .s_axil_bready  (mgr_s_bready),
        .s_axil_araddr           (mgr_s_araddr), .s_axil_arprot (mgr_s_arprot), .s_axil_arvalid (mgr_s_arvalid), .s_axil_arready (mgr_s_arready),
        .s_axil_rdata            (mgr_s_rdata),  .s_axil_rresp  (mgr_s_rresp),  .s_axil_rvalid  (mgr_s_rvalid),  .s_axil_rready  (mgr_s_rready),

        .efpga_config_data_o         (efpga_config_data_o),
        .efpga_config_we_o           (efpga_config_we_o),
        .efpga_axi_cfg_clr_o         (efpga_axi_cfg_clr_o),
        .efpga_uart_cfg_clr_o        (efpga_uart_cfg_clr_o),
        .efpga_axi_cfg_in_progress_i (efpga_axi_cfg_in_progress_i),
        .efpga_uart_cfg_in_progress_i(efpga_uart_cfg_in_progress_i),
        .efpga_axi_configured_i      (efpga_axi_configured_i),
        .efpga_uart_configured_i     (efpga_uart_configured_i),
        .efpga_last_cfg_src_i        (efpga_last_cfg_src_i),
        .efpga_cfg_fsm_state_i       (efpga_cfg_fsm_state_i),
        .slot_debug_in_i         (slot_debug_in_i),
        .slot_debug_out_o        (slot_debug_out_o),

        .decoupler_req_o         (dec_req),
        .decoupler_force_o       (dec_force),
        .decoupler_force_m_o     (dec_force_m),
        .decoupler_force_s_o     (dec_force_s),
        .decoupler_is_decoupled_i(dec_is_dec),
        .decoupler_host_act_i    (dec_host_act),
        .decoupler_dma_act_i     (dec_dma_act),
        .slot_usr_irq_en_o       (slot_usr_irq_en),
        .slot_pmod_en_o          (slot_pmod_en_o),

        .slot_pmp_r_violation_i  (pmp_r_violation),
        .slot_pmp_w_violation_i  (pmp_w_violation),

        .slot_wdog_cs_to_w_i     (wdog_cs_to_w), .slot_wdog_cs_to_r_i (wdog_cs_to_r), .slot_wdog_cs_pr_w_i (wdog_cs_pr_w), .slot_wdog_cs_pr_r_i (wdog_cs_pr_r),
        .slot_wdog_dm_to_w_i     (wdog_dm_to_w), .slot_wdog_dm_to_r_i (wdog_dm_to_r), .slot_wdog_dm_pr_w_i (wdog_dm_pr_w), .slot_wdog_dm_pr_r_i (wdog_dm_pr_r),
        .slot_wdog_cm_to_w_i     (wdog_cm_to_w), .slot_wdog_cm_to_r_i (wdog_cm_to_r), .slot_wdog_cm_pr_w_i (wdog_cm_pr_w), .slot_wdog_cm_pr_r_i (wdog_cm_pr_r),
        .slot_wdog_ds_to_w_i     (wdog_ds_to_w), .slot_wdog_ds_to_r_i (wdog_ds_to_r), .slot_wdog_ds_pr_w_i (wdog_ds_pr_w), .slot_wdog_ds_pr_r_i (wdog_ds_pr_r),

        .pmp_g_en_o              (p_g_en),
        .pmp_base_o              (p_base),
        .pmp_limit_o             (p_limit),
        .wb_s_enable_o           (slot_wb_s_en),
        .wb_m_enable_o           (slot_wb_m_en),
        .slot_fault_irq_o        (fault_irq_o),
        .slot_dma_awprot_o       (slot_dma_awprot_o),
        .slot_dma_arprot_o       (slot_dma_arprot_o)
    );

    // -------------------------------------------------------------------------
    // Per-Slot Datapath, Omnidirectional Firewalls, PMP, Watchdogs & Bridges
    // -------------------------------------------------------------------------
    genvar i;
    generate
        for (i = 0; i < NUM_SLOTS; i = i + 1) begin : slot_gen
            assign dec_is_dec[i]     = dec_ctrl_is_dec[i] && dec_dma_is_dec[i];
            assign slot_usr_irq_o[i] = (slot_usr_irq_en[i] && !dec_is_dec[i]) ? slot_usr_irq_i[i] : 4'b0000;

            // Internal Wires: Decouplers <-> Fabric / Optional Bridges
            logic [31:0] dec_ctrl_awaddr, dec_ctrl_wdata, dec_ctrl_araddr, dec_ctrl_rdata;
            logic [2:0]  dec_ctrl_awprot, dec_ctrl_arprot;
            logic [3:0]  dec_ctrl_wstrb;
            logic [1:0]  dec_ctrl_bresp, dec_ctrl_rresp;
            logic        dec_ctrl_awvalid, dec_ctrl_awready, dec_ctrl_wvalid, dec_ctrl_wready;
            logic        dec_ctrl_bvalid,  dec_ctrl_bready,  dec_ctrl_arvalid, dec_ctrl_arready;
            logic        dec_ctrl_rvalid,  dec_ctrl_rready;

            logic [AXI_ID_WIDTH-1:0] dec_dma_awid, dec_dma_bid, dec_dma_arid, dec_dma_rid;
            logic [31:0]             dec_dma_awaddr, dec_dma_wdata, dec_dma_araddr, dec_dma_rdata;
            logic [7:0]              dec_dma_awlen, dec_dma_arlen;
            logic [2:0]              dec_dma_awsize, dec_dma_awprot, dec_dma_arsize, dec_dma_arprot;
            logic [1:0]              dec_dma_awburst, dec_dma_bresp, dec_dma_arburst, dec_dma_rresp;
            logic                    dec_dma_awlock, dec_dma_arlock, dec_dma_wlast, dec_dma_rlast;
            logic [3:0]              dec_dma_awcache, dec_dma_arcache, dec_dma_wstrb;
            logic                    dec_dma_awvalid, dec_dma_awready, dec_dma_wvalid, dec_dma_wready;
            logic                    dec_dma_bvalid,  dec_dma_bready,  dec_dma_arvalid, dec_dma_arready;
            logic                    dec_dma_rvalid,  dec_dma_rready;

            // Registered Pre-Commit Inspection Taps From DMA Decoupler (Pure FFs)
            logic                    chk_aw_valid, chk_aw_accept;
            logic                    chk_w_valid,  chk_w_accept, chk_w_last;
            logic                    chk_ar_valid, chk_ar_accept;
            logic [AXI_ID_WIDTH-1:0] chk_aw_id,    chk_ar_id;
            logic [31:0]             chk_aw_addr,  chk_ar_addr;
            logic [7:0]              chk_aw_len,   chk_ar_len;
            logic [2:0]              chk_aw_size,  chk_ar_size, chk_aw_prot, chk_ar_prot;
            logic [1:0]              chk_aw_burst, chk_ar_burst;
            logic                    dm_precommit_aw, dm_precommit_w, dm_precommit_ar;

            // -----------------------------------------------------------------
            // Control Path: Omnidirectional AXI4-Lite Fused Firewall (0, 1)
            // -----------------------------------------------------------------
            axil_decoupler #(
                .ADDR_WIDTH       (32),
                .DATA_WIDTH       (32),
                .UNTRUSTED_MASTER (1'b0),
                .UNTRUSTED_SLAVE  (1'b1),
                .ERROR_ON_BLOCKED (1'b1)
            ) u_ctrl_decoupler (
                .clk_i                (clk_i),
                .rstn_i               (rstn_i),
                .decouple_req_i       (dec_req[i]),
                .force_master_kill_i  (1'b0),
                .force_slave_kill_i   (dec_force_s[i]),
                .is_decoupled_o       (dec_ctrl_is_dec[i]),
                .active_o             (dec_host_act[i]),

                .chk_aw_valid_o       (), .chk_aw_addr_o(), .chk_aw_prot_o(), .chk_aw_deny_i(1'b0),
                .chk_ar_valid_o       (), .chk_ar_addr_o(), .chk_ar_prot_o(), .chk_ar_deny_i(1'b0),

                .s_axil_awaddr  (ctrl_s_awaddr[i*32 +: 32]), .s_axil_awprot  (ctrl_s_awprot[i*3 +: 3]), .s_axil_awvalid (ctrl_s_awvalid[i]), .s_axil_awready (ctrl_s_awready[i]),
                .s_axil_wdata   (ctrl_s_wdata[i*32 +: 32]),  .s_axil_wstrb   (ctrl_s_wstrb[i*4 +: 4]),  .s_axil_wvalid  (ctrl_s_wvalid[i]),  .s_axil_wready  (ctrl_s_wready[i]),
                .s_axil_bresp   (ctrl_s_bresp[i*2 +: 2]),    .s_axil_bvalid  (ctrl_s_bvalid[i]),        .s_axil_bready  (ctrl_s_bready[i]),
                .s_axil_araddr  (ctrl_s_araddr[i*32 +: 32]), .s_axil_arprot  (ctrl_s_arprot[i*3 +: 3]), .s_axil_arvalid (ctrl_s_arvalid[i]), .s_axil_arready (ctrl_s_arready[i]),
                .s_axil_rdata   (ctrl_s_rdata[i*32 +: 32]),  .s_axil_rresp   (ctrl_s_rresp[i*2 +: 2]),  .s_axil_rvalid  (ctrl_s_rvalid[i]),  .s_axil_rready  (ctrl_s_rready[i]),

                .m_axil_awaddr  (dec_ctrl_awaddr), .m_axil_awprot  (dec_ctrl_awprot), .m_axil_awvalid (dec_ctrl_awvalid), .m_axil_awready (dec_ctrl_awready),
                .m_axil_wdata   (dec_ctrl_wdata),  .m_axil_wstrb   (dec_ctrl_wstrb),  .m_axil_wvalid  (dec_ctrl_wvalid),  .m_axil_wready  (dec_ctrl_wready),
                .m_axil_bresp   (dec_ctrl_bresp),  .m_axil_bvalid  (dec_ctrl_bvalid), .m_axil_bready  (dec_ctrl_bready),
                .m_axil_araddr  (dec_ctrl_araddr), .m_axil_arprot  (dec_ctrl_arprot), .m_axil_arvalid (dec_ctrl_arvalid), .m_axil_arready (dec_ctrl_arready),
                .m_axil_rdata   (dec_ctrl_rdata),  .m_axil_rresp   (dec_ctrl_rresp),  .m_axil_rvalid  (dec_ctrl_rvalid),  .m_axil_rready  (dec_ctrl_rready)
            );

            // -----------------------------------------------------------------
            // DMA Path: Omnidirectional Full AXI4 Fused Firewall (1, 0)
            // -----------------------------------------------------------------
            axi_decoupler #(
                .AXI_ID_WIDTH     (AXI_ID_WIDTH),
                .ADDR_WIDTH       (32),
                .DATA_WIDTH       (32),
                .MAX_OUTSTANDING  (MAX_OUTSTANDING),
                .UNTRUSTED_MASTER (1'b1),
                .UNTRUSTED_SLAVE  (1'b0),
                .ERROR_ON_BLOCKED (1'b0)
            ) u_dma_decoupler (
                .clk_i                (clk_i),
                .rstn_i               (rstn_i),
                .decouple_req_i       (dec_req[i]),
                .force_master_kill_i  (dec_force_m[i]),
                .force_slave_kill_i   (1'b0),
                .is_decoupled_o       (dec_dma_is_dec[i]),
                .active_o             (dec_dma_act[i]),

                .chk_aw_valid_o       (chk_aw_valid),  .chk_aw_accept_o (chk_aw_accept), .chk_aw_id_o    (chk_aw_id),
                .chk_aw_addr_o        (chk_aw_addr),   .chk_aw_len_o    (chk_aw_len),    .chk_aw_size_o  (chk_aw_size),
                .chk_aw_burst_o       (chk_aw_burst),  .chk_aw_prot_o   (chk_aw_prot),
                .chk_aw_deny_i        (pmp_w_violation[i] || dm_precommit_aw),

                .chk_w_valid_o        (chk_w_valid),   .chk_w_accept_o  (chk_w_accept),  .chk_w_last_o   (chk_w_last),
                .chk_w_deny_i         (dm_precommit_w),

                .chk_ar_valid_o       (chk_ar_valid),  .chk_ar_accept_o (chk_ar_accept), .chk_ar_id_o    (chk_ar_id),
                .chk_ar_addr_o        (chk_ar_addr),   .chk_ar_len_o    (chk_ar_len),    .chk_ar_size_o  (chk_ar_size),
                .chk_ar_burst_o       (chk_ar_burst),  .chk_ar_prot_o   (chk_ar_prot),
                .chk_ar_deny_i        (pmp_r_violation[i] || dm_precommit_ar),

                .chk_b_valid_o        (), .chk_b_accept_o (), .chk_b_id_o (), .chk_b_deny_i (1'b0),
                .chk_r_valid_o        (), .chk_r_accept_o (), .chk_r_id_o (), .chk_r_last_o (), .chk_r_deny_i (1'b0),

                .s_axi_awid    (dec_dma_awid),    .s_axi_awaddr  (dec_dma_awaddr),  .s_axi_awlen   (dec_dma_awlen),   .s_axi_awsize  (dec_dma_awsize),
                .s_axi_awburst (dec_dma_awburst), .s_axi_awlock  (dec_dma_awlock),  .s_axi_awcache (dec_dma_awcache), .s_axi_awprot  (dec_dma_awprot),
                .s_axi_awvalid (dec_dma_awvalid), .s_axi_awready (dec_dma_awready),
                .s_axi_wdata   (dec_dma_wdata),   .s_axi_wstrb   (dec_dma_wstrb),   .s_axi_wlast   (dec_dma_wlast),   .s_axi_wvalid  (dec_dma_wvalid), .s_axi_wready (dec_dma_wready),
                .s_axi_bid     (dec_dma_bid),     .s_axi_bresp   (dec_dma_bresp),   .s_axi_bvalid  (dec_dma_bvalid),  .s_axi_bready  (dec_dma_bready),
                .s_axi_arid    (dec_dma_arid),    .s_axi_araddr  (dec_dma_araddr),  .s_axi_arlen   (dec_dma_arlen),   .s_axi_arsize  (dec_dma_arsize),
                .s_axi_arburst (dec_dma_arburst), .s_axi_arlock  (dec_dma_arlock),  .s_axi_arcache (dec_dma_arcache), .s_axi_arprot  (dec_dma_arprot),
                .s_axi_arvalid (dec_dma_arvalid), .s_axi_arready (dec_dma_arready),
                .s_axi_rid     (dec_dma_rid),     .s_axi_rdata   (dec_dma_rdata),   .s_axi_rresp   (dec_dma_rresp),   .s_axi_rlast   (dec_dma_rlast),  .s_axi_rvalid (dec_dma_rvalid), .s_axi_rready (dec_dma_rready),

                .m_axi_awid    (dma_m_awid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]), .m_axi_awaddr  (dma_m_awaddr[i*32 +: 32]), .m_axi_awlen   (dma_m_awlen[i*8 +: 8]),   .m_axi_awsize  (dma_m_awsize[i*3 +: 3]),
                .m_axi_awburst (dma_m_awburst[i*2 +: 2]),                    .m_axi_awlock  (dma_m_awlock[i]),          .m_axi_awcache (dma_m_awcache[i*4 +: 4]), .m_axi_awprot  (dma_m_awprot[i*3 +: 3]),
                .m_axi_awvalid (dma_m_awvalid[i]),                           .m_axi_awready (dma_m_awready[i]),
                .m_axi_wdata   (dma_m_wdata[i*32 +: 32]),                    .m_axi_wstrb   (dma_m_wstrb[i*4 +: 4]),    .m_axi_wlast   (dma_m_wlast[i]),          .m_axi_wvalid  (dma_m_wvalid[i]),  .m_axi_wready (dma_m_wready[i]),
                .m_axi_bid     (dma_m_bid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]),  .m_axi_bresp   (dma_m_bresp[i*2 +: 2]),    .m_axi_bvalid  (dma_m_bvalid[i]),         .m_axi_bready  (dma_m_bready[i]),
                .m_axi_arid    (dma_m_arid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]), .m_axi_araddr  (dma_m_araddr[i*32 +: 32]), .m_axi_arlen   (dma_m_arlen[i*8 +: 8]),   .m_axi_arsize  (dma_m_arsize[i*3 +: 3]),
                .m_axi_arburst (dma_m_arburst[i*2 +: 2]),                    .m_axi_arlock  (dma_m_arlock[i]),          .m_axi_arcache (dma_m_arcache[i*4 +: 4]), .m_axi_arprot  (dma_m_arprot[i*3 +: 3]),
                .m_axi_arvalid (dma_m_arvalid[i]),                           .m_axi_arready (dma_m_arready[i]),
                .m_axi_rid     (dma_m_rid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]),  .m_axi_rdata   (dma_m_rdata[i*32 +: 32]),  .m_axi_rresp   (dma_m_rresp[i*2 +: 2]),   .m_axi_rlast   (dma_m_rlast[i]),   .m_axi_rvalid (dma_m_rvalid[i]),  .m_axi_rready (dma_m_rready[i])
            );

            // -----------------------------------------------------------------
            // Pre-Commit PMP Unit (Evaluated on Registered Decoupler Headers)
            // -----------------------------------------------------------------
            if (PMP_ACTIVE) begin : gen_pmp
                logic [NUM_PMP_REGIONS-1:0][ADDR_WIDTH-1:0] pmp_base_sl;
                logic [NUM_PMP_REGIONS-1:0][ADDR_WIDTH-1:0] pmp_limit_sl;
                wire pmp_math_r_viol, pmp_math_w_viol;
                wire aw_upper_bad, ar_upper_bad;

                for (genvar r = 0; r < NUM_PMP_REGIONS; r++) begin : gen_pmp_slice
                    assign pmp_base_sl[r]  = p_base[i][r][ADDR_WIDTH-1:0];
                    assign pmp_limit_sl[r] = p_limit[i][r][ADDR_WIDTH-1:0];
                end

                if (ADDR_WIDTH < 32) begin : gen_upper_addr_chk
                    assign aw_upper_bad = p_g_en[i] && chk_aw_valid && (|chk_aw_addr[31:ADDR_WIDTH]);
                    assign ar_upper_bad = p_g_en[i] && chk_ar_valid && (|chk_ar_addr[31:ADDR_WIDTH]);
                end else begin : gen_no_upper_addr_chk
                    assign aw_upper_bad = 1'b0;
                    assign ar_upper_bad = 1'b0;
                end

                pmp_math #(
                    .NUM_PMP_REGIONS  (NUM_PMP_REGIONS),
                    .PAGE_GRANULARITY (PAGE_GRANULARITY),
                    .ADDR_WIDTH       (ADDR_WIDTH),
                    .DATA_WIDTH       (32)
                ) pmp_inst (
                    .g_en_i        (p_g_en[i]),
                    .base_i        (pmp_base_sl),
                    .limit_i       (pmp_limit_sl),
                    .awaddr_i      (chk_aw_addr[ADDR_WIDTH-1:0]), .awlen_i  (chk_aw_len),   .awsize_i  (chk_aw_size),
                    .awburst_i     (chk_aw_burst),                .awprot_i (chk_aw_prot),  .awvalid_i (chk_aw_valid),
                    .araddr_i      (chk_ar_addr[ADDR_WIDTH-1:0]), .arlen_i  (chk_ar_len),   .arsize_i  (chk_ar_size),
                    .arburst_i     (chk_ar_burst),                .arprot_i (chk_ar_prot),  .arvalid_i (chk_ar_valid),
                    .violation_r_o (pmp_math_r_viol),
                    .violation_w_o (pmp_math_w_viol)
                );

                assign pmp_r_violation[i] = pmp_math_r_viol || ar_upper_bad;
                assign pmp_w_violation[i] = pmp_math_w_viol || aw_upper_bad;
            end else begin : gen_no_pmp
                assign pmp_r_violation[i] = 1'b0;
                assign pmp_w_violation[i] = 1'b0;
            end

            // -----------------------------------------------------------------
            // Watchdog: Optional SoC AXI4-Lite Master Monitor
            // -----------------------------------------------------------------
            if (ENABLE_WDOG_CTRL_MASTER) begin : gen_wdog_cm
                wire cm_fault_to_w, cm_fault_to_r, cm_fault_drop_w, cm_fault_drop_r, cm_fault_unst_w, cm_fault_unst_r;
                wire cm_fault_ovf_w, cm_fault_ovf_r;

                axil_watchdog_master_monitor #(
                    .ENABLE_TIMEOUT           (1'b1),
                    .ENABLE_DROPPED_VALID     (1'b1),
                    .ENABLE_PAYLOAD_STABILITY (1'b0),
                    .ENABLE_OVERFLOW_CHECK    (ENABLE_WDOG_OVERFLOW),
                    .MAX_OUTSTANDING          (MAX_OUTSTANDING),
                    .WATCHDOG_LIMIT           (WATCHDOG_LIMIT)
                ) inst_wdog_cm (
                    .clk_i   (clk_i), .rstn_i (rstn_i), .clear_i (dec_ctrl_is_dec[i]),
                    .awvalid (ctrl_s_awvalid[i]), .awready (ctrl_s_awready[i]), .awaddr (ctrl_s_awaddr[i*32 +: 32]), .awprot (ctrl_s_awprot[i*3 +: 3]),
                    .wvalid  (ctrl_s_wvalid[i]),  .wready  (ctrl_s_wready[i]),  .wdata  (ctrl_s_wdata[i*32 +: 32]),  .wstrb  (ctrl_s_wstrb[i*4 +: 4]),
                    .bvalid  (ctrl_s_bvalid[i]),  .bready  (ctrl_s_bready[i]),
                    .arvalid (ctrl_s_arvalid[i]), .arready (ctrl_s_arready[i]), .araddr (ctrl_s_araddr[i*32 +: 32]), .arprot (ctrl_s_arprot[i*3 +: 3]),
                    .rvalid  (ctrl_s_rvalid[i]),  .rready  (ctrl_s_rready[i]),
                    .fault_timeout_w_o       (cm_fault_to_w),
                    .fault_timeout_r_o       (cm_fault_to_r),
                    .fault_dropped_valid_w_o (cm_fault_drop_w),
                    .fault_dropped_valid_r_o (cm_fault_drop_r),
                    .fault_unstable_w_o      (cm_fault_unst_w),
                    .fault_unstable_r_o      (cm_fault_unst_r),
                    .fault_overflow_w_o      (cm_fault_ovf_w),
                    .fault_overflow_r_o      (cm_fault_ovf_r)
                );
                assign wdog_cm_to_w[i] = cm_fault_to_w;
                assign wdog_cm_to_r[i] = cm_fault_to_r;
                assign wdog_cm_pr_w[i] = cm_fault_drop_w || cm_fault_unst_w || cm_fault_ovf_w;
                assign wdog_cm_pr_r[i] = cm_fault_drop_r || cm_fault_unst_r || cm_fault_ovf_r;
            end else begin : gen_no_wdog_cm
                assign wdog_cm_to_w[i] = 1'b0; assign wdog_cm_to_r[i] = 1'b0;
                assign wdog_cm_pr_w[i] = 1'b0; assign wdog_cm_pr_r[i] = 1'b0;
            end

            // -----------------------------------------------------------------
            // Watchdog: Fabric AXI4-Lite Slave Monitor
            // -----------------------------------------------------------------
            if (ENABLE_WDOG_CTRL_SLAVE) begin : gen_wdog_cs
                wire cs_fault_to_w, cs_fault_to_r, cs_fault_drop_w, cs_fault_drop_r;
                wire cs_fault_unst_w, cs_fault_unst_r, cs_fault_uns_w, cs_fault_uns_r;
                wire cs_fault_resp_w, cs_fault_resp_r, cs_fault_ovf_w, cs_fault_ovf_r;

                axil_watchdog_slave_monitor #(
                    .ENABLE_TIMEOUT           (1'b1),
                    .ENABLE_DROPPED_VALID     (1'b1),
                    .ENABLE_PAYLOAD_STABILITY (1'b0),
                    .ENABLE_UNSOLICITED_CHECK (1'b1),
                    .ENABLE_EXOKAY_CHECK      (1'b1),
                    .ENABLE_OVERFLOW_CHECK    (ENABLE_WDOG_OVERFLOW),
                    .MAX_OUTSTANDING          (MAX_OUTSTANDING),
                    .WATCHDOG_LIMIT           (WATCHDOG_LIMIT)
                ) inst_wdog_cs (
                    .clk_i   (clk_i), .rstn_i (rstn_i), .clear_i (dec_ctrl_is_dec[i]),
                    .awvalid (dec_ctrl_awvalid), .awready (dec_ctrl_awready),
                    .wvalid  (dec_ctrl_wvalid),  .wready  (dec_ctrl_wready),
                    .bvalid  (dec_ctrl_bvalid),  .bready  (dec_ctrl_bready), .bresp (dec_ctrl_bresp),
                    .arvalid (dec_ctrl_arvalid), .arready (dec_ctrl_arready),
                    .rvalid  (dec_ctrl_rvalid),  .rready  (dec_ctrl_rready), .rdata (dec_ctrl_rdata), .rresp (dec_ctrl_rresp),
                    .fault_timeout_w_o       (cs_fault_to_w),
                    .fault_timeout_r_o       (cs_fault_to_r),
                    .fault_dropped_valid_w_o (cs_fault_drop_w),
                    .fault_dropped_valid_r_o (cs_fault_drop_r),
                    .fault_unstable_w_o      (cs_fault_unst_w),
                    .fault_unstable_r_o      (cs_fault_unst_r),
                    .fault_unsolicited_w_o   (cs_fault_uns_w),
                    .fault_unsolicited_r_o   (cs_fault_uns_r),
                    .fault_illegal_resp_w_o  (cs_fault_resp_w),
                    .fault_illegal_resp_r_o  (cs_fault_resp_r),
                    .fault_overflow_w_o      (cs_fault_ovf_w),
                    .fault_overflow_r_o      (cs_fault_ovf_r)
                );
                assign wdog_cs_to_w[i] = cs_fault_to_w;
                assign wdog_cs_to_r[i] = cs_fault_to_r;
                assign wdog_cs_pr_w[i] = cs_fault_drop_w || cs_fault_unst_w || cs_fault_uns_w || cs_fault_resp_w || cs_fault_ovf_w;
                assign wdog_cs_pr_r[i] = cs_fault_drop_r || cs_fault_unst_r || cs_fault_uns_r || cs_fault_resp_r || cs_fault_ovf_r;
            end else begin : gen_no_wdog_cs
                assign wdog_cs_to_w[i] = 1'b0; assign wdog_cs_to_r[i] = 1'b0;
                assign wdog_cs_pr_w[i] = 1'b0; assign wdog_cs_pr_r[i] = 1'b0;
            end

            // -----------------------------------------------------------------
            // Watchdog: Fabric AXI4-Full Master Monitor
            // (Owns Pre-Commit 4KB/SIZE/BURST/WLAST Squash + Snapshot Liveness)
            // -----------------------------------------------------------------
            if (ENABLE_WDOG_DMA_MASTER) begin : gen_wdog_dm
                wire dm_fault_to_w, dm_fault_to_r, dm_fault_drop_w, dm_fault_drop_r;
                wire dm_fault_unst_w, dm_fault_unst_r;
                wire dm_fault_4k_w, dm_fault_4k_r, dm_fault_size_w, dm_fault_size_r;
                wire dm_fault_burst_w, dm_fault_burst_r, dm_fault_wlast;
                wire dm_fault_wstrb, dm_fault_ovf_w, dm_fault_ovf_r;

                axi_watchdog_master_monitor #(
                    .ENABLE_TIMEOUT           (1'b1),
                    .ENABLE_DROPPED_VALID     (1'b1),
                    .ENABLE_PAYLOAD_STABILITY (1'b0),
                    .ENABLE_4K_CHECK          (1'b1),
                    .ENABLE_SIZE_CHECK        (1'b1),
                    .ENABLE_BURST_CHECK       (1'b1),
                    .ENABLE_WLAST_CHECK       (1'b1),
                    .ENABLE_WSTRB_CHECK       (ENABLE_WDOG_WSTRB),
                    .ENABLE_OVERFLOW_CHECK    (ENABLE_WDOG_OVERFLOW),
                    .SQUASH_ON_WLAST_ERR      (1'b1),
                    .MAX_OUTSTANDING          (MAX_OUTSTANDING),
                    .WATCHDOG_LIMIT           (WATCHDOG_LIMIT),
                    .AXI_ID_WIDTH             (AXI_ID_WIDTH)
                ) inst_wdog_dm (
                    .clk_i   (clk_i), .rstn_i (rstn_i), .clear_i (dec_dma_is_dec[i]),
                    .awvalid (dec_dma_awvalid), .awready (dec_dma_awready), .awid    (dec_dma_awid),    .awaddr  (dec_dma_awaddr),
                    .awlen   (dec_dma_awlen),   .awsize  (dec_dma_awsize),  .awburst (dec_dma_awburst), .awlock  (dec_dma_awlock),
                    .awcache (dec_dma_awcache), .awprot  (dec_dma_awprot),
                    .wvalid  (dec_dma_wvalid),  .wready  (dec_dma_wready),  .wlast   (dec_dma_wlast),   .wdata   (dec_dma_wdata), .wstrb (dec_dma_wstrb),
                    .bvalid  (dec_dma_bvalid),  .bready  (dec_dma_bready),
                    .arvalid (dec_dma_arvalid), .arready (dec_dma_arready), .arid    (dec_dma_arid),    .araddr  (dec_dma_araddr),
                    .arlen   (dec_dma_arlen),   .arsize  (dec_dma_arsize),  .arburst (dec_dma_arburst), .arlock  (dec_dma_arlock),
                    .arcache (dec_dma_arcache), .arprot  (dec_dma_arprot),
                    .rvalid  (dec_dma_rvalid),  .rready  (dec_dma_rready),  .rlast   (dec_dma_rlast),

                    .chk_aw_valid  (chk_aw_valid), .chk_aw_accept (chk_aw_accept), .chk_aw_addr  (chk_aw_addr),
                    .chk_aw_len    (chk_aw_len),   .chk_aw_size   (chk_aw_size),   .chk_aw_burst (chk_aw_burst),
                    .chk_w_valid   (chk_w_valid),  .chk_w_accept  (chk_w_accept),  .chk_w_last   (chk_w_last),
                    .chk_ar_valid  (chk_ar_valid), .chk_ar_addr   (chk_ar_addr),   .chk_ar_len   (chk_ar_len),
                    .chk_ar_size   (chk_ar_size),  .chk_ar_burst  (chk_ar_burst),

                    .fault_timeout_w_o       (dm_fault_to_w),
                    .fault_timeout_r_o       (dm_fault_to_r),
                    .fault_dropped_valid_w_o (dm_fault_drop_w),
                    .fault_dropped_valid_r_o (dm_fault_drop_r),
                    .fault_unstable_w_o      (dm_fault_unst_w),
                    .fault_unstable_r_o      (dm_fault_unst_r),
                    .fault_4k_cross_w_o      (dm_fault_4k_w),
                    .fault_4k_cross_r_o      (dm_fault_4k_r),
                    .fault_illegal_size_w_o  (dm_fault_size_w),
                    .fault_illegal_size_r_o  (dm_fault_size_r),
                    .fault_illegal_burst_w_o (dm_fault_burst_w),
                    .fault_illegal_burst_r_o (dm_fault_burst_r),
                    .fault_wlast_timing_o    (dm_fault_wlast),
                    .fault_illegal_wstrb_o   (dm_fault_wstrb),
                    .fault_overflow_w_o      (dm_fault_ovf_w),
                    .fault_overflow_r_o      (dm_fault_ovf_r),
                    .fault_precommit_aw_o    (dm_precommit_aw),
                    .fault_precommit_w_o     (dm_precommit_w),
                    .fault_precommit_ar_o    (dm_precommit_ar)
                );
                assign wdog_dm_to_w[i] = dm_fault_to_w;
                assign wdog_dm_to_r[i] = dm_fault_to_r;
                assign wdog_dm_pr_w[i] = dm_fault_drop_w || dm_fault_unst_w || dm_fault_4k_w ||
                                         dm_fault_size_w || dm_fault_burst_w || dm_fault_wlast ||
                                         dm_fault_wstrb || dm_fault_ovf_w;
                assign wdog_dm_pr_r[i] = dm_fault_drop_r || dm_fault_unst_r || dm_fault_4k_r ||
                                         dm_fault_size_r || dm_fault_burst_r || dm_fault_ovf_r;
            end else begin : gen_no_wdog_dm
                assign wdog_dm_to_w[i] = 1'b0; assign wdog_dm_to_r[i] = 1'b0;
                assign wdog_dm_pr_w[i] = 1'b0; assign wdog_dm_pr_r[i] = 1'b0;
                assign dm_precommit_aw = 1'b0; assign dm_precommit_w  = 1'b0; assign dm_precommit_ar = 1'b0;
            end

            // -----------------------------------------------------------------
            // Watchdog: Optional SoC AXI4-Full Slave Monitor
            // -----------------------------------------------------------------
            if (ENABLE_WDOG_DMA_SLAVE) begin : gen_wdog_ds
                wire ds_fault_to_w, ds_fault_to_r, ds_fault_drop_w, ds_fault_drop_r;
                wire ds_fault_unst_w, ds_fault_unst_r, ds_fault_uns_w, ds_fault_uns_r;
                wire ds_fault_ovf_w, ds_fault_ovf_r;

                axi_watchdog_slave_monitor #(
                    .ENABLE_TIMEOUT           (1'b1),
                    .ENABLE_DROPPED_VALID     (1'b1),
                    .ENABLE_PAYLOAD_STABILITY (1'b0),
                    .ENABLE_UNSOLICITED_CHECK (1'b1),
                    .ENABLE_ID_RLAST_CHECK    (1'b0),
                    .ENABLE_EXOKAY_CHECK      (1'b0),
                    .ENABLE_OVERFLOW_CHECK    (ENABLE_WDOG_OVERFLOW),
                    .SQUASH_ON_PRECOMMIT_ERR  (1'b0),
                    .MAX_OUTSTANDING          (MAX_OUTSTANDING),
                    .WATCHDOG_LIMIT           (WATCHDOG_LIMIT),
                    .AXI_ID_WIDTH             (AXI_ID_WIDTH)
                ) inst_wdog_ds (
                    .clk_i   (clk_i), .rstn_i (rstn_i), .clear_i (dec_dma_is_dec[i]),
                    .awvalid (dma_m_awvalid[i]), .awready (dma_m_awready[i]),
                    .wvalid  (dma_m_wvalid[i]),  .wready  (dma_m_wready[i]),  .wlast (dma_m_wlast[i]),
                    .bvalid  (dma_m_bvalid[i]),  .bready  (dma_m_bready[i]),  .bid   (dma_m_bid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]), .bresp (dma_m_bresp[i*2 +: 2]),
                    .arvalid (dma_m_arvalid[i]), .arready (dma_m_arready[i]),
                    .rvalid  (dma_m_rvalid[i]),  .rready  (dma_m_rready[i]),  .rlast (dma_m_rlast[i]),
                    .rid     (dma_m_rid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]),     .rdata (dma_m_rdata[i*32 +: 32]), .rresp (dma_m_rresp[i*2 +: 2]),

                    .chk_aw_accept (1'b0), .chk_aw_id ({AXI_ID_WIDTH{1'b0}}),
                    .chk_ar_accept (1'b0), .chk_ar_id ({AXI_ID_WIDTH{1'b0}}), .chk_ar_len (8'd0),
                    .chk_b_valid   (1'b0), .chk_b_accept (1'b0), .chk_b_id ({AXI_ID_WIDTH{1'b0}}),
                    .chk_r_valid   (1'b0), .chk_r_accept (1'b0), .chk_r_id ({AXI_ID_WIDTH{1'b0}}), .chk_r_last (1'b0),

                    .fault_timeout_w_o       (ds_fault_to_w),
                    .fault_timeout_r_o       (ds_fault_to_r),
                    .fault_dropped_valid_w_o (ds_fault_drop_w),
                    .fault_dropped_valid_r_o (ds_fault_drop_r),
                    .fault_unstable_w_o      (ds_fault_unst_w),
                    .fault_unstable_r_o      (ds_fault_unst_r),
                    .fault_unsolicited_w_o   (ds_fault_uns_w),
                    .fault_unsolicited_r_o   (ds_fault_uns_r),
                    .fault_illegal_resp_w_o  (),
                    .fault_illegal_resp_r_o  (),
                    .fault_overflow_w_o      (ds_fault_ovf_w),
                    .fault_overflow_r_o      (ds_fault_ovf_r),
                    .fault_bid_o             (),
                    .fault_rid_o             (),
                    .fault_rlast_o           (),
                    .fault_precommit_b_o     (),
                    .fault_precommit_r_o     ()
                );
                assign wdog_ds_to_w[i] = ds_fault_to_w;
                assign wdog_ds_to_r[i] = ds_fault_to_r;
                assign wdog_ds_pr_w[i] = ds_fault_drop_w || ds_fault_unst_w || ds_fault_uns_w || ds_fault_ovf_w;
                assign wdog_ds_pr_r[i] = ds_fault_drop_r || ds_fault_unst_r || ds_fault_uns_r || ds_fault_ovf_r;
            end else begin : gen_no_wdog_ds
                assign wdog_ds_to_w[i] = 1'b0; assign wdog_ds_to_r[i] = 1'b0;
                assign wdog_ds_pr_w[i] = 1'b0; assign wdog_ds_pr_r[i] = 1'b0;
            end

            // -----------------------------------------------------------------
            // Optional Protocol Switch Bridges (Default Disabled)
            // -----------------------------------------------------------------
            if (ENABLE_BRIDGE_CTRL) begin : gen_bridge_ctrl
                bridge_soc_to_fabric_slave bridge_ctrl_inst (
                    .clk           (clk_i),
                    .resetn        (rstn_i),
                    .cfg_wb_enable (slot_wb_s_en[i]),

                    .soc_awaddr    (dec_ctrl_awaddr), .soc_awprot  (dec_ctrl_awprot), .soc_awvalid (dec_ctrl_awvalid), .soc_awready (dec_ctrl_awready),
                    .soc_wdata     (dec_ctrl_wdata),  .soc_wstrb   (dec_ctrl_wstrb),  .soc_wvalid  (dec_ctrl_wvalid),  .soc_wready  (dec_ctrl_wready),
                    .soc_bresp     (dec_ctrl_bresp),  .soc_bvalid  (dec_ctrl_bvalid), .soc_bready  (dec_ctrl_bready),
                    .soc_araddr    (dec_ctrl_araddr), .soc_arprot  (dec_ctrl_arprot), .soc_arvalid (dec_ctrl_arvalid), .soc_arready (dec_ctrl_arready),
                    .soc_rdata     (dec_ctrl_rdata),  .soc_rresp   (dec_ctrl_rresp),  .soc_rvalid  (dec_ctrl_rvalid),  .soc_rready  (dec_ctrl_rready),

                    .fab_awaddr    (ctrl_m_awaddr[i*32 +: 32]), .fab_awprot  (ctrl_m_awprot[i*3 +: 3]), .fab_awvalid (ctrl_m_awvalid[i]), .fab_awready (ctrl_m_awready[i]),
                    .fab_wdata     (ctrl_m_wdata[i*32 +: 32]),  .fab_wstrb   (ctrl_m_wstrb[i*4 +: 4]),  .fab_wvalid  (ctrl_m_wvalid[i]),  .fab_wready  (ctrl_m_wready[i]),
                    .fab_bresp     (ctrl_m_bresp[i*2 +: 2]),    .fab_bvalid  (ctrl_m_bvalid[i]),        .fab_bready  (ctrl_m_bready[i]),
                    .fab_araddr    (ctrl_m_araddr[i*32 +: 32]), .fab_arprot  (ctrl_m_arprot[i*3 +: 3]), .fab_arvalid (ctrl_m_arvalid[i]), .fab_arready (ctrl_m_arready[i]),
                    .fab_rdata     (ctrl_m_rdata[i*32 +: 32]),  .fab_rresp   (ctrl_m_rresp[i*2 +: 2]),  .fab_rvalid  (ctrl_m_rvalid[i]),  .fab_rready  (ctrl_m_rready[i])
                );
            end else begin : gen_bypass_bridge_ctrl
                assign ctrl_m_awaddr[i*32 +: 32] = dec_ctrl_awaddr; assign ctrl_m_awprot[i*3 +: 3] = dec_ctrl_awprot; assign ctrl_m_awvalid[i] = dec_ctrl_awvalid; assign dec_ctrl_awready = ctrl_m_awready[i];
                assign ctrl_m_wdata[i*32 +: 32]  = dec_ctrl_wdata;  assign ctrl_m_wstrb[i*4 +: 4]  = dec_ctrl_wstrb;  assign ctrl_m_wvalid[i]  = dec_ctrl_wvalid;  assign dec_ctrl_wready  = ctrl_m_wready[i];
                assign dec_ctrl_bresp            = ctrl_m_bresp[i*2 +: 2]; assign dec_ctrl_bvalid  = ctrl_m_bvalid[i]; assign ctrl_m_bready[i]  = dec_ctrl_bready;
                assign ctrl_m_araddr[i*32 +: 32] = dec_ctrl_araddr; assign ctrl_m_arprot[i*3 +: 3] = dec_ctrl_arprot; assign ctrl_m_arvalid[i] = dec_ctrl_arvalid; assign dec_ctrl_arready = ctrl_m_arready[i];
                assign dec_ctrl_rdata            = ctrl_m_rdata[i*32 +: 32]; assign dec_ctrl_rresp = ctrl_m_rresp[i*2 +: 2]; assign dec_ctrl_rvalid = ctrl_m_rvalid[i]; assign ctrl_m_rready[i] = dec_ctrl_rready;
            end

            if (ENABLE_BRIDGE_DMA) begin : gen_bridge_dma
                bridge_fabric_master_to_soc #(
                    .AXI_ID_WIDTH    (AXI_ID_WIDTH),
                    .MAX_OUTSTANDING (MAX_OUTSTANDING)
                ) bridge_dma_inst (
                    .clk           (clk_i),
                    .resetn        (rstn_i),
                    .cfg_wb_enable (slot_wb_m_en[i]),

                    .fab_awid    (dma_s_awid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]), .fab_awaddr  (dma_s_awaddr[i*32 +: 32]), .fab_awlen   (dma_s_awlen[i*8 +: 8]),   .fab_awsize  (dma_s_awsize[i*3 +: 3]),
                    .fab_awburst (dma_s_awburst[i*2 +: 2]),                    .fab_awlock  (dma_s_awlock[i]),          .fab_awcache (dma_s_awcache[i*4 +: 4]), .fab_awprot  (slot_dma_awprot_o[i*3 +: 3]),
                    .fab_awvalid (dma_s_awvalid[i]),                           .fab_awready (dma_s_awready[i]),
                    .fab_wdata   (dma_s_wdata[i*32 +: 32]),                    .fab_wstrb   (dma_s_wstrb[i*4 +: 4]),    .fab_wlast   (dma_s_wlast[i]),          .fab_wvalid  (dma_s_wvalid[i]), .fab_wready (dma_s_wready[i]),
                    .fab_bid     (dma_s_bid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]),  .fab_bresp   (dma_s_bresp[i*2 +: 2]),    .fab_bvalid  (dma_s_bvalid[i]),         .fab_bready  (dma_s_bready[i]),
                    .fab_arid    (dma_s_arid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]), .fab_araddr  (dma_s_araddr[i*32 +: 32]), .fab_arlen   (dma_s_arlen[i*8 +: 8]),   .fab_arsize  (dma_s_arsize[i*3 +: 3]),
                    .fab_arburst (dma_s_arburst[i*2 +: 2]),                    .fab_arlock  (dma_s_arlock[i]),          .fab_arcache (dma_s_arcache[i*4 +: 4]), .fab_arprot  (slot_dma_arprot_o[i*3 +: 3]),
                    .fab_arvalid (dma_s_arvalid[i]),                           .fab_arready (dma_s_arready[i]),
                    .fab_rid     (dma_s_rid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]),  .fab_rdata   (dma_s_rdata[i*32 +: 32]),  .fab_rresp   (dma_s_rresp[i*2 +: 2]),   .fab_rlast   (dma_s_rlast[i]), .fab_rvalid (dma_s_rvalid[i]), .fab_rready (dma_s_rready[i]),

                    .soc_awid    (dec_dma_awid),    .soc_awaddr  (dec_dma_awaddr),  .soc_awlen   (dec_dma_awlen),   .soc_awsize  (dec_dma_awsize),
                    .soc_awburst (dec_dma_awburst), .soc_awlock  (dec_dma_awlock),  .soc_awcache (dec_dma_awcache), .soc_awprot  (dec_dma_awprot),
                    .soc_awvalid (dec_dma_awvalid), .soc_awready (dec_dma_awready),
                    .soc_wdata   (dec_dma_wdata),   .soc_wstrb   (dec_dma_wstrb),   .soc_wlast   (dec_dma_wlast),   .soc_wvalid  (dec_dma_wvalid), .soc_wready (dec_dma_wready),
                    .soc_bid     (dec_dma_bid),     .soc_bresp   (dec_dma_bresp),   .soc_bvalid  (dec_dma_bvalid),  .soc_bready  (dec_dma_bready),
                    .soc_arid    (dec_dma_arid),    .soc_araddr  (dec_dma_araddr),  .soc_arlen   (dec_dma_arlen),   .soc_arsize  (dec_dma_arsize),
                    .soc_arburst (dec_dma_arburst), .soc_arlock  (dec_dma_arlock),  .soc_arcache (dec_dma_arcache), .soc_arprot  (dec_dma_arprot),
                    .soc_arvalid (dec_dma_arvalid), .soc_arready (dec_dma_arready),
                    .soc_rid     (dec_dma_rid),     .soc_rdata   (dec_dma_rdata),   .soc_rresp   (dec_dma_rresp),   .soc_rlast   (dec_dma_rlast),  .soc_rvalid (dec_dma_rvalid), .soc_rready (dec_dma_rready)
                );
            end else begin : gen_bypass_bridge_dma
                assign dec_dma_awid    = dma_s_awid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]; assign dec_dma_awaddr  = dma_s_awaddr[i*32 +: 32];
                assign dec_dma_awlen   = dma_s_awlen[i*8 +: 8];                      assign dec_dma_awsize  = dma_s_awsize[i*3 +: 3];
                assign dec_dma_awburst = dma_s_awburst[i*2 +: 2];                    assign dec_dma_awlock  = dma_s_awlock[i];
                assign dec_dma_awcache = dma_s_awcache[i*4 +: 4];                    assign dec_dma_awprot  = slot_dma_awprot_o[i*3 +: 3];
                assign dec_dma_awvalid = dma_s_awvalid[i];                           assign dma_s_awready[i] = dec_dma_awready;
                assign dec_dma_wdata   = dma_s_wdata[i*32 +: 32];                    assign dec_dma_wstrb   = dma_s_wstrb[i*4 +: 4];
                assign dec_dma_wlast   = dma_s_wlast[i];                             assign dec_dma_wvalid  = dma_s_wvalid[i];
                assign dma_s_wready[i] = dec_dma_wready;
                assign dma_s_bid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH] = dec_dma_bid;      assign dma_s_bresp[i*2 +: 2] = dec_dma_bresp;
                assign dma_s_bvalid[i] = dec_dma_bvalid;                             assign dec_dma_bready  = dma_s_bready[i];
                assign dec_dma_arid    = dma_s_arid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH]; assign dec_dma_araddr  = dma_s_araddr[i*32 +: 32];
                assign dec_dma_arlen   = dma_s_arlen[i*8 +: 8];                      assign dec_dma_arsize  = dma_s_arsize[i*3 +: 3];
                assign dec_dma_arburst = dma_s_arburst[i*2 +: 2];                    assign dec_dma_arlock  = dma_s_arlock[i];
                assign dec_dma_arcache = dma_s_arcache[i*4 +: 4];                    assign dec_dma_arprot  = slot_dma_arprot_o[i*3 +: 3];
                assign dec_dma_arvalid = dma_s_arvalid[i];                           assign dma_s_arready[i] = dec_dma_arready;
                assign dma_s_rid[i*AXI_ID_WIDTH +: AXI_ID_WIDTH] = dec_dma_rid;      assign dma_s_rdata[i*32 +: 32] = dec_dma_rdata;
                assign dma_s_rresp[i*2 +: 2] = dec_dma_rresp;                        assign dma_s_rlast[i]    = dec_dma_rlast;
                assign dma_s_rvalid[i] = dec_dma_rvalid;                             assign dec_dma_rready  = dma_s_rready[i];
            end
        end
    endgenerate

endmodule
