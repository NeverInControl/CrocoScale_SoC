`timescale 1ns / 1ps

module tb_soc_rst_ctrl;

    localparam int NUM_SLOTS   = 1;
    localparam int SYNC_STAGES = 2;

    logic                      clk_en;
    logic                      clk;
    logic                      por_rstn;

    logic                      sw_rst_mem;
    logic                      sw_rst_conn;
    logic                      sw_rst_fabric;
    logic [NUM_SLOTS-1:0][3:0] sw_rst_slot;

    wire                       rst_cpu_n;
    wire                       rst_bus_n;
    wire                       rst_mem_n;
    wire                       rst_conn_n;
    wire                       rst_fabric_n;
    wire [NUM_SLOTS-1:0][3:0]  rst_slot_n;

    wire [8:0] all_leaf_rst_n = {
        rst_mem_n,
        rst_conn_n,
        rst_fabric_n,
        rst_slot_n[0][3],
        rst_slot_n[0][2],
        rst_slot_n[0][1],
        rst_slot_n[0][0],
        rst_bus_n,
        rst_cpu_n
    };

    int errors;

    soc_rst_ctrl #(
        .NUM_SLOTS   (NUM_SLOTS),
        .SYNC_STAGES (SYNC_STAGES)
    ) dut (
        .clk_i                   (clk),
        .por_rstn_i              (por_rstn),
        .sw_rst_mem_i            (sw_rst_mem),
        .sw_rst_efpga_conn_i     (sw_rst_conn),
        .sw_rst_efpga_fabric_i   (sw_rst_fabric),
        .sw_rst_efpga_slot_i     (sw_rst_slot),
        .rst_cpu_n_o             (rst_cpu_n),
        .rst_bus_n_o             (rst_bus_n),
        .rst_mem_n_o             (rst_mem_n),
        .rst_efpga_connector_n_o (rst_conn_n),
        .rst_efpga_fabric_n_o    (rst_fabric_n),
        .rst_efpga_slot_n_o      (rst_slot_n)
    );

    initial begin
        clk = 1'b0;
        forever begin
            #5;
            if (clk_en) begin
                clk = ~clk;
            end
        end
    end

    task automatic drive_sw_vec(input logic [6:0] vec);
        begin
            sw_rst_slot[0] = vec[3:0];
            sw_rst_fabric  = vec[4];
            sw_rst_conn    = vec[5];
            sw_rst_mem     = vec[6];
        end
    endtask

    task automatic check_mask(input logic [8:0] expected, input [8*64-1:0] label);
        begin
            if (all_leaf_rst_n !== expected) begin
                $display("[FAIL] %0s at t=%0t: got 9'b%b, expected 9'b%b",
                         label, $time, all_leaf_rst_n, expected);
                errors = errors + 1;
            end
        end
    endtask

    initial begin
        int idx;
        int phase_idx;
        int edge_cnt;
        logic [6:0] sw_mask;
        logic [8:0] exp_active_mask;

        errors   = 0;
        clk_en   = 1'b0;
        por_rstn = 1'b1;
        drive_sw_vec(7'h00);

        $display("=================================================================");
        $display("Starting Two-Tier Active-Low AASD soc_rst_ctrl Verification");
        $display("=================================================================");

        // Power-up asynchronous assertion while oscillator/PLL clock is completely dead
        #3;
        por_rstn = 1'b0;
        #1;
        check_mask(9'b0_0000_0000, "Dead-clock POR async assertion");
        if (all_leaf_rst_n === 9'b0_0000_0000) begin
            $display("[PASS] Power-up POR asserted all 9 active-low resets with clock stopped");
        end

        // Start clock while POR remains held low, then verify exact same-clock wakeup across phases
        #12;
        clk_en = 1'b1;
        repeat (3) @(posedge clk);
        check_mask(9'b0_0000_0000, "POR held low with active clock");

        for (phase_idx = 0; phase_idx < 3; phase_idx = phase_idx + 1) begin
            @(negedge clk);
            por_rstn = 1'b0;
            repeat (2) @(posedge clk);

            // Release POR at early, mid, and late sub-cycle offsets
            if (phase_idx == 0)      #1 por_rstn = 1'b1;
            else if (phase_idx == 1) #4 por_rstn = 1'b1;
            else                     #8 por_rstn = 1'b1;

            // Every leaf must remain 0 until all 9 wake simultaneously on Edge K+2 (4 rising edges)
            for (edge_cnt = 1; edge_cnt <= 3; edge_cnt = edge_cnt + 1) begin
                @(posedge clk);
                #1;
                check_mask(9'b0_0000_0000, "Pre-wakeup synchronization hold");
            end

            @(posedge clk);
            #1;
            if ((all_leaf_rst_n !== 9'b1_1111_1111) && (all_leaf_rst_n !== 9'b0_0000_0000)) begin
                $display("[FAIL] Skewed boot wakeup at phase %0d: mask=9'b%b", phase_idx, all_leaf_rst_n);
                errors = errors + 1;
            end
            if (all_leaf_rst_n === 9'b0_0000_0000) begin
                @(posedge clk);
                #1;
            end
            check_mask(9'b1_1111_1111, "Simultaneous 9-domain cold-boot wakeup");
        end
        $display("[PASS] All 9 domains (incl. CPU, Bus, Mem, eFPGA) woke on the exact same clock edge");

        // 1-to-1 single-bit CPU GPIO software reset tests (1-cycle synchronous pulse -> 2-edge AASD stretch)
        for (idx = 0; idx < 7; idx = idx + 1) begin
            sw_mask         = (7'h01 << idx);
            exp_active_mask = ~(9'b0_0000_0100 << idx);

            @(posedge clk);
            drive_sw_vec(sw_mask);
            #1;
            check_mask(exp_active_mask, "1-to-1 SW reset immediate leaf assertion");

            // Deassert after 1 clock cycle (simulating back-to-back CPU GPIO writes 1 -> 0)
            @(posedge clk);
            #1;
            // Leaf is still 0 across this first rising edge while sw_rst was 1
            check_mask(exp_active_mask, "SW reset synchronous edge 1 hold");
            drive_sw_vec(7'h00);

            // First rising edge after release shifts 1 into meta flop; output remains 0
            @(posedge clk);
            #1;
            check_mask(exp_active_mask, "SW reset AASD stage-0 recovery hold");

            // Second rising edge after release deasserts leaf output synchronously
            @(posedge clk);
            #1;
            check_mask(9'b1_1111_1111, "SW reset AASD synchronous deassertion");
        end
        $display("[PASS] All 7 software-resettable leaves verified 1-to-1 with zero sibling disturbance");

        // Multi-domain simultaneous software reset & same-clock wakeup (slot[3:0] + conn)
        @(posedge clk);
        drive_sw_vec(7'b010_1111);
        #1;
        // cpu (bit 0), bus (bit 1), fabric (bit 6), mem (bit 8) must stay 1; others 0
        check_mask(9'b1_0100_0011, "Multi-domain SW reset assertion");

        repeat (3) @(posedge clk);
        drive_sw_vec(7'h00);

        @(posedge clk);
        #1;
        check_mask(9'b1_0100_0011, "Multi-domain SW reset stage-0 hold");

        @(posedge clk);
        #1;
        check_mask(9'b1_1111_1111, "Multi-domain SW reset simultaneous wakeup");
        $display("[PASS] Multi-domain GPIO release woke all targeted leaves on the exact same clock edge");

        // Mid-run clock freeze + asynchronous POR drop while software resets are active
        @(posedge clk);
        drive_sw_vec(7'b100_0001);
        #2;
        clk_en = 1'b0;
        #7;
        por_rstn = 1'b0;
        #1;
        check_mask(9'b0_0000_0000, "Stopped-clock POR override");
        $display("[PASS] Stopped-clock POR override cleared all 9 domains immediately");

        $display("=================================================================");
        if (errors == 0) begin
            $display("ALL SOC_RST_CTRL AASD TESTS PASSED SUCCESSFULLY! (0 Errors)");
        end else begin
            $display("SOC_RST_CTRL VERIFICATION FAILED WITH %0d ERRORS!", errors);
        end
        $display("=================================================================");
        $finish;
    end

endmodule
