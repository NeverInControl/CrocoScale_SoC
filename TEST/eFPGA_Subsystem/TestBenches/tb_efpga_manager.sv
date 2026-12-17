`timescale 1ns / 1ps

module tb_efpga_manager;

    localparam int          NUM_SLOTS       = 1;
    localparam int          NUM_PMP_REGIONS = 2;
    localparam logic [31:0] HW_VERSION      = 32'hFAB00001;

    logic clk;
    logic rstn;

    // Multiplexed AXI4-Lite Master Bus (addr[20] == 0 -> default DUT, addr[20] == 1 -> full-feature/no-PMP DUT)
    logic [31:0] m_axil_awaddr;
    logic [2:0]  m_axil_awprot;
    logic        m_axil_awvalid;
    wire         m_axil_awready;

    logic [31:0] m_axil_wdata;
    logic [3:0]  m_axil_wstrb;
    logic        m_axil_wvalid;
    wire         m_axil_wready;

    wire  [1:0]  m_axil_bresp;
    wire         m_axil_bvalid;
    logic        m_axil_bready;

    logic [31:0] m_axil_araddr;
    logic [2:0]  m_axil_arprot;
    logic        m_axil_arvalid;
    wire         m_axil_arready;

    wire  [31:0] m_axil_rdata;
    wire  [1:0]  m_axil_rresp;
    wire         m_axil_rvalid;
    logic        m_axil_rready;

    wire sel_wr_full = m_axil_awaddr[20];
    wire sel_rd_full = m_axil_araddr[20];

    // DUT 0 (Default Configuration: PMP=1, DM/CS=1, WSTRB=0, STAB=0, OVF=0, CM/DS=0, WB=0)
    wire         dut0_awready, dut0_wready, dut0_bvalid, dut0_arready, dut0_rvalid;
    wire  [1:0]  dut0_bresp, dut0_rresp;
    wire  [31:0] dut0_rdata;

    logic [31:0] efpga_config_data_o;
    logic        efpga_config_we_o;
    logic        efpga_config_ready_i;
    logic        efpga_axi_cfg_clr_o;
    logic        efpga_uart_cfg_clr_o;
    logic        efpga_axi_cfg_in_progress_i;
    logic        efpga_uart_cfg_in_progress_i;
    logic        efpga_axi_configured_i;
    logic        efpga_uart_configured_i;
    logic        efpga_last_cfg_src_i;
    logic [1:0]  efpga_cfg_fsm_state_i;

    logic [NUM_SLOTS-1:0][31:0] slot_debug_in_i;
    logic [NUM_SLOTS-1:0][31:0] slot_debug_out_o;
    logic [NUM_SLOTS-1:0]       decoupler_req_o;
    logic [NUM_SLOTS-1:0]       decoupler_force_o;
    logic [NUM_SLOTS-1:0]       decoupler_force_m_o;
    logic [NUM_SLOTS-1:0]       decoupler_force_s_o;
    logic [NUM_SLOTS-1:0]       decoupler_is_decoupled_i;
    logic [NUM_SLOTS-1:0]       decoupler_host_act_i;
    logic [NUM_SLOTS-1:0]       decoupler_dma_act_i;
    logic [NUM_SLOTS-1:0]       slot_usr_irq_en_o;
    logic [NUM_SLOTS-1:0]       slot_pmod_en_o;
    logic [NUM_SLOTS-1:0]       slot_pmp_r_violation_i;
    logic [NUM_SLOTS-1:0]       slot_pmp_w_violation_i;
    logic [NUM_SLOTS-1:0][8:0]  slot_wdog_dm_faults_i;
    logic [NUM_SLOTS-1:0][5:0]  slot_wdog_cs_faults_i;
    logic [NUM_SLOTS-1:0]       slot_wdog_cm_fault_i;
    logic [NUM_SLOTS-1:0]       slot_wdog_ds_fault_i;
    logic [NUM_SLOTS-1:0]                            pmp_g_en_o;
    logic [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][31:0] pmp_base_o;
    logic [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][31:0] pmp_limit_o;
    logic [NUM_SLOTS-1:0]       wb_s_enable_o;
    logic [NUM_SLOTS-1:0]       wb_m_enable_o;
    logic [NUM_SLOTS-1:0]       slot_fault_irq_o;
    logic [NUM_SLOTS*3-1:0]     slot_dma_awprot_o;
    logic [NUM_SLOTS*3-1:0]     slot_dma_arprot_o;

    // DUT 1 (Full Optional Watchdogs + WB Bridges Enabled, ENABLE_PMP=0)
    wire         dut1_awready, dut1_wready, dut1_bvalid, dut1_arready, dut1_rvalid;
    wire  [1:0]  dut1_bresp, dut1_rresp;
    wire  [31:0] dut1_rdata;
    wire  [NUM_SLOTS-1:0] dut1_force_m_o, dut1_force_s_o, dut1_fault_irq_o;
    wire  [NUM_SLOTS-1:0] dut1_wb_s_en_o, dut1_wb_m_en_o;

    logic wr_full_latched, rd_full_latched;
    always_ff @(posedge clk or negedge rstn) begin
        if (!rstn) begin
            wr_full_latched <= 1'b0;
            rd_full_latched <= 1'b0;
        end else begin
            if (m_axil_awvalid && m_axil_awready) wr_full_latched <= sel_wr_full;
            if (m_axil_arvalid && m_axil_arready) rd_full_latched <= sel_rd_full;
        end
    end

    assign m_axil_awready = sel_wr_full ? dut1_awready : dut0_awready;
    assign m_axil_wready  = sel_wr_full ? dut1_wready  : dut0_wready;
    assign m_axil_bvalid  = wr_full_latched ? dut1_bvalid : dut0_bvalid;
    assign m_axil_bresp   = wr_full_latched ? dut1_bresp  : dut0_bresp;
    assign m_axil_arready = sel_rd_full ? dut1_arready : dut0_arready;
    assign m_axil_rvalid  = rd_full_latched ? dut1_rvalid : dut0_rvalid;
    assign m_axil_rdata   = rd_full_latched ? dut1_rdata  : dut0_rdata;
    assign m_axil_rresp   = rd_full_latched ? dut1_rresp  : dut0_rresp;

    always #5 clk = ~clk;

    efpga_manager #(
        .NUM_SLOTS               (NUM_SLOTS),
        .NUM_PMP_REGIONS         (NUM_PMP_REGIONS),
        .HW_VERSION              (HW_VERSION),
        .PAGE_GRANULARITY        (1'b1),
        .ADDR_WIDTH              (32),
        .ENABLE_PMP              (1'b1),
        .ENABLE_WDOG_CTRL_SLAVE  (1'b1),
        .ENABLE_WDOG_DMA_MASTER  (1'b1),
        .ENABLE_WDOG_CTRL_MASTER (1'b0),
        .ENABLE_WDOG_DMA_SLAVE   (1'b0),
        .ENABLE_WDOG_WSTRB       (1'b0),
        .ENABLE_WDOG_STABILITY   (1'b0),
        .ENABLE_WDOG_OVERFLOW    (1'b0),
        .ENABLE_BRIDGE_CTRL      (1'b0),
        .ENABLE_BRIDGE_DMA       (1'b0)
    ) dut (
        .clk_i                        (clk),
        .rstn_i                       (rstn),
        .s_axil_awaddr                (m_axil_awaddr),
        .s_axil_awprot                (m_axil_awprot),
        .s_axil_awvalid               (m_axil_awvalid && !sel_wr_full),
        .s_axil_awready               (dut0_awready),
        .s_axil_wdata                 (m_axil_wdata),
        .s_axil_wstrb                 (m_axil_wstrb),
        .s_axil_wvalid                (m_axil_wvalid && !sel_wr_full),
        .s_axil_wready                (dut0_wready),
        .s_axil_bresp                 (dut0_bresp),
        .s_axil_bvalid                (dut0_bvalid),
        .s_axil_bready                (m_axil_bready && !wr_full_latched),
        .s_axil_araddr                (m_axil_araddr),
        .s_axil_arprot                (m_axil_arprot),
        .s_axil_arvalid               (m_axil_arvalid && !sel_rd_full),
        .s_axil_arready               (dut0_arready),
        .s_axil_rdata                 (dut0_rdata),
        .s_axil_rresp                 (dut0_rresp),
        .s_axil_rvalid                (dut0_rvalid),
        .s_axil_rready                (m_axil_rready && !rd_full_latched),
        .efpga_config_data_o          (efpga_config_data_o),
        .efpga_config_we_o            (efpga_config_we_o),
        .efpga_config_ready_i         (efpga_config_ready_i),
        .efpga_axi_cfg_clr_o          (efpga_axi_cfg_clr_o),
        .efpga_uart_cfg_clr_o         (efpga_uart_cfg_clr_o),
        .efpga_axi_cfg_in_progress_i  (efpga_axi_cfg_in_progress_i),
        .efpga_uart_cfg_in_progress_i (efpga_uart_cfg_in_progress_i),
        .efpga_axi_configured_i       (efpga_axi_configured_i),
        .efpga_uart_configured_i      (efpga_uart_configured_i),
        .efpga_last_cfg_src_i         (efpga_last_cfg_src_i),
        .efpga_cfg_fsm_state_i        (efpga_cfg_fsm_state_i),
        .slot_debug_in_i              (slot_debug_in_i),
        .slot_debug_out_o             (slot_debug_out_o),
        .decoupler_req_o              (decoupler_req_o),
        .decoupler_force_o            (decoupler_force_o),
        .decoupler_force_m_o          (decoupler_force_m_o),
        .decoupler_force_s_o          (decoupler_force_s_o),
        .decoupler_is_decoupled_i     (decoupler_is_decoupled_i),
        .decoupler_host_act_i         (decoupler_host_act_i),
        .decoupler_dma_act_i          (decoupler_dma_act_i),
        .slot_usr_irq_en_o            (slot_usr_irq_en_o),
        .slot_pmod_en_o               (slot_pmod_en_o),
        .slot_pmp_r_violation_i       (slot_pmp_r_violation_i),
        .slot_pmp_w_violation_i       (slot_pmp_w_violation_i),
        .slot_wdog_dm_faults_i        (slot_wdog_dm_faults_i),
        .slot_wdog_cs_faults_i        (slot_wdog_cs_faults_i),
        .slot_wdog_cm_fault_i         (slot_wdog_cm_fault_i),
        .slot_wdog_ds_fault_i         (slot_wdog_ds_fault_i),
        .pmp_g_en_o                   (pmp_g_en_o),
        .pmp_base_o                   (pmp_base_o),
        .pmp_limit_o                  (pmp_limit_o),
        .wb_s_enable_o                (wb_s_enable_o),
        .wb_m_enable_o                (wb_m_enable_o),
        .slot_fault_irq_o             (slot_fault_irq_o),
        .slot_dma_awprot_o            (slot_dma_awprot_o),
        .slot_dma_arprot_o            (slot_dma_arprot_o)
    );

    efpga_manager #(
        .NUM_SLOTS               (NUM_SLOTS),
        .NUM_PMP_REGIONS         (NUM_PMP_REGIONS),
        .HW_VERSION              (HW_VERSION),
        .PAGE_GRANULARITY        (1'b1),
        .ADDR_WIDTH              (32),
        .ENABLE_PMP              (1'b0),
        .ENABLE_WDOG_CTRL_SLAVE  (1'b1),
        .ENABLE_WDOG_DMA_MASTER  (1'b1),
        .ENABLE_WDOG_CTRL_MASTER (1'b1),
        .ENABLE_WDOG_DMA_SLAVE   (1'b1),
        .ENABLE_WDOG_WSTRB       (1'b1),
        .ENABLE_WDOG_STABILITY   (1'b1),
        .ENABLE_WDOG_OVERFLOW    (1'b1),
        .ENABLE_BRIDGE_CTRL      (1'b1),
        .ENABLE_BRIDGE_DMA       (1'b1)
    ) dut_full (
        .clk_i                        (clk),
        .rstn_i                       (rstn),
        .s_axil_awaddr                (m_axil_awaddr),
        .s_axil_awprot                (m_axil_awprot),
        .s_axil_awvalid               (m_axil_awvalid && sel_wr_full),
        .s_axil_awready               (dut1_awready),
        .s_axil_wdata                 (m_axil_wdata),
        .s_axil_wstrb                 (m_axil_wstrb),
        .s_axil_wvalid                (m_axil_wvalid && sel_wr_full),
        .s_axil_wready                (dut1_wready),
        .s_axil_bresp                 (dut1_bresp),
        .s_axil_bvalid                (dut1_bvalid),
        .s_axil_bready                (m_axil_bready && wr_full_latched),
        .s_axil_araddr                (m_axil_araddr),
        .s_axil_arprot                (m_axil_arprot),
        .s_axil_arvalid               (m_axil_arvalid && sel_rd_full),
        .s_axil_arready               (dut1_arready),
        .s_axil_rdata                 (dut1_rdata),
        .s_axil_rresp                 (dut1_rresp),
        .s_axil_rvalid                (dut1_rvalid),
        .s_axil_rready                (m_axil_rready && rd_full_latched),
        .efpga_config_data_o          (),
        .efpga_config_we_o            (),
        .efpga_config_ready_i         (1'b1),
        .efpga_axi_cfg_clr_o          (),
        .efpga_uart_cfg_clr_o         (),
        .efpga_axi_cfg_in_progress_i  (1'b0),
        .efpga_uart_cfg_in_progress_i (1'b0),
        .efpga_axi_configured_i       (1'b0),
        .efpga_uart_configured_i      (1'b0),
        .efpga_last_cfg_src_i         (1'b0),
        .efpga_cfg_fsm_state_i        (2'd0),
        .slot_debug_in_i              (slot_debug_in_i),
        .slot_debug_out_o             (),
        .decoupler_req_o              (),
        .decoupler_force_o            (),
        .decoupler_force_m_o          (dut1_force_m_o),
        .decoupler_force_s_o          (dut1_force_s_o),
        .decoupler_is_decoupled_i     (decoupler_is_decoupled_i),
        .decoupler_host_act_i         (decoupler_host_act_i),
        .decoupler_dma_act_i          (decoupler_dma_act_i),
        .slot_usr_irq_en_o            (),
        .slot_pmod_en_o               (),
        .slot_pmp_r_violation_i       (slot_pmp_r_violation_i),
        .slot_pmp_w_violation_i       (slot_pmp_w_violation_i),
        .slot_wdog_dm_faults_i        (slot_wdog_dm_faults_i),
        .slot_wdog_cs_faults_i        (slot_wdog_cs_faults_i),
        .slot_wdog_cm_fault_i         (slot_wdog_cm_fault_i),
        .slot_wdog_ds_fault_i         (slot_wdog_ds_fault_i),
        .pmp_g_en_o                   (),
        .pmp_base_o                   (),
        .pmp_limit_o                  (),
        .wb_s_enable_o                (dut1_wb_s_en_o),
        .wb_m_enable_o                (dut1_wb_m_en_o),
        .slot_fault_irq_o             (dut1_fault_irq_o),
        .slot_dma_awprot_o            (),
        .slot_dma_arprot_o            ()
    );

    localparam logic [31:0] FULL_BASE = 32'h0010_0000;

    // AXI-Lite Master Tasks
    task automatic axi_write_strb(input [31:0] addr, input [31:0] data, input [3:0] strb);
        @(posedge clk);
        m_axil_awaddr  <= addr;
        m_axil_awprot  <= 3'b000;
        m_axil_awvalid <= 1'b1;
        m_axil_wdata   <= data;
        m_axil_wstrb   <= strb;
        m_axil_wvalid  <= 1'b1;
        m_axil_bready  <= 1'b1;

        fork
            begin
                wait (m_axil_awready);
                @(posedge clk);
                m_axil_awvalid <= 1'b0;
            end
            begin
                wait (m_axil_wready);
                @(posedge clk);
                m_axil_wvalid <= 1'b0;
            end
        join

        wait (m_axil_bvalid);
        @(posedge clk);
        m_axil_bready <= 1'b0;
        @(posedge clk);
    endtask

    task automatic axi_write(input [31:0] addr, input [31:0] data);
        axi_write_strb(addr, data, 4'hF);
    endtask

    task automatic axi_read(input [31:0] addr, output [31:0] data);
        @(posedge clk);
        m_axil_araddr  <= addr;
        m_axil_arprot  <= 3'b000;
        m_axil_arvalid <= 1'b1;
        m_axil_rready  <= 1'b1;

        wait (m_axil_arready);
        @(posedge clk);
        m_axil_arvalid <= 1'b0;

        wait (m_axil_rvalid);
        data = m_axil_rdata;
        @(posedge clk);
        m_axil_rready <= 1'b0;
        @(posedge clk);
    endtask

    logic [31:0] rdata;
    int errors = 0;

    initial begin
        $display("=================================================================");
        $display("Starting efpga_manager RTL Register Map Verification");
        $display("=================================================================");

        clk = 0;
        rstn = 0;
        m_axil_awaddr = 0; m_axil_awprot = 0; m_axil_awvalid = 0;
        m_axil_wdata = 0;  m_axil_wstrb = 0;  m_axil_wvalid = 0;
        m_axil_bready = 0;
        m_axil_araddr = 0; m_axil_arprot = 0; m_axil_arvalid = 0;
        m_axil_rready = 0;

        efpga_config_ready_i         = 1'b1;
        efpga_axi_cfg_in_progress_i  = 0;
        efpga_uart_cfg_in_progress_i = 0;
        efpga_axi_configured_i       = 0;
        efpga_uart_configured_i      = 0;
        efpga_last_cfg_src_i         = 0;
        efpga_cfg_fsm_state_i        = 2'd0;
        slot_debug_in_i              = 0;
        decoupler_is_decoupled_i     = 0;
        decoupler_host_act_i         = 0;
        decoupler_dma_act_i          = 0;
        slot_pmp_r_violation_i       = 0;
        slot_pmp_w_violation_i       = 0;
        slot_wdog_dm_faults_i        = '0;
        slot_wdog_cs_faults_i        = '0;
        slot_wdog_cm_fault_i         = '0;
        slot_wdog_ds_fault_i         = '0;

        #20 rstn = 1;
        #20;

        // ---------------------------------------------------------------------
        // TEST 1: HW_VERSION @ 0x0000 & Reserved GLOBAL_CTRL @ 0x0004
        // ---------------------------------------------------------------------
        axi_read(32'h0000, rdata);
        if (rdata !== 32'hFAB00001) begin
            $display("[FAIL] HW_VERSION: Expected 0xFAB00001, got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] HW_VERSION (0x0000): 0x%08X", rdata);
        end

        axi_write(32'h0004, 32'hFFFF_FFFF);
        axi_read(32'h0004, rdata);
        if (rdata !== 32'h0000_0000) begin
            $display("[FAIL] Reserved GLOBAL_CTRL (0x0004): Expected 0x00000000, got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] GLOBAL_CTRL (0x0004): Reserved RO 0");
        end

        // ---------------------------------------------------------------------
        // TEST 2: CONFIG_STATUS @ 0x0010, CONFIG_CLR @ 0x0014 & SLOT_RESET @ 0x1000
        // ---------------------------------------------------------------------
        efpga_axi_cfg_in_progress_i  = 1'b1;
        efpga_uart_cfg_in_progress_i = 1'b0;
        efpga_axi_configured_i       = 1'b1;
        efpga_uart_configured_i      = 1'b1;
        efpga_last_cfg_src_i         = 1'b1;
        efpga_cfg_fsm_state_i        = 2'd2;
        #10;
        axi_read(32'h0010, rdata);
        if (rdata !== 32'h0000_005D) begin
            $display("[FAIL] CONFIG_STATUS (0x0010): Expected 0x0000005D, got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] CONFIG_STATUS (0x0010): Hardware status bits [6:0]=0x5D reflected cleanly");
        end

        // Verify CONFIG_STATUS is read-only
        axi_write(32'h0010, 32'h0000_0000);
        axi_read(32'h0010, rdata);
        if (rdata !== 32'h0000_005D) begin
            $display("[FAIL] CONFIG_STATUS mutated on write! Got 0x%08X", rdata);
            errors++;
        end
        efpga_axi_cfg_in_progress_i = 1'b0;
        efpga_axi_configured_i      = 1'b0;
        efpga_uart_configured_i     = 1'b0;
        efpga_last_cfg_src_i        = 1'b0;
        efpga_cfg_fsm_state_i       = 2'd0;

        // Verify CONFIG_CLR @ 0x0014 pulses clear strobes for 1 cycle and reads back 0
        begin
            logic saw_axi_clr, saw_uart_clr;
            saw_axi_clr  = 1'b0;
            saw_uart_clr = 1'b0;
            fork
                axi_write(32'h0014, 32'h0000_000C);
                begin
                    repeat (8) begin
                        @(posedge clk);
                        if (efpga_axi_cfg_clr_o)  saw_axi_clr  = 1'b1;
                        if (efpga_uart_cfg_clr_o) saw_uart_clr = 1'b1;
                    end
                end
            join
            if (!saw_axi_clr || !saw_uart_clr || efpga_axi_cfg_clr_o || efpga_uart_cfg_clr_o) begin
                $display("[FAIL] CONFIG_CLR (0x0014): Clear pulses not observed cleanly! axi=%b uart=%b", saw_axi_clr, saw_uart_clr);
                errors++;
            end else begin
                $display("[PASS] CONFIG_CLR (0x0014): 1-cycle clear strobes pulsed cleanly on bits [3:2]");
            end
        end
        axi_read(32'h0014, rdata);
        if (rdata !== 32'h0000_0000) begin
            $display("[FAIL] CONFIG_CLR (0x0014) readback expected 0x00000000, got 0x%08X", rdata);
            errors++;
        end

        axi_read(32'h0018, rdata);
        if (rdata !== 32'hBAD0_0000) begin
            $display("[FAIL] Unmapped global offset 0x0018 expected 0xBAD00000, got 0x%08X", rdata);
            errors++;
        end

        // Reserved SLOT_RESET @ 0x1000
        axi_write(32'h1000, 32'h0301_001F);
        axi_read(32'h1000, rdata);
        if (rdata !== 32'h0000_0000) begin
            $display("[FAIL] SLOT_RESET (0x1000): Expected 0x00000000, got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] SLOT_RESET (0x1000): Reserved RO 0");
        end

        // ---------------------------------------------------------------------
        // TEST 3: CONFIG_DATA @ 0x0008, CONFIG_DMA_WIN & WSTRB Zero-Masking (While Coupled!)
        // ---------------------------------------------------------------------
        decoupler_is_decoupled_i[0] = 1'b0; // Explicitly coupled: live reconfig must still work
        axi_write(32'h0008, 32'hAABBCCDD);
        if (efpga_config_data_o !== 32'hDDCCBBAA) begin
            $display("[FAIL] CONFIG_DATA full write mismatch! Got 0x%08X (expected 0xDDCCBBAA)", efpga_config_data_o);
            errors++;
        end

        // WSTRB == 4'b0000 must NOT strobe config port or increment CONFIG_COUNT
        begin
            logic saw_we_zero;
            saw_we_zero = 1'b0;
            fork
                axi_write_strb(32'h0008, 32'h12345678, 4'b0000);
                begin
                    repeat (8) begin
                        @(posedge clk);
                        if (efpga_config_we_o) saw_we_zero = 1'b1;
                    end
                end
            join
            axi_read(32'h000C, rdata);
            if (saw_we_zero || efpga_config_data_o !== 32'hDDCCBBAA || rdata !== 32'd1) begin
                $display("[FAIL] CONFIG_DATA WSTRB==0 modified output/count! we=%b data=0x%08X cnt=%0d",
                         saw_we_zero, efpga_config_data_o, rdata);
                errors++;
            end else begin
                $display("[PASS] CONFIG_DATA WSTRB==0: No-op (no strobe, data & CONFIG_COUNT unchanged)");
            end
        end

        // Partial WSTRB == 4'b0101 zero-masks bytes 1 & 3 before LE->BE swap:
        // byte0=DD (en), byte1=00 (masked), byte2=BB (en), byte3=00 (masked) -> BE = 0xDD00BB00
        axi_write_strb(32'h0008, 32'hAABBCCDD, 4'b0101);
        axi_read(32'h000C, rdata);
        if (efpga_config_data_o !== 32'hDD00BB00 || rdata !== 32'd2) begin
            $display("[FAIL] CONFIG_DATA partial WSTRB=4'b0101: got data=0x%08X cnt=%0d (expected 0xDD00BB00, 2)",
                     efpga_config_data_o, rdata);
            errors++;
        end else begin
            $display("[PASS] CONFIG_DATA partial WSTRB=4'b0101: Zero-masked & swapped to 0xDD00BB00 (cnt=2)");
        end

        // CONFIG_DMA_WINDOW @ 0x10000-0x1FFFF: zero-strobe ignored, partial strobe zero-masked, full write works
        axi_write_strb(32'h10000, 32'h99887766, 4'b0000);
        axi_read(32'h000C, rdata);
        if (rdata !== 32'd2) begin
            $display("[FAIL] CONFIG_DMA_WINDOW WSTRB==0 incremented count to %0d", rdata);
            errors++;
        end
        axi_write_strb(32'h10004, 32'h01020304, 4'b1010); // byte1=03, byte3=01 -> BE = 0x00030001
        if (efpga_config_data_o !== 32'h00030001) begin
            $display("[FAIL] CONFIG_DMA_WINDOW partial WSTRB=4'b1010 got 0x%08X (expected 0x00030001)", efpga_config_data_o);
            errors++;
        end
        axi_write(32'h1FFFC, 32'hDEADCAFE);
        axi_read(32'h000C, rdata);
        if (efpga_config_data_o !== 32'hFECAADDE || rdata !== 32'd4) begin
            $display("[FAIL] CONFIG_DMA_WINDOW full write got data=0x%08X cnt=%0d", efpga_config_data_o, rdata);
            errors++;
        end else begin
            $display("[PASS] CONFIG_DMA_WINDOW (0x10000-0x1FFFF): Live coupled writes, WSTRB=0 no-op, partial zero-mask verified");
        end

        // Clear CONFIG_COUNT via CONFIG_CLR[7] @ 0x0014
        axi_write(32'h0014, 32'h0000_0080);
        axi_read(32'h000C, rdata);
        if (rdata !== 32'd0) begin
            $display("[FAIL] CONFIG_CLR[7] did not clear CONFIG_COUNT! Got %0d", rdata);
            errors++;
        end

        // ---------------------------------------------------------------------
        // TEST 4: SLOT_CTRL Decouple-Gating & Live-Writable Bits [3:0]
        // ---------------------------------------------------------------------
        // While COUPLED (decoupler_is_decoupled_i == 0):
        //   - [3:0] MUST be writable
        //   - [8] PMP_EN, [15:10] AxPROT, [19:16] WDOG_*_EN MUST drop writes!
        decoupler_is_decoupled_i[0] = 1'b0;
        axi_write(32'h1004, 32'h0000_450C); // Try to set USR_IRQ+PMOD (0xC), PMP_EN=1, AWPROT=1, ARPROT=2, WDOG_EN=0
        #10;
        axi_read(32'h1004, rdata);
        if (rdata[3:0] !== 4'hC || rdata[8] !== 1'b0 || rdata[15:10] !== 6'd0 || rdata[19:16] !== 4'b0011) begin
            $display("[FAIL] SLOT_CTRL coupled lock violated! Got 0x%08X (expected [3:0]=C, [8]=0, [15:10]=0, [19:16]=3)", rdata);
            errors++;
        end else begin
            $display("[PASS] SLOT_CTRL (0x1004): [3:0] live-writable; [8] PMP_EN, [15:10] AxPROT & [19:16] WDOG_EN locked while coupled");
        end

        // Decouple slot and verify [8] PMP_EN, [15:10] AxPROT, [19:16] WDOG_*_EN become writable
        decoupler_is_decoupled_i[0] = 1'b1;
        axi_write(32'h1004, 32'h000F_453D); // Request all bits including disabled WB/WDOG_CM/DS
        #10;
        axi_read(32'h1004, rdata);
        if (rdata !== 32'h0003_450D || pmp_g_en_o[0] !== 1'b1 ||
            slot_dma_awprot_o[2:0] !== 3'b001 || slot_dma_arprot_o[2:0] !== 3'b010) begin
            $display("[FAIL] SLOT_CTRL unlocked write mismatch! Got 0x%08X (expected 0x0003450D), aw=%b ar=%b",
                     rdata, slot_dma_awprot_o[2:0], slot_dma_arprot_o[2:0]);
            errors++;
        end else begin
            $display("[PASS] SLOT_CTRL (0x1004): PMP_EN, AxPROT & enabled WDOG_EN writable while decoupled (disabled WB/SoC read 0)");
        end

        // Clear DECOUPLE_REQ/FORCE while leaving WDOG_DM/CS_EN=1 and PMP_EN=0
        axi_write(32'h1004, 32'h0003_B800);
        #10;
        if (slot_dma_awprot_o[2:0] !== 3'b110 || slot_dma_arprot_o[2:0] !== 3'b101) begin
            $display("[FAIL] DMA PROT alternate write mismatch! AW=%b AR=%b", slot_dma_awprot_o[2:0], slot_dma_arprot_o[2:0]);
            errors++;
        end

        // ---------------------------------------------------------------------
        // TEST 5: PMP Configuration While Decoupled & Write-Lock While Coupled
        // ---------------------------------------------------------------------
        axi_write(32'h1018, 32'h0001_2003);
        axi_write(32'h101C, 32'h0002_5001);
        axi_read(32'h1018, rdata);
        if (rdata !== 32'h0001_2003 || pmp_base_o[0][0] !== 32'h0001_2003 || pmp_limit_o[0][0] !== 32'h0002_5001) begin
            $display("[FAIL] PMP Region 0 mismatch! Got 0x%08X", rdata);
            errors++;
        end
        axi_read(32'h1028, rdata);
        if (rdata !== 32'hBAD0_0002) begin
            $display("[FAIL] Unmapped PMP Region 2 expected 0xBAD00002, got 0x%08X", rdata);
            errors++;
        end

        // Re-couple and verify PMP lock
        decoupler_is_decoupled_i[0] = 1'b0;
        axi_write(32'h1018, 32'hDEAD_BEEF);
        axi_read(32'h1018, rdata);
        if (rdata !== 32'h0001_2003) begin
            $display("[FAIL] PMP write-lock violated while coupled! Got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] PMP Region 0/unmapped boundary & coupled write-lock verified");
        end

        // ---------------------------------------------------------------------
        // TEST 6: Universal 16-Bit Watchdog Faults & Directional Kill (Default DUT)
        // ---------------------------------------------------------------------
        // Verify default DM base checks [5:0] -> STATUS[21:16] latch individually & force master kill only
        for (int b = 0; b < 6; b++) begin
            slot_wdog_dm_faults_i[0] = (9'd1 << b);
            @(posedge clk); @(posedge clk);
            slot_wdog_dm_faults_i[0] = 9'd0;
            @(posedge clk);

            axi_read(32'h1008, rdata);
            if (rdata !== (32'd1 << (16 + b)) || !decoupler_force_m_o[0] || decoupler_force_s_o[0] || !slot_fault_irq_o[0]) begin
                $display("[FAIL] Default DM fault bit %0d: STATUS=0x%08X force_m=%b force_s=%b irq=%b",
                         b, rdata, decoupler_force_m_o[0], decoupler_force_s_o[0], slot_fault_irq_o[0]);
                errors++;
            end

            axi_write(32'h100C, (32'd1 << (16 + b)));
            axi_read(32'h1008, rdata);
            if (rdata !== 32'd0 || decoupler_force_m_o[0] || slot_fault_irq_o[0]) begin
                $display("[FAIL] Default DM fault bit %0d did not clear! STATUS=0x%08X", b, rdata);
                errors++;
            end
        end
        $display("[PASS] Default DM Watchdog Faults [21:16]: Individual latch, master-only force kill & W1C clear verified");

        // Disabled optional DM bits [8:6] (WSTRB, UNST, OVF) must NOT latch on default DUT
        slot_wdog_dm_faults_i[0] = 9'b111_000000;
        @(posedge clk); @(posedge clk);
        slot_wdog_dm_faults_i[0] = 9'd0;
        axi_read(32'h1008, rdata);
        if (rdata !== 32'd0 || decoupler_force_m_o[0] || slot_fault_irq_o[0]) begin
            $display("[FAIL] Disabled DM optional bits latched on default DUT! STATUS=0x%08X", rdata);
            errors++;
        end

        // Verify default CS base checks [3:0] -> STATUS[28:25] latch individually & force slave kill only
        for (int b = 0; b < 4; b++) begin
            slot_wdog_cs_faults_i[0] = (6'd1 << b);
            @(posedge clk); @(posedge clk);
            slot_wdog_cs_faults_i[0] = 6'd0;
            @(posedge clk);

            axi_read(32'h1008, rdata);
            if (rdata !== (32'd1 << (25 + b)) || decoupler_force_m_o[0] || !decoupler_force_s_o[0] || !slot_fault_irq_o[0]) begin
                $display("[FAIL] Default CS fault bit %0d: STATUS=0x%08X force_m=%b force_s=%b irq=%b",
                         b, rdata, decoupler_force_m_o[0], decoupler_force_s_o[0], slot_fault_irq_o[0]);
                errors++;
            end

            axi_write(32'h100C, (32'd1 << (25 + b)));
            axi_read(32'h1008, rdata);
            if (rdata !== 32'd0 || decoupler_force_s_o[0] || slot_fault_irq_o[0]) begin
                $display("[FAIL] Default CS fault bit %0d did not clear! STATUS=0x%08X", b, rdata);
                errors++;
            end
        end
        $display("[PASS] Default CS Watchdog Faults [28:25]: Individual latch, slave-only force kill & W1C clear verified");

        // Verify PMP R/W fault latch & W1C clear
        slot_pmp_r_violation_i[0] = 1'b1;
        @(posedge clk); @(posedge clk);
        slot_pmp_r_violation_i[0] = 1'b0;
        axi_read(32'h1008, rdata);
        if (rdata[8] !== 1'b1 || !decoupler_force_m_o[0] || decoupler_force_s_o[0] || !slot_fault_irq_o[0]) begin
            $display("[FAIL] PMP_R_FAULT latch/kill mismatch! STATUS=0x%08X", rdata);
            errors++;
        end
        axi_write(32'h100C, 32'h0000_0100);
        axi_read(32'h1008, rdata);
        if (rdata !== 32'd0 || slot_fault_irq_o[0]) begin
            $display("[FAIL] PMP_R_FAULT clear failed! STATUS=0x%08X", rdata);
            errors++;
        end

        // ---------------------------------------------------------------------
        // TEST 7: Full-Feature / No-PMP DUT (WB Bridges [5:4], Optional WDOGs [22..24, 29..31], !PMP_ACTIVE)
        // ---------------------------------------------------------------------
        // Clear any fault latches accumulated on dut_full from shared TEST 6 stimulus
        axi_write(FULL_BASE + 32'h100C, 32'hFFFF_0300);

        // Verify !PMP_ACTIVE reads on +0x018 return 0xBAD00002 uniformly
        axi_read(FULL_BASE + 32'h1018, rdata);
        if (rdata !== 32'hBAD0_0002) begin
            $display("[FAIL] !PMP_ACTIVE read @ +0x018 expected 0xBAD00002, got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] !PMP_ACTIVE (+0x018): Returns 0xBAD00002 uniformly");
        end

        // Verify WB_SLAVE_EN [4] & WB_MASTER_EN [5] are locked when coupled and writable when decoupled
        decoupler_is_decoupled_i[0] = 1'b0;
        axi_write(FULL_BASE + 32'h1004, 32'h0000_0030); // Clear dec_req/force, attempt to set WB [5:4] while coupled
        #10;
        if (dut1_wb_s_en_o[0] !== 1'b0 || dut1_wb_m_en_o[0] !== 1'b0) begin
            $display("[FAIL] WB bridge bits [5:4] mutated while coupled! s=%b m=%b", dut1_wb_s_en_o[0], dut1_wb_m_en_o[0]);
            errors++;
        end

        decoupler_is_decoupled_i[0] = 1'b1;
        axi_write(FULL_BASE + 32'h1004, 32'h000F_0030); // Write WB [5:4]=2'b11 & all WDOG enables while decoupled
        #10;
        axi_read(FULL_BASE + 32'h1004, rdata);
        if (rdata[5:4] !== 2'b11 || dut1_wb_s_en_o[0] !== 1'b1 || dut1_wb_m_en_o[0] !== 1'b1 || rdata[19:16] !== 4'hF) begin
            $display("[FAIL] Full DUT unlocked SLOT_CTRL mismatch! Got 0x%08X wb_s=%b wb_m=%b",
                     rdata, dut1_wb_s_en_o[0], dut1_wb_m_en_o[0]);
            errors++;
        end else begin
            $display("[PASS] WB Bridges (SLOT_CTRL[5:4]): Coupled write-lock & decoupled write verified");
        end

        // Verify optional DM [22..24], CS [29..30], and SoC [31] faults on full DUT (including wr_strb[3] clear on bit 24!)
        decoupler_is_decoupled_i[0] = 1'b0;
        slot_wdog_dm_faults_i[0] = 9'b111_000000; // bits [24:22]
        slot_wdog_cs_faults_i[0] = 6'b11_0000;    // bits [30:29]
        slot_wdog_cm_fault_i[0]  = 1'b1;          // bit [31]
        @(posedge clk); @(posedge clk);
        slot_wdog_dm_faults_i[0] = 9'd0;
        slot_wdog_cs_faults_i[0] = 6'd0;
        slot_wdog_cm_fault_i[0]  = 1'b0;
        @(posedge clk);

        axi_read(FULL_BASE + 32'h1008, rdata);
        if (rdata !== 32'hE1C0_0000 || !dut1_force_m_o[0] || !dut1_force_s_o[0] || !dut1_fault_irq_o[0]) begin
            $display("[FAIL] Full DUT optional faults mismatch! Got STATUS=0x%08X (expected 0xE1C00000)", rdata);
            errors++;
        end else begin
            $display("[PASS] Optional WDOG Faults (DM[24:22], CS[30:29], SoC[31]): Latched cleanly (0xE1C00000)");
        end

        // Clear byte 2 only (bits [23:22]) and verify bit [24] (byte 3!) stays latched until byte 3 clears it
        axi_write_strb(FULL_BASE + 32'h100C, 32'h00C0_0000, 4'b0100);
        axi_read(FULL_BASE + 32'h1008, rdata);
        if (rdata !== 32'hE100_0000) begin
            $display("[FAIL] Byte-2 selective clear mismatch! Got 0x%08X (expected 0xE1000000)", rdata);
            errors++;
        end

        // Clear byte 3 (bits [31, 30, 29, 24])
        axi_write_strb(FULL_BASE + 32'h100C, 32'hE100_0000, 4'b1000);
        axi_read(FULL_BASE + 32'h1008, rdata);
        if (rdata !== 32'd0 || dut1_force_m_o[0] || dut1_force_s_o[0] || dut1_fault_irq_o[0]) begin
            $display("[FAIL] Byte-3 selective clear failed! Got STATUS=0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] FAULT_CLEAR (0x100C): Byte-2 [23:16] & Byte-3 [31:24] selective W1C clears verified");
        end

        // ---------------------------------------------------------------------
        // TEST 8: DEBUG_OUT @ 0x1010 & DEBUG_IN @ 0x1014
        // ---------------------------------------------------------------------
        axi_write(32'h1010, 32'hCAFE1234);
        #10;
        slot_debug_in_i[0] = 32'h5678BEEF;
        #10;
        axi_read(32'h1014, rdata);
        if (slot_debug_out_o[0] !== 32'hCAFE1234 || rdata !== 32'h5678BEEF) begin
            $display("[FAIL] DEBUG I/O mismatch! out=0x%08X in=0x%08X", slot_debug_out_o[0], rdata);
            errors++;
        end else begin
            $display("[PASS] DEBUG_OUT (0x1010) & DEBUG_IN (0x1014) verified");
        end

        // ---------------------------------------------------------------------
        // TEST 9: Config Port Valid/Ready Backpressure & AXI-Lite Stall Control
        // ---------------------------------------------------------------------
        axi_write(32'h0014, 32'h0000_0080); // Clear CONFIG_COUNT to 0

        // Unrelated CSR writes must not stall when ready=0 and no config word is pending
        efpga_config_ready_i = 1'b0;
        @(posedge clk);
        axi_write(32'h1010, 32'h1357_2468);
        if (slot_debug_out_o[0] !== 32'h1357_2468 || efpga_config_we_o !== 1'b0) begin
            $display("[FAIL] Non-config CSR write affected by ready=0! dbg=0x%08X we=%b", slot_debug_out_o[0], efpga_config_we_o);
            errors++;
        end

        // First config write fills the output register and holds data/we steady while ready=0
        axi_write(32'h10000, 32'h1122_3344); // BE = 0x44332211
        repeat (3) begin
            @(posedge clk);
            if (!efpga_config_we_o || efpga_config_data_o !== 32'h4433_2211 ||
                m_axil_awready !== 1'b0 || m_axil_wready !== 1'b0) begin
                $display("[FAIL] Backpressure hold violated! we=%b data=0x%08X awr=%b wr=%b",
                         efpga_config_we_o, efpga_config_data_o, m_axil_awready, m_axil_wready);
                errors++;
            end
        end

        // Reads remain unblocked while a pending config write stalls write channels
        axi_read(32'h0000, rdata);
        if (rdata !== HW_VERSION || !efpga_config_we_o || efpga_config_data_o !== 32'h4433_2211) begin
            $display("[FAIL] Read during config write stall failed! rdata=0x%08X we=%b data=0x%08X",
                     rdata, efpga_config_we_o, efpga_config_data_o);
            errors++;
        end

        // Second write must stay stalled on AW/W until ready returns high, then advance cleanly
        begin
            int stall_cycles;
            stall_cycles = 0;
            fork
                axi_write(32'h10004, 32'h5566_7788); // BE = 0x88776655
                begin
                    repeat (4) begin
                        @(posedge clk);
                        if (m_axil_awvalid && !m_axil_awready && !m_axil_bvalid) stall_cycles++;
                        if (!efpga_config_we_o || efpga_config_data_o !== 32'h4433_2211) begin
                            $display("[FAIL] Held config word corrupted during AXI stall! we=%b data=0x%08X",
                                     efpga_config_we_o, efpga_config_data_o);
                            errors++;
                        end
                    end
                    efpga_config_ready_i <= 1'b1;
                end
            join
            if (stall_cycles < 3 || efpga_config_data_o !== 32'h8877_6655 || efpga_config_we_o !== 1'b0) begin
                $display("[FAIL] Post-stall handoff mismatch! stalls=%0d data=0x%08X we=%b",
                         stall_cycles, efpga_config_data_o, efpga_config_we_o);
                errors++;
            end
        end

        // Split AW-before-W arrival across a ready=0 stall
        efpga_config_ready_i = 1'b0;
        axi_write(32'h0008, 32'hAABB_CCDD); // Word 3 held in output register (BE = 0xDDCCBBAA)
        @(posedge clk);
        m_axil_awaddr  <= 32'h0008;
        m_axil_awprot  <= 3'b000;
        m_axil_awvalid <= 1'b1;
        m_axil_bready  <= 1'b1;
        repeat (3) begin
            @(posedge clk);
            if (m_axil_awready !== 1'b0) begin
                $display("[FAIL] Split AW accepted while config port stalled!");
                errors++;
            end
        end
        efpga_config_ready_i <= 1'b1;
        wait (m_axil_awready);
        @(posedge clk);
        m_axil_awvalid <= 1'b0;
        repeat (2) @(posedge clk);
        m_axil_wdata  <= 32'h0102_0304; // Word 4 (BE = 0x04030201)
        m_axil_wstrb  <= 4'hF;
        m_axil_wvalid <= 1'b1;
        wait (m_axil_wready);
        @(posedge clk);
        m_axil_wvalid <= 1'b0;
        wait (m_axil_bvalid);
        @(posedge clk);
        m_axil_bready <= 1'b0;
        @(posedge clk);

        axi_read(32'h000C, rdata);
        if (efpga_config_data_o !== 32'h0403_0201 || efpga_config_we_o !== 1'b0 || rdata !== 32'd4) begin
            $display("[FAIL] Split AW/W after backpressure mismatch! data=0x%08X we=%b cnt=%0d",
                     efpga_config_data_o, efpga_config_we_o, rdata);
            errors++;
        end else begin
            $display("[PASS] Config Valid/Ready Backpressure: Output retention, AXI stall, concurrent read & split AW/W verified");
        end

        $display("=================================================================");
        if (errors == 0) begin
            $display("ALL HARDWARE REGISTER MAP TESTS PASSED SUCCESSFULLY! (0 Errors)");
        end else begin
            $display("TEST FAILED WITH %0d ERRORS!", errors);
        end
        $display("=================================================================");
        $finish;
    end

endmodule
