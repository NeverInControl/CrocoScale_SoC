`timescale 1ns / 1ps

/* ===============================================================================================
 * CrocoScale SoC Top-Level Board Wrapper (Xilinx Virtex UltraScale+ VCU118)
 *
 * Synthesizes a pure integer-N 921.875 MHz VCO from the 125 MHz differential board clock
 * (125 MHz * 59 / 8 = 921.875 MHz, zero fractional feedback jitter) via MMCME4_ADV and exposes
 * glitchless runtime CLKOUT0 integer divider scaling (D0 = 10..100 -> 92.1875 MHz..9.21875 MHz)
 * controlled by NEORV32 gpio_o[7:0]:
 *   - gpio_o == 8'h00           : Safe UART base clock (D0 = 100 -> 9.218750 MHz, +0.03% EIA-232)
 *   - gpio_o == {1'b1, D0[6:0]} : Boosted inference/characterization clock (D0 in [10..100])
 *
 * Includes a two-stage hardware failsafe in the independent 125 MHz board clock domain so the
 * host UART link can never be permanently lost if an extreme frequency step wedges the CPU:
 *   - Stage A (FAILSAFE_REVERT_MS): Automatically reverts CLKOUT0 to D0 = 100 (9.218750 MHz)
 *     via glitchless DRP without resetting the SoC.
 *   - Stage B (FAILSAFE_RESET_MS) : If gpio_o[7] remains asserted after reverting to 9.218750 MHz,
 *     pulses soc_rstn low while keeping the 24 MB UltraRAM weights/bitstream memory intact.
 * =============================================================================================== */

module crocoscale_soc_vcu118 #(
    parameter int          NUM_SLOTS          = 1,
    parameter int          MEM_SIZE           = 24*1024*1024,
    parameter logic [31:0] HW_VERSION         = 32'hFAB00001,
    parameter int          AXI_ID_WIDTH       = 8,
    parameter int          DIV_SAFE           = 100,
    parameter int          DIV_MIN            = 10,
    parameter int          DIV_MAX            = 100,
    parameter int          CYCLES_PER_MS      = 125_000,
    parameter int          FAILSAFE_REVERT_MS = 15_000,
    parameter int          FAILSAFE_RESET_MS  = 17_000
)(
    input  logic       clk_p_i,
    input  logic       clk_n_i,
    input  logic       rstn_i,
    output logic [6:0] gpio_o,          // Onboard LEDs DS6..DS12 (soc_gpio_o[6:0])
    output logic       efpga_cfg_led_o, // Onboard LED DS13 (eFPGA Config-Active LED)
    output logic       uart0_txd_o,
    input  logic       uart0_rxd_i,
    inout  wire  [7:0] ja,
    input  logic       efpga_cfg_rx_i   // PMOD1 J53 Pin 1: eFPGA UART Config Rx
);

    // -------------------------------------------------------------------------------------------
    // Board 125 MHz Clock & Active-High Pushbutton Synchronizer
    // -------------------------------------------------------------------------------------------
    logic clk_125m_ibuf;
    logic clk_125m;

    IBUFDS u_clk_ibufds (
        .I  (clk_p_i),
        .IB (clk_n_i),
        .O  (clk_125m_ibuf)
    );

    BUFG u_clk125_bufg (
        .I (clk_125m_ibuf),
        .O (clk_125m)
    );

    (* ASYNC_REG = "TRUE" *) logic [1:0] ext_rst_sync = 2'b11;
    logic rst_125m;

    always_ff @(posedge clk_125m or posedge rstn_i) begin
        if (rstn_i) begin
            ext_rst_sync <= 2'b11;
        end else begin
            ext_rst_sync <= {ext_rst_sync[0], 1'b0};
        end
    end

    assign rst_125m = ext_rst_sync[1];

    // -------------------------------------------------------------------------------------------
    // Pure Integer-N MMCME4_ADV + Glitchless BUFGCE System Clock Buffer
    // -------------------------------------------------------------------------------------------
    logic        clk_sys_unbuf;
    logic        clkfb_unbuf;
    logic        clkfb_buf;
    logic        sys_clk;
    logic        mmcm_locked;
    logic        mmcm_rst;
    logic        sysclk_ce;

    logic [6:0]  drp_addr;
    logic        drp_en;
    logic        drp_we;
    logic [15:0] drp_di;
    logic [15:0] drp_do;
    logic        drp_rdy;

    MMCME4_ADV #(
        .BANDWIDTH          ("OPTIMIZED"),
        .CLKFBOUT_MULT_F    (59.000),
        .CLKFBOUT_PHASE     (0.000),
        .CLKIN1_PERIOD      (8.000),
        .CLKOUT0_DIVIDE_F   (100.000),
        .CLKOUT0_DUTY_CYCLE (0.500),
        .CLKOUT0_PHASE      (0.000),
        .COMPENSATION       ("AUTO"),
        .DIVCLK_DIVIDE      (8),
        .REF_JITTER1        (0.010),
        .STARTUP_WAIT       ("FALSE")
    ) u_mmcm_sysclk (
        .CDDCDONE     (),
        .CLKFBOUT     (clkfb_unbuf),
        .CLKFBOUTB    (),
        .CLKFBSTOPPED (),
        .CLKINSTOPPED (),
        .CLKOUT0      (clk_sys_unbuf),
        .CLKOUT0B     (),
        .CLKOUT1      (),
        .CLKOUT1B     (),
        .CLKOUT2      (),
        .CLKOUT2B     (),
        .CLKOUT3      (),
        .CLKOUT3B     (),
        .CLKOUT4      (),
        .CLKOUT5      (),
        .CLKOUT6      (),
        .DO           (drp_do),
        .DRDY         (drp_rdy),
        .LOCKED       (mmcm_locked),
        .PSDONE       (),
        .CDDCREQ      (1'b0),
        .CLKFBIN      (clkfb_buf),
        .CLKIN1       (clk_125m),
        .CLKIN2       (1'b0),
        .CLKINSEL     (1'b1),
        .DADDR        (drp_addr),
        .DCLK         (clk_125m),
        .DEN          (drp_en),
        .DI           (drp_di),
        .DWE          (drp_we),
        .PSCLK        (1'b0),
        .PSEN         (1'b0),
        .PSINCDEC     (1'b0),
        .PWRDWN       (1'b0),
        .RST          (mmcm_rst)
    );

    BUFG u_clkfb_bufg (
        .I (clkfb_unbuf),
        .O (clkfb_buf)
    );

    // Instance name u_sysclk_bufg is referenced by timing constraints for 50 MHz STA
    BUFGCE #(
        .CE_TYPE ("SYNC")
    ) u_sysclk_bufg (
        .I  (clk_sys_unbuf),
        .CE (sysclk_ce),
        .O  (sys_clk)
    );

    // -------------------------------------------------------------------------------------------
    // GPIO Command Synchronizer & Multi-Bit Bus Stability Filter (sys_clk -> clk_125m)
    // -------------------------------------------------------------------------------------------
    logic [7:0] soc_gpio_o;
    assign gpio_o = soc_gpio_o[6:0];

    (* ASYNC_REG = "TRUE" *) logic [7:0] gpio_sync_0;
    (* ASYNC_REG = "TRUE" *) logic [7:0] gpio_sync_1;
    (* ASYNC_REG = "TRUE" *) logic [7:0] gpio_sync_2;
    logic [7:0] gpio_prev;
    logic [3:0] gpio_stable_cnt;
    logic [7:0] gpio_stable;

    always_ff @(posedge clk_125m) begin
        if (rst_125m) begin
            gpio_sync_0     <= 8'h00;
            gpio_sync_1     <= 8'h00;
            gpio_sync_2     <= 8'h00;
            gpio_prev       <= 8'h00;
            gpio_stable_cnt <= 4'd0;
            gpio_stable     <= 8'h00;
        end else begin
            gpio_sync_0 <= soc_gpio_o;
            gpio_sync_1 <= gpio_sync_0;
            gpio_sync_2 <= gpio_sync_1;

            if (gpio_sync_2 != gpio_prev) begin
                gpio_prev       <= gpio_sync_2;
                gpio_stable_cnt <= 4'd0;
            end else if (gpio_stable_cnt != 4'd15) begin
                gpio_stable_cnt <= gpio_stable_cnt + 4'd1;
            end else begin
                gpio_stable <= gpio_sync_2;
            end
        end
    end

    // -------------------------------------------------------------------------------------------
    // Two-Stage 125 MHz Hardware Failsafe Watchdog
    // -------------------------------------------------------------------------------------------
    logic [6:0]  active_div;
    logic        failsafe_force_safe;
    logic [16:0] ms_prescaler;
    logic [14:0] failsafe_ms;
    logic [8:0]  failsafe_rst_cnt;
    logic        failsafe_rst_pulse;

    assign failsafe_rst_pulse = (failsafe_rst_cnt != 9'd0);

    always_ff @(posedge clk_125m) begin
        if (rst_125m) begin
            failsafe_force_safe <= 1'b0;
            ms_prescaler        <= 17'd0;
            failsafe_ms         <= 15'd0;
            failsafe_rst_cnt    <= 9'd0;
        end else begin
            if (failsafe_rst_cnt != 9'd0) begin
                failsafe_rst_cnt <= failsafe_rst_cnt - 9'd1;
            end

            if ((active_div == 7'(DIV_SAFE)) && (!gpio_stable[7]) && (failsafe_rst_cnt == 9'd0)) begin
                failsafe_force_safe <= 1'b0;
                ms_prescaler        <= 17'd0;
                failsafe_ms         <= 15'd0;
            end else if (!failsafe_force_safe && (active_div != 7'(DIV_SAFE))) begin
                if (ms_prescaler == 17'(CYCLES_PER_MS - 1)) begin
                    ms_prescaler <= 17'd0;
                    if (failsafe_ms == 15'(FAILSAFE_REVERT_MS - 1)) begin
                        failsafe_force_safe <= 1'b1;
                        failsafe_ms         <= 15'd0;
                    end else begin
                        failsafe_ms <= failsafe_ms + 15'd1;
                    end
                end else begin
                    ms_prescaler <= ms_prescaler + 17'd1;
                end
            end else if (failsafe_force_safe && (active_div == 7'(DIV_SAFE)) && sysclk_ce && (failsafe_rst_cnt == 9'd0)) begin
                if (ms_prescaler == 17'(CYCLES_PER_MS - 1)) begin
                    ms_prescaler <= 17'd0;
                    if (failsafe_ms == 15'(FAILSAFE_RESET_MS - FAILSAFE_REVERT_MS - 1)) begin
                        failsafe_ms      <= 15'd0;
                        failsafe_rst_cnt <= 9'd256;
                    end else begin
                        failsafe_ms <= failsafe_ms + 15'd1;
                    end
                end else begin
                    ms_prescaler <= ms_prescaler + 17'd1;
                end
            end else begin
                ms_prescaler <= 17'd0;
            end
        end
    end

    wire        gpio_cmd_en  = gpio_stable[7];
    wire [6:0]  gpio_cmd_val = gpio_stable[6:0];
    wire        gpio_cmd_ok  = gpio_cmd_en &&
                               (gpio_cmd_val >= 7'(DIV_MIN)) &&
                               (gpio_cmd_val <= 7'(DIV_MAX));
    wire [6:0]  cmd_div      = failsafe_force_safe ? 7'(DIV_SAFE)
                             : (gpio_cmd_ok        ? gpio_cmd_val : 7'(DIV_SAFE));

    // -------------------------------------------------------------------------------------------
    // Glitchless MMCME4_ADV DRP Read-Modify-Write Sequencer (CLKOUT0 Regs 7'h08 & 7'h09)
    //
    // In UltraScale+ MMCME4_ADV, clk_cnt_max = 2*(ht + lt) - 1 and clk_cnt_ht = 2*ht + edge.
    // Setting ht = D0 >> 1, lt = D0 - ht, and edge = D0[0] yields exact 50.0% duty cycle across
    // both even and odd integer dividers without touching VCO M/D parameters.
    // -------------------------------------------------------------------------------------------
    typedef enum logic [3:0] {
        ST_BOOT_LOCK    = 4'd0,
        ST_BOOT_SETTLE  = 4'd1,
        ST_IDLE         = 4'd2,
        ST_GATE_WAIT    = 4'd3,
        ST_RST_WAIT     = 4'd4,
        ST_RD_08_WAIT   = 4'd5,
        ST_WR_08_WAIT   = 4'd6,
        ST_RD_09_WAIT   = 4'd7,
        ST_WR_09_WAIT   = 4'd8,
        ST_PRE_LOCK     = 4'd9,
        ST_WAIT_LOCK    = 4'd10
    } drp_state_e;

    drp_state_e  drp_state;
    logic [8:0]  wait_cnt;
    logic [6:0]  latched_div;
    logic        initial_mmcm_locked;

    logic [5:0]  div_ht;
    logic [5:0]  div_lt;
    logic        div_edge;

    assign div_ht   = latched_div[6:1];
    assign div_lt   = latched_div[6:1] + {5'd0, latched_div[0]};
    assign div_edge = latched_div[0];

    always_ff @(posedge clk_125m) begin
        if (rst_125m) begin
            drp_state           <= ST_BOOT_LOCK;
            wait_cnt            <= 9'd0;
            active_div          <= 7'(DIV_SAFE);
            latched_div         <= 7'(DIV_SAFE);
            initial_mmcm_locked <= 1'b0;
            sysclk_ce           <= 1'b0;
            mmcm_rst            <= 1'b0;
            drp_addr            <= 7'h00;
            drp_en              <= 1'b0;
            drp_we              <= 1'b0;
            drp_di              <= 16'h0000;
        end else begin
            drp_en <= 1'b0;
            drp_we <= 1'b0;

            case (drp_state)
                // Wait for 64 stable clk_125m cycles of MMCM lock at boot, then enable BUFGCE
                ST_BOOT_LOCK: begin
                    sysclk_ce <= 1'b0;
                    mmcm_rst  <= 1'b0;
                    if (mmcm_locked) begin
                        if (wait_cnt == 9'd63) begin
                            sysclk_ce <= 1'b1;
                            wait_cnt  <= 9'd0;
                            drp_state <= ST_BOOT_SETTLE;
                        end else begin
                            wait_cnt <= wait_cnt + 9'd1;
                        end
                    end else begin
                        wait_cnt <= 9'd0;
                    end
                end

                // Drive 256 clk_125m cycles (~19 sys_clk edges at 9.22 MHz) while soc_rstn is low
                // so synchronous-reset blocks inside the SoC clear cleanly before reset release
                ST_BOOT_SETTLE: begin
                    sysclk_ce <= 1'b1;
                    if (wait_cnt == 9'd255) begin
                        initial_mmcm_locked <= 1'b1;
                        wait_cnt            <= 9'd0;
                        drp_state           <= ST_IDLE;
                    end else begin
                        wait_cnt <= wait_cnt + 9'd1;
                    end
                end

                ST_IDLE: begin
                    sysclk_ce <= 1'b1;
                    mmcm_rst  <= 1'b0;
                    if (cmd_div != active_div) begin
                        latched_div <= cmd_div;
                        sysclk_ce   <= 1'b0;
                        wait_cnt    <= 9'd0;
                        drp_state   <= ST_GATE_WAIT;
                    end
                end

                // Hold CE low for 64 clk_125m cycles (512 ns, >4.7 cycles at 9.22 MHz) so the
                // synchronous BUFGCE cleanly parks sys_clk low before MMCM RST asserts
                ST_GATE_WAIT: begin
                    if (wait_cnt == 9'd63) begin
                        mmcm_rst  <= 1'b1;
                        wait_cnt  <= 9'd0;
                        drp_state <= ST_RST_WAIT;
                    end else begin
                        wait_cnt <= wait_cnt + 9'd1;
                    end
                end

                ST_RST_WAIT: begin
                    if (wait_cnt == 9'd15) begin
                        drp_addr  <= 7'h08;
                        drp_en    <= 1'b1;
                        drp_we    <= 1'b0;
                        drp_state <= ST_RD_08_WAIT;
                    end else begin
                        wait_cnt <= wait_cnt + 9'd1;
                    end
                end

                ST_RD_08_WAIT: begin
                    if (drp_rdy) begin
                        drp_addr  <= 7'h08;
                        drp_di    <= {drp_do[15:13], 1'b1, div_ht, div_lt};
                        drp_en    <= 1'b1;
                        drp_we    <= 1'b1;
                        drp_state <= ST_WR_08_WAIT;
                    end
                end

                ST_WR_08_WAIT: begin
                    if (drp_rdy) begin
                        drp_addr  <= 7'h09;
                        drp_en    <= 1'b1;
                        drp_we    <= 1'b0;
                        drp_state <= ST_RD_09_WAIT;
                    end
                end

                ST_RD_09_WAIT: begin
                    if (drp_rdy) begin
                        drp_addr  <= 7'h09;
                        drp_di    <= {drp_do[15], 5'b00000, drp_do[9:8], div_edge, 1'b0, drp_do[5:0]};
                        drp_en    <= 1'b1;
                        drp_we    <= 1'b1;
                        drp_state <= ST_WR_09_WAIT;
                    end
                end

                ST_WR_09_WAIT: begin
                    if (drp_rdy) begin
                        wait_cnt  <= 9'd0;
                        drp_state <= ST_PRE_LOCK;
                    end
                end

                ST_PRE_LOCK: begin
                    if (wait_cnt == 9'd7) begin
                        mmcm_rst  <= 1'b0;
                        wait_cnt  <= 9'd0;
                        drp_state <= ST_WAIT_LOCK;
                    end else begin
                        wait_cnt <= wait_cnt + 9'd1;
                    end
                end

                // Require 64 consecutive clk_125m cycles of LOCKED before un-gating sys_clk
                ST_WAIT_LOCK: begin
                    if (mmcm_locked) begin
                        if (wait_cnt == 9'd63) begin
                            active_div <= latched_div;
                            sysclk_ce  <= 1'b1;
                            wait_cnt   <= 9'd0;
                            drp_state  <= ST_IDLE;
                        end else begin
                            wait_cnt <= wait_cnt + 9'd1;
                        end
                    end else begin
                        wait_cnt <= 9'd0;
                    end
                end

                default: begin
                    drp_state <= ST_BOOT_LOCK;
                end
            endcase
        end
    end

    // -------------------------------------------------------------------------------------------
    // Core SoC Instantiation
    // Intentional DRP transitions freeze sys_clk cleanly without asserting soc_rstn, preserving
    // CPU, crossbar, eFPGA, and UltraRAM state across live frequency transitions.
    // -------------------------------------------------------------------------------------------
    logic soc_rstn;
    assign soc_rstn = (~rst_125m) & initial_mmcm_locked & (~failsafe_rst_pulse);

    crocoscale_soc #(
        .NUM_SLOTS    (NUM_SLOTS),
        .MEM_SIZE     (MEM_SIZE),
        .HW_VERSION   (HW_VERSION),
        .AXI_ID_WIDTH (AXI_ID_WIDTH)
    ) u_crocoscale_soc (
        .clk_i           (sys_clk),
        .rstn_i          (soc_rstn),
        .gpio_o          (soc_gpio_o),
        .uart0_txd_o     (uart0_txd_o),
        .uart0_rxd_i     (uart0_rxd_i),
        .ja              (ja),
        .efpga_cfg_rx_i  (efpga_cfg_rx_i),
        .efpga_cfg_led_o (efpga_cfg_led_o)
    );

endmodule

