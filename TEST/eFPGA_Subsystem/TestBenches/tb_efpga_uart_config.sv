asdasdasdad`timescale 1ns / 1ps

module tb_efpga_uart_config;

    localparam int NUM_SLOTS       = 1;
    localparam int NUM_PMP_REGIONS = 2;
    localparam int NUM_ROWS        = 4; // Compact 4-row frame for fast multi-baud verification

    logic clk;
    logic rst_mgr_n;
    logic rst_fab_n;

    // Manager AXI4-Lite Slave Signals
    logic [31:0] s_axil_awaddr;
    logic [2:0]  s_axil_awprot;
    logic        s_axil_awvalid;
    wire         s_axil_awready;
    logic [31:0] s_axil_wdata;
    logic [3:0]  s_axil_wstrb;
    logic        s_axil_wvalid;
    wire         s_axil_wready;
    wire  [1:0]  s_axil_bresp;
    wire         s_axil_bvalid;
    logic        s_axil_bready;
    logic [31:0] s_axil_araddr;
    logic [2:0]  s_axil_arprot;
    logic        s_axil_arvalid;
    wire         s_axil_arready;
    wire  [31:0] s_axil_rdata;
    wire  [1:0]  s_axil_rresp;
    wire         s_axil_rvalid;
    logic        s_axil_rready;

    // Manager <-> eFPGA_Config Interconnect
    wire  [31:0] efpga_config_data;
    wire         efpga_config_we;
    wire         efpga_config_ready;
    wire         efpga_axi_cfg_clr;
    wire         efpga_uart_cfg_clr;
    wire         efpga_cfg_led;
    wire         efpga_axi_cfg_in_progress;
    wire         efpga_uart_cfg_in_progress;
    wire         efpga_axi_configured;
    wire         efpga_uart_configured;
    wire         efpga_last_cfg_src;
    wire  [1:0]  efpga_cfg_fsm_state;

    // External UART Rx line & captured fabric frame outputs
    logic        uart_rx;
    wire  [31:0] cfg_write_data;
    wire         cfg_write_strobe;
    wire  [31:0] frame_addr_reg;
    wire         long_frame_strobe;
    wire  [4:0]  row_select;

    // Manager Slot Tie-Offs
    wire  [NUM_SLOTS-1:0][31:0] slot_debug_out;
    wire  [NUM_SLOTS-1:0]       decoupler_req;
    wire  [NUM_SLOTS-1:0]       decoupler_force;
    wire  [NUM_SLOTS-1:0]       decoupler_force_m;
    wire  [NUM_SLOTS-1:0]       decoupler_force_s;
    logic [NUM_SLOTS-1:0]       decoupler_is_decoupled;
    wire  [NUM_SLOTS-1:0]       slot_usr_irq_en;
    wire  [NUM_SLOTS-1:0]       slot_pmod_en;
    wire  [NUM_SLOTS-1:0]       pmp_g_en;
    wire  [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][31:0] pmp_base;
    wire  [NUM_SLOTS-1:0][NUM_PMP_REGIONS-1:0][31:0] pmp_limit;
    wire  [NUM_SLOTS-1:0]       wb_s_enable;
    wire  [NUM_SLOTS-1:0]       wb_m_enable;
    wire  [NUM_SLOTS-1:0]       slot_fault_irq;
    wire  [NUM_SLOTS*3-1:0]     slot_dma_awprot;
    wire  [NUM_SLOTS*3-1:0]     slot_dma_arprot;

    initial clk = 1'b0;
    always #5 clk = ~clk; // 100 MHz base simulation clock (10 ns period)

    efpga_manager #(
        .NUM_SLOTS               (NUM_SLOTS),
        .NUM_PMP_REGIONS         (NUM_PMP_REGIONS),
        .HW_VERSION              (32'hFAB00001),
        .PAGE_GRANULARITY        (1'b1),
        .ADDR_WIDTH              (32),
        .ENABLE_PMP              (1'b1),
        .ENABLE_WDOG_CTRL_SLAVE  (1'b1),
        .ENABLE_WDOG_DMA_MASTER  (1'b1),
        .ENABLE_WDOG_CTRL_MASTER (1'b0),
        .ENABLE_WDOG_DMA_SLAVE   (1'b0),
        .ENABLE_BRIDGE_CTRL      (1'b0),
        .ENABLE_BRIDGE_DMA       (1'b0)
    ) u_mgr (
        .clk_i                        (clk),
        .rstn_i                       (rst_mgr_n),
        .s_axil_awaddr                (s_axil_awaddr),
        .s_axil_awprot                (s_axil_awprot),
        .s_axil_awvalid               (s_axil_awvalid),
        .s_axil_awready               (s_axil_awready),
        .s_axil_wdata                 (s_axil_wdata),
        .s_axil_wstrb                 (s_axil_wstrb),
        .s_axil_wvalid                (s_axil_wvalid),
        .s_axil_wready                (s_axil_wready),
        .s_axil_bresp                 (s_axil_bresp),
        .s_axil_bvalid                (s_axil_bvalid),
        .s_axil_bready                (s_axil_bready),
        .s_axil_araddr                (s_axil_araddr),
        .s_axil_arprot                (s_axil_arprot),
        .s_axil_arvalid               (s_axil_arvalid),
        .s_axil_arready               (s_axil_arready),
        .s_axil_rdata                 (s_axil_rdata),
        .s_axil_rresp                 (s_axil_rresp),
        .s_axil_rvalid                (s_axil_rvalid),
        .s_axil_rready                (s_axil_rready),
        .efpga_config_data_o          (efpga_config_data),
        .efpga_config_we_o            (efpga_config_we),
        .efpga_config_ready_i         (efpga_config_ready),
        .efpga_axi_cfg_clr_o          (efpga_axi_cfg_clr),
        .efpga_uart_cfg_clr_o         (efpga_uart_cfg_clr),
        .efpga_axi_cfg_in_progress_i  (efpga_axi_cfg_in_progress),
        .efpga_uart_cfg_in_progress_i (efpga_uart_cfg_in_progress),
        .efpga_axi_configured_i       (efpga_axi_configured),
        .efpga_uart_configured_i      (efpga_uart_configured),
        .efpga_last_cfg_src_i         (efpga_last_cfg_src),
        .efpga_cfg_fsm_state_i        (efpga_cfg_fsm_state),
        .slot_debug_in_i              (32'd0),
        .slot_debug_out_o             (slot_debug_out),
        .decoupler_req_o              (decoupler_req),
        .decoupler_force_o            (decoupler_force),
        .decoupler_force_m_o          (decoupler_force_m),
        .decoupler_force_s_o          (decoupler_force_s),
        .decoupler_is_decoupled_i     (decoupler_is_decoupled),
        .decoupler_host_act_i         (1'b0),
        .decoupler_dma_act_i          (1'b0),
        .slot_usr_irq_en_o            (slot_usr_irq_en),
        .slot_pmod_en_o               (slot_pmod_en),
        .slot_pmp_r_violation_i       (1'b0),
        .slot_pmp_w_violation_i       (1'b0),
        .slot_wdog_dm_faults_i        (9'd0),
        .slot_wdog_cs_faults_i        (6'd0),
        .slot_wdog_cm_fault_i         (1'b0),
        .slot_wdog_ds_fault_i         (1'b0),
        .pmp_g_en_o                   (pmp_g_en),
        .pmp_base_o                   (pmp_base),
        .pmp_limit_o                  (pmp_limit),
        .wb_s_enable_o                (wb_s_enable),
        .wb_m_enable_o                (wb_m_enable),
        .slot_fault_irq_o             (slot_fault_irq),
        .slot_dma_awprot_o            (slot_dma_awprot),
        .slot_dma_arprot_o            (slot_dma_arprot)
    );

    eFPGA_Config #(
        .NumberOfRows    (NUM_ROWS),
        .RowSelectWidth  (5),
        .FrameBitsPerRow (32),
        .desync_flag     (20)
    ) u_cfg (
        .CLK                  (clk),
        .resetn               (rst_fab_n),
        .Rx                   (uart_rx),
        .SelfWriteData        (efpga_config_data),
        .SelfWriteStrobe      (efpga_config_we),
        .SelfWriteReady       (efpga_config_ready),
        .AxiCfgClr            (efpga_axi_cfg_clr),
        .UartCfgClr           (efpga_uart_cfg_clr),
        .CfgInProgressLED     (efpga_cfg_led),
        .AxiCfgInProgress     (efpga_axi_cfg_in_progress),
        .UartCfgInProgress    (efpga_uart_cfg_in_progress),
        .AxiConfigured        (efpga_axi_configured),
        .UartConfigured       (efpga_uart_configured),
        .LastCfgSrc           (efpga_last_cfg_src),
        .CfgFsmState          (efpga_cfg_fsm_state),
        .ConfigWriteData      (cfg_write_data),
        .ConfigWriteStrobe    (cfg_write_strobe),
        .FrameAddressRegister (frame_addr_reg),
        .LongFrameStrobe      (long_frame_strobe),
        .RowSelect            (row_select)
    );

    // Simple 4-row Frame_Data_Reg capture array plus strobe-stability checker
    logic [31:0] latched_frame [0:NUM_ROWS-1];
    logic [31:0] frame_shift   [0:NUM_ROWS-1];
    logic [31:0] captured_far;
    logic [31:0] frame_log_far  [0:15];
    logic [31:0] frame_log_data [0:15][0:NUM_ROWS-1];
    int          frame_log_cnt;
    logic [31:0] prev_far;
    logic [31:0] prev_shift    [0:NUM_ROWS-1];
    logic        prev_lfs;
    int          strobe_width;
    int          strobe_protocol_errors = 0;

    always_ff @(posedge clk or negedge rst_fab_n) begin
        if (!rst_fab_n) begin
            for (int r = 0; r < NUM_ROWS; r++) begin
                frame_shift[r]   <= 32'd0;
                latched_frame[r] <= 32'd0;
                prev_shift[r]    <= 32'd0;
            end
            captured_far           <= 32'd0;
            prev_far               <= 32'd0;
            frame_log_cnt          <= 0;
            strobe_width           <= 0;
        end else begin
            prev_far <= frame_addr_reg;
            for (int r = 0; r < NUM_ROWS; r++) begin
                prev_shift[r] <= frame_shift[r];
            end

            if (cfg_write_strobe && (row_select >= 5'd1) && (row_select <= 5'(NUM_ROWS))) begin
                frame_shift[row_select - 5'd1] <= cfg_write_data;
            end
            if (long_frame_strobe) begin
                strobe_width <= strobe_width + 1;
                if (frame_addr_reg !== prev_far) begin
                    $display("[FAIL] FAR changed during LongFrameStrobe! prev=0x%08X cur=0x%08X", prev_far, frame_addr_reg);
                    strobe_protocol_errors <= strobe_protocol_errors + 1;
                end
                for (int r = 0; r < NUM_ROWS; r++) begin
                    if (frame_shift[r] !== prev_shift[r]) begin
                        $display("[FAIL] FrameData row %0d changed during LongFrameStrobe!", r);
                        strobe_protocol_errors <= strobe_protocol_errors + 1;
                    end
                    latched_frame[r] <= frame_shift[r];
                end
                captured_far <= frame_addr_reg;
                if (!prev_lfs && (frame_log_cnt < 16)) begin
                    frame_log_far[frame_log_cnt] <= frame_addr_reg;
                    for (int r = 0; r < NUM_ROWS; r++) begin
                        frame_log_data[frame_log_cnt][r] <= frame_shift[r];
                    end
                    frame_log_cnt <= frame_log_cnt + 1;
                end
            end else begin
                if (prev_lfs) begin
                    if (strobe_width != 2) begin
                        $display("[FAIL] LongFrameStrobe width=%0d (expected 2 cycles)!", strobe_width);
                        strobe_protocol_errors <= strobe_protocol_errors + 1;
                    end
                    if (frame_addr_reg !== prev_far) begin
                        $display("[FAIL] FAR violated 1-cycle post-strobe hold! prev=0x%08X cur=0x%08X", prev_far, frame_addr_reg);
                        strobe_protocol_errors <= strobe_protocol_errors + 1;
                    end
                    for (int r = 0; r < NUM_ROWS; r++) begin
                        if (frame_shift[r] !== prev_shift[r]) begin
                            $display("[FAIL] FrameData row %0d violated post-strobe hold!", r);
                            strobe_protocol_errors <= strobe_protocol_errors + 1;
                        end
                    end
                end
                strobe_width <= 0;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_fab_n) begin
        if (!rst_fab_n) prev_lfs <= 1'b0;
        else            prev_lfs <= long_frame_strobe;
    end

    // Count rising edges of LongFrameStrobe
    int lfs_pulses;
    always_ff @(posedge clk or negedge rst_fab_n) begin
        if (!rst_fab_n) lfs_pulses <= 0;
        else if (long_frame_strobe && !prev_lfs) lfs_pulses <= lfs_pulses + 1;
    end

    // Helper: Convert 32-bit big-endian bitstream word to little-endian CPU AXI word
    function automatic [31:0] be_to_le(input [31:0] w);
        be_to_le = {w[7:0], w[15:8], w[23:16], w[31:24]};
    endfunction

    // AXI-Lite Master Tasks
    task automatic axi_write(input [31:0] addr, input [31:0] data);
        @(posedge clk);
        s_axil_awaddr  <= addr;
        s_axil_awprot  <= 3'b000;
        s_axil_awvalid <= 1'b1;
        s_axil_wdata   <= data;
        s_axil_wstrb   <= 4'hF;
        s_axil_wvalid  <= 1'b1;
        s_axil_bready  <= 1'b1;
        fork
            begin wait (s_axil_awready); @(posedge clk); s_axil_awvalid <= 1'b0; end
            begin wait (s_axil_wready);  @(posedge clk); s_axil_wvalid  <= 1'b0; end
        join
        wait (s_axil_bvalid);
        @(posedge clk);
        s_axil_bready <= 1'b0;
    endtask

    task automatic axi_read(input [31:0] addr, output [31:0] data);
        @(posedge clk);
        s_axil_araddr  <= addr;
        s_axil_arprot  <= 3'b000;
        s_axil_arvalid <= 1'b1;
        s_axil_rready  <= 1'b1;
        wait (s_axil_arready);
        @(posedge clk);
        s_axil_arvalid <= 1'b0;
        wait (s_axil_rvalid);
        data = s_axil_rdata;
        @(posedge clk);
        s_axil_rready <= 1'b0;
    endtask

    // 8N1 Asynchronous UART Transmitter Task (supports arbitrary fractional ns bit period!)
    task automatic uart_send_byte(input [7:0] b, input real bit_time_ns);
        uart_rx = 1'b0; // Start bit
        #(bit_time_ns);
        for (int i = 0; i < 8; i++) begin
            uart_rx = b[i];
            #(bit_time_ns);
        end
        uart_rx = 1'b1; // Stop bit
        #(bit_time_ns);
    endtask

    task automatic uart_send_word_be(input [31:0] w, input real bit_time_ns);
        uart_send_byte(w[31:24], bit_time_ns);
        uart_send_byte(w[23:16], bit_time_ns);
        uart_send_byte(w[15:8],  bit_time_ns);
        uart_send_byte(w[7:0],   bit_time_ns);
    endtask

    function automatic [7:0] nib_to_ascii(input [3:0] nib);
        if (nib < 4'd10) nib_to_ascii = 8'h30 + {4'd0, nib};
        else             nib_to_ascii = 8'h41 + {4'd0, nib - 4'd10};
    endfunction

    task automatic uart_send_word_hex(input [31:0] w, input real bit_time_ns);
        for (int n = 7; n >= 0; n--) begin
            uart_send_byte(nib_to_ascii(w[n*4 +: 4]), bit_time_ns);
        end
    endtask

    logic [31:0] rdata;
    int errors = 0;

    initial begin
        $display("=================================================================");
        $display("Starting eFPGA UART Auto-Baud & ConfigFSM Status Verification");
        $display("=================================================================");

        rst_mgr_n = 1'b0;
        rst_fab_n = 1'b0;
        uart_rx   = 1'b1;
        decoupler_is_decoupled = 1'b1;
        s_axil_awaddr = 0; s_axil_awprot = 0; s_axil_awvalid = 0;
        s_axil_wdata  = 0; s_axil_wstrb  = 0; s_axil_wvalid  = 0; s_axil_bready = 0;
        s_axil_araddr = 0; s_axil_arprot = 0; s_axil_arvalid = 0; s_axil_rready = 0;

        repeat (4) @(posedge clk);
        rst_mgr_n = 1'b1;
        rst_fab_n = 1'b1;
        repeat (4) @(posedge clk);

        // ---------------------------------------------------------------------
        // TEST 1: Cold-Reset Status & Software-Controlled Decoupler Independence
        // ---------------------------------------------------------------------
        axi_read(32'h0004, rdata);
        if (rdata !== 32'h0000_0000) begin
            $display("[FAIL] Reserved GLOBAL_CTRL (0x0004) expected 0x0, got 0x%08X", rdata);
            errors++;
        end
        axi_read(32'h0010, rdata);
        if (rdata !== 32'h0000_0000 || efpga_cfg_led !== 1'b0) begin
            $display("[FAIL] Cold-reset CONFIG_STATUS expected 0x0, got 0x%08X (LED=%b)", rdata, efpga_cfg_led);
            errors++;
        end else begin
            $display("[PASS] Cold-reset CONFIG_STATUS=0x00000000 and CfgInProgressLED=0");
        end

        // Explicitly recouple Slot 0 in software; verify active config does NOT force decoupler
        axi_write(32'h1004, 32'h0000_0000);
        decoupler_is_decoupled = 1'b0;
        @(posedge clk);
        if (decoupler_req[0] !== 1'b0 || decoupler_force[0] !== 1'b0) begin
            $display("[FAIL] Software recouple failed before config!");
            errors++;
        end

        // ---------------------------------------------------------------------
        // TEST 2: Full AXI Parallel Bitstream + Seamless LongFrameStrobe Handoff
        // ---------------------------------------------------------------------
        axi_write(32'h0008, be_to_le(32'h00AA_FF01));
        axi_write(32'h0008, be_to_le(32'hFAB0_FAB1)); // Sync word

        // While synced in SYNC_HEADER, check CONFIG_STATUS (0x0010): AXI_CFG_IN_PROGRESS=1, FSM=2'd1, LED=1
        axi_read(32'h0010, rdata);
        if (rdata[0] !== 1'b1 || rdata[1] !== 1'b0 || rdata[2] !== 1'b0 || rdata[6:5] !== 2'd1 || efpga_cfg_led !== 1'b1) begin
            $display("[FAIL] Mid-AXI SYNC_HEADER CONFIG_STATUS mismatch: 0x%08X LED=%b", rdata, efpga_cfg_led);
            errors++;
        end
        if (decoupler_req[0] !== 1'b0 || decoupler_force[0] !== 1'b0) begin
            $display("[FAIL] Decoupler was unexpectedly auto-forced during AXI config!");
            errors++;
        end else begin
            $display("[PASS] AXI SYNC_HEADER tracked (CONFIG_STATUS=0x%02X, LED=1) with decoupler kept under SW control", rdata[7:0]);
        end

        // Write Frame Address + 4 Frame Words via CONFIG_DMA_WINDOW (0x10000+)
        axi_write(32'h10000, be_to_le(32'h0000_0012)); // FAR
        axi_write(32'h10004, be_to_le(32'hCAFE_0004)); // row_index 4 -> idx 3
        axi_write(32'h10008, be_to_le(32'hCAFE_0003)); // row_index 3 -> idx 2

        // Check mid-frame WRITE_FRAME_DATA state (2'd2)
        if (efpga_cfg_fsm_state !== 2'd2 || !efpga_axi_cfg_in_progress || !efpga_cfg_led) begin
            $display("[FAIL] Expected FSM=WRITE_FRAME_DATA(2), got %0d", efpga_cfg_fsm_state);
            errors++;
        end

        axi_write(32'h1000C, be_to_le(32'hCAFE_0002)); // row_index 2 -> idx 1
        axi_write(32'h10010, be_to_le(32'hCAFE_0001)); // row_index 1 -> idx 0 (triggers frame_strobe)
        axi_write(32'h10014, be_to_le(32'h0010_0000)); // Desync word (bit 20 = 1)

        // Wait for LongFrameStrobe to finish; verify zero dead-cycle gap between in_progress and configured
        while (long_frame_strobe) begin
            if (!efpga_axi_cfg_in_progress || efpga_axi_configured) begin
                $display("[FAIL] Premature handoff while LongFrameStrobe still high! in_prog=%b cfgd=%b",
                         efpga_axi_cfg_in_progress, efpga_axi_configured);
                errors++;
            end
            @(posedge clk);
        end
        @(posedge clk);

        axi_read(32'h0010, rdata);
        if (rdata[6:0] !== 7'b00_0_0_1_0_0 || efpga_cfg_led !== 1'b0) begin
            $display("[FAIL] Post-AXI CONFIG_STATUS expected 0x04 (AXI_CONFIGURED=1), got 0x%08X LED=%b", rdata, efpga_cfg_led);
            errors++;
        end else if (captured_far !== 32'h0000_0012 ||
                     latched_frame[0] !== 32'hCAFE_0001 ||
                     latched_frame[3] !== 32'hCAFE_0004) begin
            $display("[FAIL] Latched AXI frame data mismatch! FAR=0x%08X F0=0x%08X F3=0x%08X",
                     captured_far, latched_frame[0], latched_frame[3]);
            errors++;
        end else begin
            $display("[PASS] AXI bitstream completed cleanly: AXI_CONFIGURED=1, LAST_SRC=0, frame verified");
        end

        // ---------------------------------------------------------------------
        // TEST 3: Incomplete AXI Session Detection + Short Glitch Rejection on Rx
        // ---------------------------------------------------------------------
        // Inject a 30-clock low glitch on Rx (< 72 clocks min 0x00 threshold); must be ignored
        uart_rx = 1'b0;
        repeat (30) @(posedge clk);
        uart_rx = 1'b1;
        repeat (20) @(posedge clk);
        if (efpga_uart_cfg_in_progress || efpga_uart_configured) begin
            $display("[FAIL] Short Rx glitch falsely triggered UART config!");
            errors++;
        end else begin
            $display("[PASS] Short 30-clock Rx glitch rejected cleanly by Auto-Baud filter");
        end

        // Start an incomplete AXI session (missing desync); verify AXI_CONFIGURED stays 1 while FSM shows stuck state
        axi_write(32'h0008, be_to_le(32'hFAB0_FAB1));
        axi_write(32'h0008, be_to_le(32'h0000_0099));
        axi_read(32'h0010, rdata);
        if (rdata[2] !== 1'b1 || rdata[0] !== 1'b1 || rdata[6:5] !== 2'd2) begin
            $display("[FAIL] Incomplete AXI session status mismatch: got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] Incomplete AXI session preserves AXI_CONFIGURED=1 while exposing AXI_IN_PROG=1, FSM=2");
        end

        // ---------------------------------------------------------------------
        // TEST 4: Fractional Fast Auto-Baud UART Binary Upload (137 ns/bit = 13.7 clks/bit!)
        //         + 500-Bit-Time Simulated Laptop USB Packet Pause Mid-Frame
        // ---------------------------------------------------------------------
        begin
            real t_bit_fast;
            t_bit_fast = 137.0; // Non-integer 13.7 clk/bit (models ultra-low bringup clock @ standard baud)

            // FABulous binary packet header: 00 AA FF 01
            uart_send_byte(8'h00, t_bit_fast);
            #(t_bit_fast * 15.0); // Inter-byte gap after 0x00
            uart_send_byte(8'hAA, t_bit_fast);
            uart_send_byte(8'hFF, t_bit_fast);
            uart_send_byte(8'h01, t_bit_fast); // Binary command (MSB = 0, cmd = 1)

            // Verify UART_CFG_IN_PROGRESS & LED asserted, preempting incomplete AXI session
            repeat (4) @(posedge clk);
            if (!efpga_uart_cfg_in_progress || efpga_axi_cfg_in_progress || !efpga_cfg_led) begin
                $display("[FAIL] UART binary session did not assert UartCfgInProgress/LED! uart=%b axi=%b led=%b",
                         efpga_uart_cfg_in_progress, efpga_axi_cfg_in_progress, efpga_cfg_led);
                errors++;
            end

            // Stream sync + FAR + 2 words, then pause 500 bit-times (simulating USB FTDI packet gap!)
            uart_send_word_be(32'h0000_0000, t_bit_fast); // Metadata word
            uart_send_word_be(32'hFAB0_FAB1, t_bit_fast); // Sync word
            uart_send_word_be(32'h0000_0055, t_bit_fast); // FAR
            uart_send_word_be(32'hBEEF_1004, t_bit_fast);
            uart_send_word_be(32'hBEEF_1003, t_bit_fast);

            #(t_bit_fast * 500.0); // 500 bit-times idle gap (< 8192 bit-time active timeout!)
            if (!efpga_uart_cfg_in_progress) begin
                $display("[FAIL] UART session prematurely timed out during 500-bit USB pause!");
                errors++;
            end

            uart_send_word_be(32'hBEEF_1002, t_bit_fast);
            uart_send_word_be(32'hBEEF_1001, t_bit_fast);
            uart_send_word_be(32'h0010_0000, t_bit_fast); // Desync footer

            // Wait for 32-bit-time post-desync tail to drop UartCfgInProgress cleanly
            #(t_bit_fast * 60.0);
            repeat (10) @(posedge clk);

            axi_read(32'h0010, rdata);
            if (rdata[6:0] !== 7'b00_1_1_1_0_0 || efpga_cfg_led !== 1'b0) begin
                $display("[FAIL] Post-UART Binary CONFIG_STATUS expected 0x1C (LAST=1, UART_CFGD=1, AXI_CFGD=1), got 0x%08X LED=%b",
                         rdata, efpga_cfg_led);
                errors++;
            end else if (captured_far !== 32'h0000_0055 ||
                         latched_frame[0] !== 32'hBEEF_1001 ||
                         latched_frame[3] !== 32'hBEEF_1004) begin
                $display("[FAIL] Latched UART binary frame mismatch! FAR=0x%08X F0=0x%08X F3=0x%08X",
                         captured_far, latched_frame[0], latched_frame[3]);
                errors++;
            end else begin
                $display("[PASS] Fractional 13.7-clk/bit Auto-Baud UART + 500-bit USB pause succeeded (CONFIG_STATUS=0x1C)");
            end
        end

        // ---------------------------------------------------------------------
        // TEST 5: Selective Clear via CONFIG_CLR (0x0014) + 60x Slower Auto-Baud Re-Lock
        //         (8680 ns/bit = 868 clks/bit = 115,200 baud @ 100 MHz) in ASCII-HEX Mode!
        // ---------------------------------------------------------------------
        axi_write(32'h0014, 32'h0000_0008); // Clear UART_CONFIGURED (bit 3) only
        axi_read(32'h0010, rdata);
        if (rdata[3] !== 1'b0 || rdata[2] !== 1'b1) begin
            $display("[FAIL] CONFIG_CLR[3] failed: expected UART_CFGD=0, AXI_CFGD=1, got 0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] CONFIG_CLR (0x0014[3]): Selectively cleared UART_CONFIGURED while keeping AXI_CONFIGURED=1");
        end

        begin
            real t_bit_115k;
            t_bit_115k = 8680.55; // 100 MHz / 115,200 baud = 868.055 clocks/bit

            // Binary header 00 AA FF 81 (MSB=1 selects ASCII-HEX payload mode!)
            uart_send_byte(8'h00, t_bit_115k);
            uart_send_byte(8'hAA, t_bit_115k);
            uart_send_byte(8'hFF, t_bit_115k);
            uart_send_byte(8'h81, t_bit_115k);

            uart_send_word_hex(32'hFAB0_FAB1, t_bit_115k);
            uart_send_word_hex(32'h0000_00AA, t_bit_115k);
            uart_send_word_hex(32'h1234_5604, t_bit_115k);
            uart_send_word_hex(32'h1234_5603, t_bit_115k);
            uart_send_word_hex(32'h1234_5602, t_bit_115k);
            uart_send_word_hex(32'h1234_5601, t_bit_115k);
            uart_send_word_hex(32'h0010_0000, t_bit_115k);

            #(t_bit_115k * 50.0);
            repeat (10) @(posedge clk);

            axi_read(32'h0010, rdata);
            if (rdata[3] !== 1'b1 || rdata[1] !== 1'b0 ||
                captured_far !== 32'h0000_00AA ||
                latched_frame[0] !== 32'h1234_5601 ||
                latched_frame[3] !== 32'h1234_5604) begin
                $display("[FAIL] 868-clk/bit ASCII-HEX Auto-Baud re-lock failed! CONFIG_STATUS=0x%08X FAR=0x%08X F0=0x%08X",
                         rdata, captured_far, latched_frame[0]);
                errors++;
            end else begin
                $display("[PASS] Dynamic 63x Auto-Baud re-lock (13.7 -> 868.1 clks/bit, 115.2k @ 100 MHz) + ASCII-HEX mode verified");
            end
        end

        // ---------------------------------------------------------------------
        // TEST 6: Independent Fabric Reset & CONFIG_COUNT Clear via CONFIG_CLR[7]
        // ---------------------------------------------------------------------
        rst_fab_n = 1'b0; // Reset fabric only while efpga_manager stays awake!
        repeat (3) @(posedge clk);
        rst_fab_n = 1'b1;
        repeat (2) @(posedge clk);

        axi_read(32'h0010, rdata);
        if (rdata !== 32'h0000_0000) begin
            $display("[FAIL] Independent fabric reset did not clear configured flags! CONFIG_STATUS=0x%08X", rdata);
            errors++;
        end else begin
            $display("[PASS] Independent fabric reset (rst_efpga_fabric_n) automatically cleared configured flags to 0");
        end

        axi_write(32'h0014, 32'h0000_0080); // Clear CONFIG_COUNT (bit 7)
        axi_read(32'h000C, rdata);
        if (rdata !== 32'd0) begin
            $display("[FAIL] CONFIG_CLR[7] did not clear CONFIG_COUNT! Got %0d", rdata);
            errors++;
        end else begin
            $display("[PASS] CONFIG_CLR (0x0014[7]): Cleared CONFIG_COUNT to 0");
        end

        // ---------------------------------------------------------------------
        // TEST 7: Zero-Idle Multi-Frame AXI Burst Backpressure (CONFIG_DMA_WIN)
        // ---------------------------------------------------------------------
        begin
            localparam int BURST_FRAMES = 4;
            localparam int BURST_WORDS  = 1 + BURST_FRAMES * (1 + NUM_ROWS) + 1;
            logic [31:0] burst_be [0:BURST_WORDS-1];
            int idx;
            int log_base;
            int saw_wait_strobe;
            int saw_axil_stall;
            int dead_gap_seen;

            idx = 0;
            burst_be[idx++] = 32'hFAB0_FAB1;
            for (int f = 0; f < BURST_FRAMES; f++) begin
                burst_be[idx++] = 32'h0000_0020 + 32'(f);
                for (int r = NUM_ROWS; r >= 1; r--) begin
                    burst_be[idx++] = (32'hA000_0000) | (32'(f) << 16) | 32'(r);
                end
            end
            burst_be[idx++] = 32'h0010_0000; // DESYNC

            log_base        = frame_log_cnt;
            saw_wait_strobe = 0;
            saw_axil_stall  = 0;
            dead_gap_seen   = 0;

            // Stream all 22 words back-to-back with zero idle cycles on AW/W/B
            @(posedge clk);
            s_axil_bready <= 1'b1;
            for (int w = 0; w < BURST_WORDS; w++) begin
                s_axil_awaddr  <= 32'h0001_0000 + (32'(w) << 2);
                s_axil_awprot  <= 3'b000;
                s_axil_awvalid <= 1'b1;
                s_axil_wdata   <= be_to_le(burst_be[w]);
                s_axil_wstrb   <= 4'hF;
                s_axil_wvalid  <= 1'b1;
                while (1) begin
                    @(posedge clk);
                    if (efpga_cfg_fsm_state == 2'd3) saw_wait_strobe++;
                    if (s_axil_awvalid && !s_axil_awready && !s_axil_bvalid) saw_axil_stall++;
                    if (s_axil_awready && s_axil_wready) break;
                end
            end
            s_axil_awvalid <= 1'b0;
            s_axil_wvalid  <= 1'b0;

            // Wait for final B response and monitor seamless InProgress -> Configured handoff
            while (!efpga_axi_configured) begin
                @(posedge clk);
                if (efpga_cfg_fsm_state == 2'd3) saw_wait_strobe++;
                if (!efpga_axi_cfg_in_progress && !efpga_axi_configured) dead_gap_seen++;
            end
            s_axil_bready <= 1'b0;

            axi_read(32'h000C, rdata);
            if (rdata !== 32'(BURST_WORDS)) begin
                $display("[FAIL] Burst CONFIG_COUNT=%0d (expected %0d)", rdata, BURST_WORDS);
                errors++;
            end
            if ((frame_log_cnt - log_base) != BURST_FRAMES) begin
                $display("[FAIL] Burst latched %0d frames (expected %0d)", frame_log_cnt - log_base, BURST_FRAMES);
                errors++;
            end
            for (int f = 0; f < BURST_FRAMES; f++) begin
                if (frame_log_far[log_base + f] !== (32'h0000_0020 + 32'(f))) begin
                    $display("[FAIL] Burst frame %0d FAR=0x%08X (expected 0x%08X)",
                             f, frame_log_far[log_base + f], 32'h0000_0020 + 32'(f));
                    errors++;
                end
                for (int r = 0; r < NUM_ROWS; r++) begin
                    logic [31:0] exp_word;
                    exp_word = 32'hA000_0000 | (32'(f) << 16) | 32'(r + 1);
                    if (frame_log_data[log_base + f][r] !== exp_word) begin
                        $display("[FAIL] Burst frame %0d row %0d got 0x%08X (expected 0x%08X)",
                                 f, r, frame_log_data[log_base + f][r], exp_word);
                        errors++;
                    end
                end
            end
            if (saw_wait_strobe == 0 || saw_axil_stall == 0 || dead_gap_seen != 0) begin
                $display("[FAIL] Burst backpressure check failed! wait_strobe=%0d axil_stalls=%0d dead_gaps=%0d",
                         saw_wait_strobe, saw_axil_stall, dead_gap_seen);
                errors++;
            end else begin
                $display("[PASS] Zero-idle 4-frame AXI burst verified (WAIT_STROBE=%0d cyc, AXI stalls=%0d cyc, 0 dead gaps)",
                         saw_wait_strobe, saw_axil_stall);
            end
        end

        // ---------------------------------------------------------------------
        // TEST 8: Aborted UART Mid-Frame Timeout -> Clean AXI Recovery
        // ---------------------------------------------------------------------
        axi_write(32'h0014, 32'h0000_000C); // Clear AXI & UART configured flags
        begin
            real t_bit_abort;
            int  log_before;
            t_bit_abort = 137.0;
            log_before  = frame_log_cnt;

            // Send valid UART header, sync, FAR, and only 2 of 4 rows, then drop the link
            uart_send_byte(8'h00, t_bit_abort);
            uart_send_byte(8'hAA, t_bit_abort);
            uart_send_byte(8'hFF, t_bit_abort);
            uart_send_byte(8'h01, t_bit_abort);
            uart_send_word_be(32'hFAB0_FAB1, t_bit_abort);
            uart_send_word_be(32'h0000_0077, t_bit_abort);
            uart_send_word_be(32'hDEAD_0004, t_bit_abort);
            uart_send_word_be(32'hDEAD_0003, t_bit_abort);

            // Wait for UART active timeout to release bus back to AXI
            wait (!efpga_uart_cfg_in_progress);
            repeat (4) @(posedge clk);

            // Immediately run a valid AXI configuration and verify clean recovery
            axi_write(32'h10000, be_to_le(32'hFAB0_FAB1));
            axi_write(32'h10004, be_to_le(32'h0000_0088));
            axi_write(32'h10008, be_to_le(32'h55AA_0004));
            axi_write(32'h1000C, be_to_le(32'h55AA_0003));
            axi_write(32'h10010, be_to_le(32'h55AA_0002));
            axi_write(32'h10014, be_to_le(32'h55AA_0001));
            axi_write(32'h10018, be_to_le(32'h0010_0000));

            while (!efpga_axi_configured) @(posedge clk);
            axi_read(32'h0010, rdata);
            if (rdata[6:0] !== 7'b00_0_0_1_0_0 ||
                (frame_log_cnt - log_before) != 1 ||
                frame_log_far[log_before] !== 32'h0000_0088 ||
                frame_log_data[log_before][0] !== 32'h55AA_0001 ||
                frame_log_data[log_before][3] !== 32'h55AA_0004) begin
                $display("[FAIL] Post-UART-abort AXI recovery failed! STATUS=0x%08X frames=%0d FAR=0x%08X",
                         rdata, frame_log_cnt - log_before, frame_log_far[log_before]);
                errors++;
            end else begin
                $display("[PASS] Aborted UART mid-frame timeout -> clean AXI recovery verified (STATUS=0x04)");
            end
        end

        // ---------------------------------------------------------------------
        // TEST 9: Exact UART_ComActive Falling-Edge AXI Sync Word Retention
        // ---------------------------------------------------------------------
        axi_write(32'h0014, 32'h0000_000C); // Clear AXI & UART configured flags
        begin
            real t_bit_edge;
            logic ready_on_fall_edge;
            t_bit_edge = 137.0;

            // Complete a normal 1-frame UART transfer so ConfigFSM is already UNSYNCED during tail
            uart_send_byte(8'h00, t_bit_edge);
            uart_send_byte(8'hAA, t_bit_edge);
            uart_send_byte(8'hFF, t_bit_edge);
            uart_send_byte(8'h01, t_bit_edge);
            uart_send_word_be(32'hFAB0_FAB1, t_bit_edge);
            uart_send_word_be(32'h0000_0033, t_bit_edge);
            uart_send_word_be(32'h3333_0004, t_bit_edge);
            uart_send_word_be(32'h3333_0003, t_bit_edge);
            uart_send_word_be(32'h3333_0002, t_bit_edge);
            uart_send_word_be(32'h3333_0001, t_bit_edge);
            uart_send_word_be(32'h0010_0000, t_bit_edge);

            wait (efpga_uart_configured);

            // Launch 0xFAB0_FAB1 on the exact cycle rx_timeout drops UART_ComActive (1 -> 0)
            wait (u_cfg.INST_config_UART.rx_timeout === 1'b1);
            s_axil_awaddr  <= 32'h0001_0000;
            s_axil_awprot  <= 3'b000;
            s_axil_awvalid <= 1'b1;
            s_axil_wdata   <= be_to_le(32'hFAB0_FAB1);
            s_axil_wstrb   <= 4'hF;
            s_axil_wvalid  <= 1'b1;
            s_axil_bready  <= 1'b1;
            @(posedge clk);
            s_axil_awvalid <= 1'b0;
            s_axil_wvalid  <= 1'b0;
            #1;
            ready_on_fall_edge = efpga_config_ready;
            @(posedge clk);
            s_axil_bready <= 1'b0;
            repeat (2) @(posedge clk);

            if (ready_on_fall_edge !== 1'b0 || efpga_cfg_fsm_state !== 2'd1 || efpga_config_we !== 1'b0) begin
                $display("[FAIL] UART falling-edge sync handoff failed! ready_on_fall=%b fsm=%0d we=%b",
                         ready_on_fall_edge, efpga_cfg_fsm_state, efpga_config_we);
                errors++;
            end else begin
                $display("[PASS] Exact UART_ComActive falling-edge handoff: SelfWriteReady=0 held 0xFAB0_FAB1 for 1 cyc -> FSM=SYNC_HEADER");
            end

            // Return ConfigFSM to UNSYNCED cleanly
            axi_write(32'h10004, be_to_le(32'h0010_0000));
            repeat (2) @(posedge clk);
        end

        if (strobe_protocol_errors != 0) begin
            $display("[FAIL] Observed %0d LongFrameStrobe stability/hold protocol errors!", strobe_protocol_errors);
            errors += strobe_protocol_errors;
        end else begin
            $display("[PASS] Continuous LongFrameStrobe 2-cycle width & FAR/FrameData setup+hold monitor: 0 violations");
        end

        $display("=================================================================");
        if (errors == 0) begin
            $display("ALL UART AUTO-BAUD & CONFIG FSM TESTS PASSED! (0 Errors)");
        end else begin
            $display("TEST FAILED WITH %0d ERRORS!", errors);
        end
        $display("=================================================================");
        $finish;
    end

endmodule
