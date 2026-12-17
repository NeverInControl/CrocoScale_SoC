/* ==============================================================================
   Module: efpga_manager
   Description:
     AXI4-Lite management register file, bitstream streaming port, PMP CSR bank,
     directional kill switch aggregator, and 4-state 'X'-isolated fault monitor
     for CrocoScale eFPGA slots.

   Register Map (18-bit Aperture, 0x00000 - 0x3FFFF):
     0x00000       : HW_VERSION       (RO)
     0x00004       : GLOBAL_CTRL      (RO 0: reserved for future global control)
     0x00008       : CONFIG_DATA      (WO: LE->BE bitstream word; zero-masked by WSTRB; WSTRB==0 ignored)
     0x0000C       : CONFIG_COUNT     (RO: bitstream word counter)
     0x00010       : CONFIG_STATUS    (RO: [6:5] FSM State, [4] LastSrc, [3] UartCfgd, [2] AxiCfgd, [1] UartInProg, [0] AxiInProg)
     0x00014       : CONFIG_CLR       (WO: [7] CountClr, [3] UartCfgdClr, [2] AxiCfgdClr)
     0x01000+s*4K  : SLOT_RESET       (RO 0: reserved; external reset controller owns resets)
     +0x004        : SLOT_CTRL        ([19:16] Wdog En [CM,DS,CS,DM]*,
                                       [15:10] AR/AWPROT*, [8] PMP En*,
                                       [5:4] WB M/S En*, [3] PMOD En, [2] IRQ En, [1:0] Force/Req)
                                      (* writable only while slot is decoupled)
     +0x008        : SLOT_STATUS      ([31] SoC Wdog, [30:25] CS Wdog [OVF,UNST,RESP,UNSOL,DROP,TO],
                                       [24:16] DM Wdog [OVF,UNST,WSTRB,WLAST,BURST,SIZE,4K,DROP,TO],
                                       [9:8] PMP W/R, [2:0] DMA_Act/Host_Act/Is_Dec)
     +0x00C        : FAULT_CLEAR      (WO W1C matching SLOT_STATUS fault bits [31:16], [9:8])
     +0x010/+0x014 : DEBUG_OUT/IN     (DEBUG_IN clamped to 0 while decoupled)
     +0x018..      : PMP_BASE/LIMIT   (writable only while slot is decoupled; unmapped reads 0xBAD00002)
     0x10000-1FFFF : CONFIG_DMA_WIN   (64 KB wildcarded INCR bitstream aperture)
============================================================================== */

`timescale 1ns / 1ps

module efpga_manager #(
    parameter int          NUM_SLOTS               = 1,
    parameter int          NUM_PMP_REGIONS         = 2,
    parameter logic [31:0] HW_VERSION              = 32'hFAB00001,
    parameter bit          PAGE_GRANULARITY        = 1'b1,
    parameter int          ADDR_WIDTH              = 32,

    parameter bit          ENABLE_PMP              = 1'b1,
    parameter bit          ENABLE_WDOG_CTRL_SLAVE  = 1'b1,
    parameter bit          ENABLE_WDOG_DMA_MASTER  = 1'b1,
    parameter bit          ENABLE_WDOG_CTRL_MASTER = 1'b0,
    parameter bit          ENABLE_WDOG_DMA_SLAVE   = 1'b0,
    parameter bit          ENABLE_WDOG_WSTRB       = 1'b0,
    parameter bit          ENABLE_WDOG_STABILITY   = 1'b0,
    parameter bit          ENABLE_WDOG_OVERFLOW    = 1'b0,
    parameter bit          ENABLE_BRIDGE_CTRL      = 1'b0,
    parameter bit          ENABLE_BRIDGE_DMA       = 1'b0
)(
    input  logic        clk_i,
    input  logic        rstn_i,

    // AXI4-Lite Slave Interface
    input  logic [31:0] s_axil_awaddr, input  logic [2:0]  s_axil_awprot, input  logic        s_axil_awvalid, output logic        s_axil_awready,
    input  logic [31:0] s_axil_wdata,  input  logic [3:0]  s_axil_wstrb,  input  logic        s_axil_wvalid,  output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,  output logic        s_axil_bvalid, input  logic        s_axil_bready,
    input  logic [31:0] s_axil_araddr, input  logic [2:0]  s_axil_arprot, input  logic        s_axil_arvalid, output logic        s_axil_arready,
    output logic [31:0] s_axil_rdata,  output logic [1:0]  s_axil_rresp,  output logic        s_axil_rvalid,  input  logic        s_axil_rready,

    // Global eFPGA Configuration Interface
    output logic [31:0] efpga_config_data_o,
    output logic        efpga_config_we_o,
    input  logic        efpga_config_ready_i,
    output logic        efpga_axi_cfg_clr_o,
    output logic        efpga_uart_cfg_clr_o,
    input  logic        efpga_axi_cfg_in_progress_i,
    input  logic        efpga_uart_cfg_in_progress_i,
    input  logic        efpga_axi_configured_i,
    input  logic        efpga_uart_configured_i,
    input  logic        efpga_last_cfg_src_i,
    input  logic [1:0]  efpga_cfg_fsm_state_i,

    // Per-Slot Debug & Isolation Status
    input  logic [NUM_SLOTS-1:0][31:0] slot_debug_in_i,
    output logic [NUM_SLOTS-1:0][31:0] slot_debug_out_o,

    output logic [NUM_SLOTS-1:0]       decoupler_req_o,
    output logic [NUM_SLOTS-1:0]       decoupler_force_o,
    output logic [NUM_SLOTS-1:0]       decoupler_force_m_o,
    output logic [NUM_SLOTS-1:0]       decoupler_force_s_o,
    input  logic [NUM_SLOTS-1:0]       decoupler_is_decoupled_i,
    input  logic [NUM_SLOTS-1:0]       decoupler_host_act_i,
    input  logic [NUM_SLOTS-1:0]       decoupler_dma_act_i,

    output logic [NUM_SLOTS-1:0]       slot_usr_irq_en_o,
    output logic [NUM_SLOTS-1:0]       slot_pmod_en_o,

    // Security & Protocol Fault Inputs (Clamped Automatically When Decoupled)
    // DM [8:0] : [8] OVF, [7] UNST, [6] WSTRB, [5] WLAST, [4] BURST, [3] SIZE, [2] 4K, [1] DROP, [0] TO
    // CS [5:0] : [5] OVF, [4] UNST, [3] RESP,  [2] UNSOL, [1] DROP,  [0] TO
    input  logic [NUM_SLOTS-1:0]       slot_pmp_r_violation_i,
    input  logic [NUM_SLOTS-1:0]       slot_pmp_w_violation_i,
    input  logic [NUM_SLOTS-1:0][8:0]  slot_wdog_dm_faults_i,
    input  logic [NUM_SLOTS-1:0][5:0]  slot_wdog_cs_faults_i,
    input  logic [NUM_SLOTS-1:0]       slot_wdog_cm_fault_i,
    input  logic [NUM_SLOTS-1:0]       slot_wdog_ds_fault_i,

    // PMP Configuration Outputs
    output logic [NUM_SLOTS-1:0]                                                          pmp_g_en_o,
    output logic [NUM_SLOTS-1:0][((NUM_PMP_REGIONS > 0) ? NUM_PMP_REGIONS : 1)-1:0][31:0] pmp_base_o,
    output logic [NUM_SLOTS-1:0][((NUM_PMP_REGIONS > 0) ? NUM_PMP_REGIONS : 1)-1:0][31:0] pmp_limit_o,

    // Optional Wishbone Bridge Enables (Active Only When ENABLE_BRIDGE_* = 1)
    output logic [NUM_SLOTS-1:0] wb_s_enable_o,
    output logic [NUM_SLOTS-1:0] wb_m_enable_o,

    // Fault Interrupt Output
    output logic [NUM_SLOTS-1:0] slot_fault_irq_o,

    // Host-Configured DMA Protection Levels
    output logic [NUM_SLOTS*3-1:0] slot_dma_awprot_o,
    output logic [NUM_SLOTS*3-1:0] slot_dma_arprot_o
);

    localparam bit PMP_ACTIVE = ENABLE_PMP && (NUM_PMP_REGIONS > 0);
    localparam int ADDR_SHIFT = PAGE_GRANULARITY ? 12 : 2;
    localparam int COMP_WIDTH = ADDR_WIDTH - ADDR_SHIFT;
    localparam int SLOT_IDX_W = (NUM_SLOTS > 1) ? $clog2(NUM_SLOTS) : 1;

    wire [17:0]           local_awaddr = s_axil_awaddr[17:0];
    wire [17:0]           local_araddr = s_axil_araddr[17:0];
    wire [3:0]            aw_slot_idx  = 4'((local_awaddr[15:0] - 16'h1000) >> 12);
    wire [3:0]            ar_slot_idx  = 4'((local_araddr[15:0] - 16'h1000) >> 12);
    wire [SLOT_IDX_W-1:0] aw_slot_sel  = aw_slot_idx[SLOT_IDX_W-1:0];
    wire [SLOT_IDX_W-1:0] ar_slot_sel  = ar_slot_idx[SLOT_IDX_W-1:0];

    // AXI4-Lite Slave Registers (Supports Split AW / W Arrival)
    logic        aw_cap_q, w_cap_q;
    logic [17:0] awaddr_cap_q;
    logic [31:0] wdata_cap_q;
    logic [3:0]  wstrb_cap_q;
    logic        axi_bvalid_q, axi_rvalid_q;
    logic [31:0] axi_rdata_q;

    wire cfg_tx_stall = efpga_config_we_o && !efpga_config_ready_i;

    wire aw_ready_w = !aw_cap_q && !axi_bvalid_q && !cfg_tx_stall;
    wire w_ready_w  = !w_cap_q  && !axi_bvalid_q && !cfg_tx_stall;
    wire ar_ready_w = !axi_rvalid_q;

    assign s_axil_awready = aw_ready_w;
    assign s_axil_wready  = w_ready_w;
    assign s_axil_bvalid  = axi_bvalid_q;
    assign s_axil_bresp   = 2'b00;
    assign s_axil_arready = ar_ready_w;
    assign s_axil_rvalid  = axi_rvalid_q;
    assign s_axil_rdata   = axi_rdata_q;
    assign s_axil_rresp   = 2'b00;

    wire        aw_hs = s_axil_awvalid && aw_ready_w;
    wire        w_hs  = s_axil_wvalid  && w_ready_w;
    wire        ar_hs = s_axil_arvalid && ar_ready_w;

    wire        wr_fire    = (aw_hs || aw_cap_q) && (w_hs || w_cap_q) && !axi_bvalid_q && !cfg_tx_stall;
    wire [17:0] wr_addr    = aw_cap_q ? awaddr_cap_q : local_awaddr;
    wire [31:0] wr_data    = w_cap_q  ? wdata_cap_q  : s_axil_wdata;
    wire [3:0]  wr_strb    = w_cap_q  ? wstrb_cap_q  : s_axil_wstrb;
    wire [3:0]  wr_s_idx   = 4'((wr_addr[15:0] - 16'h1000) >> 12);
    wire [SLOT_IDX_W-1:0] wr_s_sel = wr_s_idx[SLOT_IDX_W-1:0];

    wire is_config_dma_write = (wr_addr[17:16] == 2'b01);
    wire is_config_dma_read  = (local_araddr[17:16] == 2'b01);
    wire is_low_64k_write    = (wr_addr[17:16] == 2'b00);
    wire is_low_64k_read     = (local_araddr[17:16] == 2'b00);
    wire is_slot_write       = wr_fire && is_low_64k_write && (wr_addr[15:0] >= 16'h1000) && (wr_s_idx < 4'(NUM_SLOTS));
    wire [11:0] slot_wr_off  = wr_addr[11:0] & 12'hFFC;

    wire [11:0] pmp_wr_off        = slot_wr_off - 12'h018;
    wire [7:0]  pmp_wr_region_idx = pmp_wr_off[10:3];
    wire [11:0] pmp_ar_off        = (local_araddr[11:0] & 12'hFFC) - 12'h018;
    wire [7:0]  pmp_ar_region_idx = pmp_ar_off[10:3];

    // Bitstream write byte-masking and LE->BE swap (zero-fills masked lanes; ignores WSTRB == 0)
    wire        cfg_wr_any_strb = |wr_strb;
    wire [31:0] cfg_wr_be_word  = {
        wr_strb[0] ? wr_data[7:0]   : 8'h00,
        wr_strb[1] ? wr_data[15:8]  : 8'h00,
        wr_strb[2] ? wr_data[23:16] : 8'h00,
        wr_strb[3] ? wr_data[31:24] : 8'h00
    };

    // Global & Per-Slot Core Control Registers
    logic [31:0]                config_count_reg;
    logic [NUM_SLOTS-1:0]       dec_req_reg, dec_force_reg;
    logic [NUM_SLOTS-1:0]       usr_irq_en_reg, pmod_en_reg;
    logic [NUM_SLOTS-1:0][31:0] slot_debug_out_reg;
    logic [NUM_SLOTS-1:0][2:0]  dma_awprot_reg, dma_arprot_reg;

    assign slot_debug_out_o  = slot_debug_out_reg;
    assign decoupler_req_o   = dec_req_reg;
    assign slot_usr_irq_en_o = usr_irq_en_reg;
    assign slot_pmod_en_o    = pmod_en_reg;
    assign slot_dma_awprot_o = dma_awprot_reg;
    assign slot_dma_arprot_o = dma_arprot_reg;

    // 4-State 'X'-Clamping on All Fabric-Sourced Fault & Debug Inputs
    wire [NUM_SLOTS-1:0]       clean_pmp_r, clean_pmp_w;
    wire [NUM_SLOTS-1:0][8:0]  clean_dm_faults;
    wire [NUM_SLOTS-1:0][5:0]  clean_cs_faults;
    wire [NUM_SLOTS-1:0][31:0] clean_debug_in;

    generate
        for (genvar s = 0; s < NUM_SLOTS; s++) begin : gen_x_clamp
            wire slot_dec = decoupler_is_decoupled_i[s];
            assign clean_pmp_r[s]     = slot_dec ? 1'b0  : slot_pmp_r_violation_i[s];
            assign clean_pmp_w[s]     = slot_dec ? 1'b0  : slot_pmp_w_violation_i[s];
            assign clean_dm_faults[s] = slot_dec ? 9'd0  : slot_wdog_dm_faults_i[s];
            assign clean_cs_faults[s] = slot_dec ? 6'd0  : slot_wdog_cs_faults_i[s];
            assign clean_debug_in[s]  = slot_dec ? 32'd0 : slot_debug_in_i[s];
        end
    endgenerate

    // =========================================================================
    // OPTIONAL SUBSYSTEM: Physical Memory Protection (PMP)
    // =========================================================================
    wire [NUM_SLOTS-1:0] pmp_g_en_wire, pmp_r_flag_wire, pmp_w_flag_wire;

    generate
        if (PMP_ACTIVE) begin : gen_pmp
            logic [NUM_SLOTS-1:0] pmp_g_en_reg, pmp_r_flag_reg, pmp_w_flag_reg;
            logic [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][COMP_WIDTH-1:0] pmp_base_addr_reg;
            logic [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][1:0]            pmp_base_cfg_reg;
            logic [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][COMP_WIDTH-1:0] pmp_limit_addr_reg;
            logic [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][1:0]            pmp_limit_cfg_reg;

            assign pmp_g_en_wire   = pmp_g_en_reg;
            assign pmp_r_flag_wire = pmp_r_flag_reg;
            assign pmp_w_flag_wire = pmp_w_flag_reg;
            assign pmp_g_en_o      = pmp_g_en_reg;

            for (genvar s = 0; s < NUM_SLOTS; s++) begin : gen_pmp_out_slot
                for (genvar r = 0; r < NUM_PMP_REGIONS; r++) begin : gen_pmp_out_reg
                    if (PAGE_GRANULARITY) begin : gen_4k_out
                        if (ADDR_WIDTH < 32) begin : gen_pad
                            assign pmp_base_o[s][r]  = {{(32-ADDR_WIDTH){1'b0}}, pmp_base_addr_reg[s][r],  10'd0, pmp_base_cfg_reg[s][r]};
                            assign pmp_limit_o[s][r] = {{(32-ADDR_WIDTH){1'b0}}, pmp_limit_addr_reg[s][r], 10'd0, pmp_limit_cfg_reg[s][r]};
                        end else begin : gen_nopad
                            assign pmp_base_o[s][r]  = {pmp_base_addr_reg[s][r],  10'd0, pmp_base_cfg_reg[s][r]};
                            assign pmp_limit_o[s][r] = {pmp_limit_addr_reg[s][r], 10'd0, pmp_limit_cfg_reg[s][r]};
                        end
                    end else begin : gen_word_out
                        if (ADDR_WIDTH < 32) begin : gen_pad
                            assign pmp_base_o[s][r]  = {{(32-ADDR_WIDTH){1'b0}}, pmp_base_addr_reg[s][r],  pmp_base_cfg_reg[s][r]};
                            assign pmp_limit_o[s][r] = {{(32-ADDR_WIDTH){1'b0}}, pmp_limit_addr_reg[s][r], pmp_limit_cfg_reg[s][r]};
                        end else begin : gen_nopad
                            assign pmp_base_o[s][r]  = {pmp_base_addr_reg[s][r],  pmp_base_cfg_reg[s][r]};
                            assign pmp_limit_o[s][r] = {pmp_limit_addr_reg[s][r], pmp_limit_cfg_reg[s][r]};
                        end
                    end
                end
            end

            logic [31:0] pmp_w_curr_val, pmp_w_next_val;
            always_comb begin
                pmp_w_curr_val = 32'd0;
                if ((wr_s_idx < 4'(NUM_SLOTS)) && (pmp_wr_region_idx < 8'(NUM_PMP_REGIONS))) begin
                    pmp_w_curr_val = (pmp_wr_off[2] == 1'b0) ? pmp_base_o[wr_s_sel][pmp_wr_region_idx]
                                                             : pmp_limit_o[wr_s_sel][pmp_wr_region_idx];
                end
                pmp_w_next_val[7:0]   = wr_strb[0] ? wr_data[7:0]   : pmp_w_curr_val[7:0];
                pmp_w_next_val[15:8]  = wr_strb[1] ? wr_data[15:8]  : pmp_w_curr_val[15:8];
                pmp_w_next_val[23:16] = wr_strb[2] ? wr_data[23:16] : pmp_w_curr_val[23:16];
                pmp_w_next_val[31:24] = wr_strb[3] ? wr_data[31:24] : pmp_w_curr_val[31:24];
            end

            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) begin
                    pmp_g_en_reg       <= '0;
                    pmp_r_flag_reg     <= '0;
                    pmp_w_flag_reg     <= '0;
                    pmp_base_addr_reg  <= '0;
                    pmp_base_cfg_reg   <= '0;
                    pmp_limit_addr_reg <= '0;
                    pmp_limit_cfg_reg  <= '0;
                end else begin
                    for (int j = 0; j < NUM_SLOTS; j++) begin
                        if (clean_pmp_r[j]) begin
                            pmp_r_flag_reg[j] <= 1'b1;
                        end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[1] && wr_data[8]) begin
                            pmp_r_flag_reg[j] <= 1'b0;
                        end

                        if (clean_pmp_w[j]) begin
                            pmp_w_flag_reg[j] <= 1'b1;
                        end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[1] && wr_data[9]) begin
                            pmp_w_flag_reg[j] <= 1'b0;
                        end
                    end

                    if (is_slot_write && decoupler_is_decoupled_i[wr_s_sel]) begin
                        if (slot_wr_off == 12'h004) begin
                            if (wr_strb[1]) pmp_g_en_reg[wr_s_sel] <= wr_data[8];
                        end else if (slot_wr_off >= 12'h018) begin
                            if (pmp_wr_region_idx < 8'(NUM_PMP_REGIONS)) begin
                                if (pmp_wr_off[2] == 1'b0) begin
                                    pmp_base_addr_reg[wr_s_sel][pmp_wr_region_idx] <= pmp_w_next_val[ADDR_WIDTH-1 : ADDR_SHIFT];
                                    pmp_base_cfg_reg[wr_s_sel][pmp_wr_region_idx]  <= pmp_w_next_val[1:0];
                                end else begin
                                    pmp_limit_addr_reg[wr_s_sel][pmp_wr_region_idx] <= pmp_w_next_val[ADDR_WIDTH-1 : ADDR_SHIFT];
                                    pmp_limit_cfg_reg[wr_s_sel][pmp_wr_region_idx]  <= pmp_w_next_val[1:0];
                                end
                            end
                        end
                    end
                end
            end
        end else begin : gen_no_pmp
            assign pmp_g_en_wire   = '0;
            assign pmp_r_flag_wire = '0;
            assign pmp_w_flag_wire = '0;
            assign pmp_g_en_o      = '0;
            assign pmp_base_o      = '0;
            assign pmp_limit_o     = '0;
        end
    endgenerate

    // =========================================================================
    // OPTIONAL SUBSYSTEM: Watchdog & Protocol Fault Aggregation
    // Universal 16-bit SLOT_STATUS[31:16] & FAULT_CLEAR[31:16] layout;
    // disabled feature bits synthesize to 0 FFs and tie cleanly to 1'b0.
    // =========================================================================
    wire [NUM_SLOTS-1:0]      wdog_en_dm_wire, wdog_en_cs_wire, wdog_en_ds_wire, wdog_en_cm_wire;
    wire [NUM_SLOTS-1:0][5:0] wdog_dm_base_wire;
    wire [NUM_SLOTS-1:0]      wdog_dm_wstrb_wire, wdog_dm_unst_wire, wdog_dm_ovf_wire;
    wire [NUM_SLOTS-1:0][8:0] wdog_dm_flags_wire;

    wire [NUM_SLOTS-1:0][3:0] wdog_cs_base_wire;
    wire [NUM_SLOTS-1:0]      wdog_cs_unst_wire, wdog_cs_ovf_wire;
    wire [NUM_SLOTS-1:0][5:0] wdog_cs_flags_wire;

    wire [NUM_SLOTS-1:0]      wdog_soc_wire;

    generate
        for (genvar s = 0; s < NUM_SLOTS; s++) begin : gen_wdog_pack
            assign wdog_dm_flags_wire[s] = {
                wdog_dm_ovf_wire[s],
                wdog_dm_unst_wire[s],
                wdog_dm_wstrb_wire[s],
                wdog_dm_base_wire[s]
            };
            assign wdog_cs_flags_wire[s] = {
                wdog_cs_ovf_wire[s],
                wdog_cs_unst_wire[s],
                wdog_cs_base_wire[s]
            };
        end
    endgenerate

    // Fabric DMA Master Watchdog (SLOT_STATUS[24:16])
    generate
        if (ENABLE_WDOG_DMA_MASTER) begin : gen_wdog_dm
            logic [NUM_SLOTS-1:0]      wdog_en_dm_reg;
            logic [NUM_SLOTS-1:0][5:0] wdog_dm_base_reg;

            assign wdog_en_dm_wire   = wdog_en_dm_reg;
            assign wdog_dm_base_wire = wdog_dm_base_reg;

            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) begin
                    wdog_en_dm_reg   <= '1;
                    wdog_dm_base_reg <= '0;
                end else begin
                    for (int j = 0; j < NUM_SLOTS; j++) begin
                        for (int k = 0; k < 6; k++) begin
                            if (clean_dm_faults[j][k] & wdog_en_dm_reg[j]) begin
                                wdog_dm_base_reg[j][k] <= 1'b1;
                            end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[2] && wr_data[16 + k]) begin
                                wdog_dm_base_reg[j][k] <= 1'b0;
                            end
                        end
                    end

                    if (is_slot_write && (slot_wr_off == 12'h004) && wr_strb[2] && decoupler_is_decoupled_i[wr_s_sel]) begin
                        wdog_en_dm_reg[wr_s_sel] <= wr_data[16];
                    end
                end
            end

            if (ENABLE_WDOG_WSTRB) begin : gen_dm_wstrb
                logic [NUM_SLOTS-1:0] wdog_dm_wstrb_reg;
                assign wdog_dm_wstrb_wire = wdog_dm_wstrb_reg;
                always_ff @(posedge clk_i or negedge rstn_i) begin
                    if (!rstn_i) begin
                        wdog_dm_wstrb_reg <= '0;
                    end else begin
                        for (int j = 0; j < NUM_SLOTS; j++) begin
                            if (clean_dm_faults[j][6] & wdog_en_dm_reg[j]) begin
                                wdog_dm_wstrb_reg[j] <= 1'b1;
                            end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[2] && wr_data[22]) begin
                                wdog_dm_wstrb_reg[j] <= 1'b0;
                            end
                        end
                    end
                end
            end else begin : gen_no_dm_wstrb
                assign wdog_dm_wstrb_wire = '0;
            end

            if (ENABLE_WDOG_STABILITY) begin : gen_dm_unst
                logic [NUM_SLOTS-1:0] wdog_dm_unst_reg;
                assign wdog_dm_unst_wire = wdog_dm_unst_reg;
                always_ff @(posedge clk_i or negedge rstn_i) begin
                    if (!rstn_i) begin
                        wdog_dm_unst_reg <= '0;
                    end else begin
                        for (int j = 0; j < NUM_SLOTS; j++) begin
                            if (clean_dm_faults[j][7] & wdog_en_dm_reg[j]) begin
                                wdog_dm_unst_reg[j] <= 1'b1;
                            end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[2] && wr_data[23]) begin
                                wdog_dm_unst_reg[j] <= 1'b0;
                            end
                        end
                    end
                end
            end else begin : gen_no_dm_unst
                assign wdog_dm_unst_wire = '0;
            end

            if (ENABLE_WDOG_OVERFLOW) begin : gen_dm_ovf
                logic [NUM_SLOTS-1:0] wdog_dm_ovf_reg;
                assign wdog_dm_ovf_wire = wdog_dm_ovf_reg;
                always_ff @(posedge clk_i or negedge rstn_i) begin
                    if (!rstn_i) begin
                        wdog_dm_ovf_reg <= '0;
                    end else begin
                        for (int j = 0; j < NUM_SLOTS; j++) begin
                            if (clean_dm_faults[j][8] & wdog_en_dm_reg[j]) begin
                                wdog_dm_ovf_reg[j] <= 1'b1;
                            end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[3] && wr_data[24]) begin
                                wdog_dm_ovf_reg[j] <= 1'b0;
                            end
                        end
                    end
                end
            end else begin : gen_no_dm_ovf
                assign wdog_dm_ovf_wire = '0;
            end
        end else begin : gen_no_wdog_dm
            assign wdog_en_dm_wire    = '0;
            assign wdog_dm_base_wire  = '0;
            assign wdog_dm_wstrb_wire = '0;
            assign wdog_dm_unst_wire  = '0;
            assign wdog_dm_ovf_wire   = '0;
        end
    endgenerate

    // Fabric Control Slave Watchdog (SLOT_STATUS[30:25])
    generate
        if (ENABLE_WDOG_CTRL_SLAVE) begin : gen_wdog_cs
            logic [NUM_SLOTS-1:0]      wdog_en_cs_reg;
            logic [NUM_SLOTS-1:0][3:0] wdog_cs_base_reg;

            assign wdog_en_cs_wire   = wdog_en_cs_reg;
            assign wdog_cs_base_wire = wdog_cs_base_reg;

            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) begin
                    wdog_en_cs_reg   <= '1;
                    wdog_cs_base_reg <= '0;
                end else begin
                    for (int j = 0; j < NUM_SLOTS; j++) begin
                        for (int k = 0; k < 4; k++) begin
                            if (clean_cs_faults[j][k] & wdog_en_cs_reg[j]) begin
                                wdog_cs_base_reg[j][k] <= 1'b1;
                            end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[3] && wr_data[25 + k]) begin
                                wdog_cs_base_reg[j][k] <= 1'b0;
                            end
                        end
                    end

                    if (is_slot_write && (slot_wr_off == 12'h004) && wr_strb[2] && decoupler_is_decoupled_i[wr_s_sel]) begin
                        wdog_en_cs_reg[wr_s_sel] <= wr_data[17];
                    end
                end
            end

            if (ENABLE_WDOG_STABILITY) begin : gen_cs_unst
                logic [NUM_SLOTS-1:0] wdog_cs_unst_reg;
                assign wdog_cs_unst_wire = wdog_cs_unst_reg;
                always_ff @(posedge clk_i or negedge rstn_i) begin
                    if (!rstn_i) begin
                        wdog_cs_unst_reg <= '0;
                    end else begin
                        for (int j = 0; j < NUM_SLOTS; j++) begin
                            if (clean_cs_faults[j][4] & wdog_en_cs_reg[j]) begin
                                wdog_cs_unst_reg[j] <= 1'b1;
                            end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[3] && wr_data[29]) begin
                                wdog_cs_unst_reg[j] <= 1'b0;
                            end
                        end
                    end
                end
            end else begin : gen_no_cs_unst
                assign wdog_cs_unst_wire = '0;
            end

            if (ENABLE_WDOG_OVERFLOW) begin : gen_cs_ovf
                logic [NUM_SLOTS-1:0] wdog_cs_ovf_reg;
                assign wdog_cs_ovf_wire = wdog_cs_ovf_reg;
                always_ff @(posedge clk_i or negedge rstn_i) begin
                    if (!rstn_i) begin
                        wdog_cs_ovf_reg <= '0;
                    end else begin
                        for (int j = 0; j < NUM_SLOTS; j++) begin
                            if (clean_cs_faults[j][5] & wdog_en_cs_reg[j]) begin
                                wdog_cs_ovf_reg[j] <= 1'b1;
                            end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[3] && wr_data[30]) begin
                                wdog_cs_ovf_reg[j] <= 1'b0;
                            end
                        end
                    end
                end
            end else begin : gen_no_cs_ovf
                assign wdog_cs_ovf_wire = '0;
            end
        end else begin : gen_no_wdog_cs
            assign wdog_en_cs_wire   = '0;
            assign wdog_cs_base_wire = '0;
            assign wdog_cs_unst_wire = '0;
            assign wdog_cs_ovf_wire  = '0;
        end
    endgenerate

    // Optional SoC-Side Watchdog Enables & Truncated Aggregator (SLOT_STATUS[31])
    generate
        if (ENABLE_WDOG_DMA_SLAVE) begin : gen_wdog_ds
            logic [NUM_SLOTS-1:0] wdog_en_ds_reg;
            assign wdog_en_ds_wire = wdog_en_ds_reg;
            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) wdog_en_ds_reg <= '1;
                else if (is_slot_write && (slot_wr_off == 12'h004) && wr_strb[2] && decoupler_is_decoupled_i[wr_s_sel])
                    wdog_en_ds_reg[wr_s_sel] <= wr_data[18];
            end
        end else begin : gen_no_wdog_ds
            assign wdog_en_ds_wire = '0;
        end
    endgenerate

    generate
        if (ENABLE_WDOG_CTRL_MASTER) begin : gen_wdog_cm
            logic [NUM_SLOTS-1:0] wdog_en_cm_reg;
            assign wdog_en_cm_wire = wdog_en_cm_reg;
            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) wdog_en_cm_reg <= '1;
                else if (is_slot_write && (slot_wr_off == 12'h004) && wr_strb[2] && decoupler_is_decoupled_i[wr_s_sel])
                    wdog_en_cm_reg[wr_s_sel] <= wr_data[19];
            end
        end else begin : gen_no_wdog_cm
            assign wdog_en_cm_wire = '0;
        end
    endgenerate

    generate
        if (ENABLE_WDOG_CTRL_MASTER || ENABLE_WDOG_DMA_SLAVE) begin : gen_wdog_soc
            logic [NUM_SLOTS-1:0] wdog_soc_reg;
            wire  [NUM_SLOTS-1:0] raw_soc_fault;
            assign wdog_soc_wire = wdog_soc_reg;

            for (genvar j = 0; j < NUM_SLOTS; j++) begin : gen_raw_soc
                wire slot_dec = decoupler_is_decoupled_i[j];
                assign raw_soc_fault[j] = slot_dec ? 1'b0 :
                    ((slot_wdog_cm_fault_i[j] & wdog_en_cm_wire[j]) |
                     (slot_wdog_ds_fault_i[j] & wdog_en_ds_wire[j]));
            end

            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) begin
                    wdog_soc_reg <= '0;
                end else begin
                    for (int j = 0; j < NUM_SLOTS; j++) begin
                        if (raw_soc_fault[j]) begin
                            wdog_soc_reg[j] <= 1'b1;
                        end else if (is_slot_write && (wr_s_sel == SLOT_IDX_W'(j)) && (slot_wr_off == 12'h00C) && wr_strb[3] && wr_data[31]) begin
                            wdog_soc_reg[j] <= 1'b0;
                        end
                    end
                end
            end
        end else begin : gen_no_wdog_soc
            assign wdog_soc_wire = '0;
        end
    endgenerate

    // =========================================================================
    // OPTIONAL SUBSYSTEM: Wishbone Bridge Control (SLOT_CTRL[5:4], Write-Locked While Coupled)
    // =========================================================================
    wire [NUM_SLOTS-1:0] wb_s_en_wire, wb_m_en_wire;

    generate
        if (ENABLE_BRIDGE_CTRL) begin : gen_bridge_ctrl_reg
            logic [NUM_SLOTS-1:0] wb_s_en_reg;
            assign wb_s_en_wire  = wb_s_en_reg;
            assign wb_s_enable_o = wb_s_en_reg;

            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) begin
                    wb_s_en_reg <= '0;
                end else if (is_slot_write && (slot_wr_off == 12'h004) && wr_strb[0] && decoupler_is_decoupled_i[wr_s_sel]) begin
                    wb_s_en_reg[wr_s_sel] <= wr_data[4];
                end
            end
        end else begin : gen_no_bridge_ctrl_reg
            assign wb_s_en_wire  = '0;
            assign wb_s_enable_o = '0;
        end
    endgenerate

    generate
        if (ENABLE_BRIDGE_DMA) begin : gen_bridge_dma_reg
            logic [NUM_SLOTS-1:0] wb_m_en_reg;
            assign wb_m_en_wire  = wb_m_en_reg;
            assign wb_m_enable_o = wb_m_en_reg;

            always_ff @(posedge clk_i or negedge rstn_i) begin
                if (!rstn_i) begin
                    wb_m_en_reg <= '0;
                end else if (is_slot_write && (slot_wr_off == 12'h004) && wr_strb[0] && decoupler_is_decoupled_i[wr_s_sel]) begin
                    wb_m_en_reg[wr_s_sel] <= wr_data[5];
                end
            end
        end else begin : gen_no_bridge_dma_reg
            assign wb_m_en_wire  = '0;
            assign wb_m_enable_o = '0;
        end
    endgenerate

    // =========================================================================
    // Directional Kill & Fault Interrupt Aggregation (Pure Registered Fault FFs)
    // Sticky fault latches hold the decoupler forced until explicitly cleared.
    // =========================================================================
    generate
        for (genvar i = 0; i < NUM_SLOTS; i++) begin : gen_slot_outputs
            wire master_side_fault = (|wdog_dm_flags_wire[i]) |
                                     pmp_r_flag_wire[i] | pmp_w_flag_wire[i];
            wire slave_side_fault  = (|wdog_cs_flags_wire[i]);

            assign decoupler_force_m_o[i] = dec_force_reg[i] | master_side_fault | wdog_soc_wire[i];
            assign decoupler_force_s_o[i] = dec_force_reg[i] | slave_side_fault  | wdog_soc_wire[i];
            assign decoupler_force_o[i]   = decoupler_force_m_o[i] | decoupler_force_s_o[i];

            assign slot_fault_irq_o[i]    = master_side_fault | slave_side_fault | wdog_soc_wire[i];
        end
    endgenerate

    // =========================================================================
    // CORE REGISTER WRITE & BITSTREAM CONFIG ENGINE
    // =========================================================================
    always_ff @(posedge clk_i or negedge rstn_i) begin
        if (!rstn_i) begin
            aw_cap_q               <= 1'b0;
            w_cap_q                <= 1'b0;
            awaddr_cap_q           <= 18'd0;
            wdata_cap_q            <= 32'd0;
            wstrb_cap_q            <= 4'd0;
            axi_bvalid_q           <= 1'b0;
            config_count_reg       <= 32'd0;
            efpga_config_data_o    <= 32'd0;
            efpga_config_we_o      <= 1'b0;
            efpga_axi_cfg_clr_o    <= 1'b0;
            efpga_uart_cfg_clr_o   <= 1'b0;
            dec_req_reg            <= '1;
            dec_force_reg          <= '1;
            usr_irq_en_reg         <= '0;
            pmod_en_reg            <= '0;
            slot_debug_out_reg     <= '0;
            dma_awprot_reg         <= '0;
            dma_arprot_reg         <= '0;
        end else begin
            if (efpga_config_we_o && efpga_config_ready_i) begin
                efpga_config_we_o <= 1'b0;
            end
            efpga_axi_cfg_clr_o  <= 1'b0;
            efpga_uart_cfg_clr_o <= 1'b0;

            if (axi_bvalid_q && s_axil_bready) begin
                axi_bvalid_q <= 1'b0;
            end

            if (wr_fire) begin
                aw_cap_q     <= 1'b0;
                w_cap_q      <= 1'b0;
                axi_bvalid_q <= 1'b1;

                if (is_config_dma_write) begin
                    if (cfg_wr_any_strb) begin
                        config_count_reg    <= config_count_reg + 32'd1;
                        efpga_config_data_o <= cfg_wr_be_word;
                        efpga_config_we_o   <= 1'b1;
                    end
                end else if (is_low_64k_write && (wr_addr[15:0] < 16'h1000)) begin
                    case (wr_addr[11:0] & 12'hFFC)
                        12'h008: begin
                            if (cfg_wr_any_strb) begin
                                config_count_reg    <= config_count_reg + 32'd1;
                                efpga_config_data_o <= cfg_wr_be_word;
                                efpga_config_we_o   <= 1'b1;
                            end
                        end
                        12'h014: begin
                            if (wr_strb[0]) begin
                                efpga_axi_cfg_clr_o  <= wr_data[2];
                                efpga_uart_cfg_clr_o <= wr_data[3];
                                if (wr_data[7]) config_count_reg <= 32'd0;
                            end
                        end
                        default: ;
                    endcase
                end else if (is_low_64k_write && (wr_s_idx < 4'(NUM_SLOTS))) begin
                    case (slot_wr_off)
                        12'h004: begin
                            if (wr_strb[0]) begin
                                dec_req_reg[wr_s_sel]    <= wr_data[0];
                                dec_force_reg[wr_s_sel]  <= wr_data[1];
                                usr_irq_en_reg[wr_s_sel] <= wr_data[2];
                                pmod_en_reg[wr_s_sel]    <= wr_data[3];
                            end
                            if (wr_strb[1] && decoupler_is_decoupled_i[wr_s_sel]) begin
                                dma_awprot_reg[wr_s_sel] <= wr_data[12:10];
                                dma_arprot_reg[wr_s_sel] <= wr_data[15:13];
                            end
                        end
                        12'h010: begin
                            if (wr_strb[0]) slot_debug_out_reg[wr_s_sel][7:0]   <= wr_data[7:0];
                            if (wr_strb[1]) slot_debug_out_reg[wr_s_sel][15:8]  <= wr_data[15:8];
                            if (wr_strb[2]) slot_debug_out_reg[wr_s_sel][23:16] <= wr_data[23:16];
                            if (wr_strb[3]) slot_debug_out_reg[wr_s_sel][31:24] <= wr_data[31:24];
                        end
                        default: ;
                    endcase
                end
            end else begin
                if (aw_hs) begin
                    aw_cap_q     <= 1'b1;
                    awaddr_cap_q <= local_awaddr;
                end
                if (w_hs) begin
                    w_cap_q     <= 1'b1;
                    wdata_cap_q <= s_axil_wdata;
                    wstrb_cap_q <= s_axil_wstrb;
                end
            end
        end
    end

    // =========================================================================
    // AXI4-LITE READ STATE MACHINE
    // =========================================================================
    always_ff @(posedge clk_i or negedge rstn_i) begin
        if (!rstn_i) begin
            axi_rvalid_q <= 1'b0;
            axi_rdata_q  <= 32'd0;
        end else begin
            if (axi_rvalid_q && s_axil_rready) begin
                axi_rvalid_q <= 1'b0;
            end

            if (ar_hs) begin
                axi_rvalid_q <= 1'b1;

                if (is_config_dma_read) begin
                    axi_rdata_q <= 32'd0;
                end else if (is_low_64k_read && (local_araddr[15:0] < 16'h1000)) begin
                    case (local_araddr[11:0] & 12'hFFC)
                        12'h000: axi_rdata_q <= HW_VERSION;
                        12'h004: axi_rdata_q <= 32'd0;
                        12'h008: axi_rdata_q <= 32'd0;
                        12'h00C: axi_rdata_q <= config_count_reg;
                        12'h010: axi_rdata_q <= {
                            25'd0,
                            efpga_cfg_fsm_state_i,
                            efpga_last_cfg_src_i,
                            efpga_uart_configured_i,
                            efpga_axi_configured_i,
                            efpga_uart_cfg_in_progress_i,
                            efpga_axi_cfg_in_progress_i
                        };
                        12'h014: axi_rdata_q <= 32'd0;
                        default: axi_rdata_q <= 32'hBAD00000;
                    endcase
                end else if (is_low_64k_read && (ar_slot_idx < 4'(NUM_SLOTS))) begin
                    if ((local_araddr[11:0] & 12'hFFC) < 12'h018) begin
                        case (local_araddr[11:0] & 12'hFFC)
                            12'h000: axi_rdata_q <= 32'd0;
                            12'h004: axi_rdata_q <= {
                                12'd0,
                                wdog_en_cm_wire[ar_slot_sel], wdog_en_ds_wire[ar_slot_sel], wdog_en_cs_wire[ar_slot_sel], wdog_en_dm_wire[ar_slot_sel],
                                dma_arprot_reg[ar_slot_sel], dma_awprot_reg[ar_slot_sel], 1'b0, pmp_g_en_wire[ar_slot_sel],
                                2'd0, wb_m_en_wire[ar_slot_sel], wb_s_en_wire[ar_slot_sel],
                                pmod_en_reg[ar_slot_sel], usr_irq_en_reg[ar_slot_sel], dec_force_reg[ar_slot_sel], dec_req_reg[ar_slot_sel]
                            };
                            12'h008: axi_rdata_q <= {
                                wdog_soc_wire[ar_slot_sel],
                                wdog_cs_flags_wire[ar_slot_sel],
                                wdog_dm_flags_wire[ar_slot_sel],
                                6'd0, pmp_w_flag_wire[ar_slot_sel], pmp_r_flag_wire[ar_slot_sel],
                                5'd0, decoupler_dma_act_i[ar_slot_sel], decoupler_host_act_i[ar_slot_sel], decoupler_is_decoupled_i[ar_slot_sel]
                            };
                            12'h00C: axi_rdata_q <= 32'd0;
                            12'h010: axi_rdata_q <= slot_debug_out_reg[ar_slot_sel];
                            12'h014: axi_rdata_q <= clean_debug_in[ar_slot_sel];
                            default: axi_rdata_q <= 32'd0;
                        endcase
                    end else if (PMP_ACTIVE) begin
                        if (pmp_ar_region_idx < 8'(NUM_PMP_REGIONS)) begin
                            if (pmp_ar_off[2] == 1'b0) axi_rdata_q <= pmp_base_o[ar_slot_sel][pmp_ar_region_idx];
                            else                       axi_rdata_q <= pmp_limit_o[ar_slot_sel][pmp_ar_region_idx];
                        end else begin
                            axi_rdata_q <= 32'hBAD00002;
                        end
                    end else begin
                        axi_rdata_q <= 32'hBAD00002;
                    end
                end else begin
                    axi_rdata_q <= 32'hBAD00003;
                end
            end
        end
    end

endmodule
