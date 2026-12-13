## ==============================================================================
## Physical & Timing Constraints for AMD/Xilinx Virtex UltraScale+ VCU118
## Target Part: xcvu9p-flga2104-2L-e (Board: xilinx.com:vcu118:part0:2.4)
## ==============================================================================

## ------------------------------------------------------------------------------
## Clocking, Unified 50 MHz Emulation STA Target & Asynchronous CDC Groups
## ------------------------------------------------------------------------------

## 125 MHz Differential Board Clock (Bank 64, SLR1 X4Y5 -> 8.000 ns period)
## Drives the DRP clock-scaling controller, failsafe watchdog, and MMCME4_ADV VCO
create_clock -period 8.000 -name sys_clk_pin -waveform {0.000 4.000} [get_ports clk_p_i]

## Define the 50.000 MHz (20.000 ns) target clock directly on MMCME4_ADV/CLKOUT0
## upstream of all global clock buffers (u_sysclk_raw_bufg, u_sysclk_bufg, and
## NPU cg_cell BUFGCE) so every SoC, eFPGA, UltraRAM, and NPU register shares a
## single synchronous 50 MHz timing domain even when opt_design promotes cascaded
## BUFGCEs into parallel CLKOUT0 loads.
create_clock -period 20.000 -name sys_clk_50m -waveform {0.000 10.000} [get_pins u_mmcm_sysclk/CLKOUT0]

## Balance clock-spine tap and distribution delays across all parallel CLKOUT0
## global buffers to prevent inter-BUFG hold skew into the NPU systolic array
set_property CLOCK_DELAY_GROUP sys_clk_grp [get_nets -quiet -of_objects [get_pins -quiet [list \
    u_sysclk_bufg/O \
    u_crocoscale_soc/efpga_subsystem_top_inst/npu_inst/npu_compute_core/array_inst/cg_compute_inst/u_bufgce/O \
]]]

## Treat the 125 MHz DRP/failsafe domain and the runtime-scaled SoC clock domain as
## asynchronous (crossings use dedicated ASYNC_REG synchronizers and stability filters)
set_clock_groups -asynchronous \
    -group [get_clocks -include_generated_clocks sys_clk_pin] \
    -group [get_clocks -include_generated_clocks sys_clk_50m]

## Cut asynchronous external pushbutton reset and MMCM lock status pin into their
## dedicated 2-stage ASYNC_REG synchronizers
set_false_path -from    [get_ports rstn_i]
set_false_path -through [get_pins u_mmcm_sysclk/LOCKED]

## ------------------------------------------------------------------------------
## Package Pins & I/O Standards
## ------------------------------------------------------------------------------

set_property PACKAGE_PIN AY24 [get_ports clk_p_i]
set_property IOSTANDARD  LVDS [get_ports clk_p_i]
set_property PACKAGE_PIN AY23 [get_ports clk_n_i]
set_property IOSTANDARD  LVDS [get_ports clk_n_i]

## Reset Pushbutton (SW5 CPU_RESET: Active-High when pressed, synchronized in wrapper)
set_property PACKAGE_PIN L19      [get_ports rstn_i]
set_property IOSTANDARD  LVCMOS12 [get_ports rstn_i]

## USB-UART Bridge (Silicon Labs CP2105GM U34, Bank 64, SLR1)
## FPGA TX (BB21, net USB_UART_RX) -> CP2105 RXD
set_property PACKAGE_PIN BB21     [get_ports uart0_txd_o]
set_property IOSTANDARD  LVCMOS18 [get_ports uart0_txd_o]
## FPGA RX (AW25, net USB_UART_TX) <- CP2105 TXD
set_property PACKAGE_PIN AW25     [get_ports uart0_rxd_i]
set_property IOSTANDARD  LVCMOS18 [get_ports uart0_rxd_i]

## User GPIO LEDs (DS6..DS13)
set_property PACKAGE_PIN AT32     [get_ports {gpio_o[0]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[0]}]
set_property PACKAGE_PIN AV34     [get_ports {gpio_o[1]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[1]}]
set_property PACKAGE_PIN AY30     [get_ports {gpio_o[2]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[2]}]
set_property PACKAGE_PIN BB32     [get_ports {gpio_o[3]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[3]}]
set_property PACKAGE_PIN BF32     [get_ports {gpio_o[4]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[4]}]
set_property PACKAGE_PIN AU37     [get_ports {gpio_o[5]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[5]}]
set_property PACKAGE_PIN AV36     [get_ports {gpio_o[6]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[6]}]
set_property PACKAGE_PIN BA37     [get_ports {gpio_o[7]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {gpio_o[7]}]

## Pmod Header J52 (PMOD0, Female Right-Angle: 8-bit Bidirectional eFPGA Fabric I/O, Bank 67, SLR1 X4Y8)
set_property PACKAGE_PIN AY14     [get_ports {ja[0]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[0]}]
set_property PACKAGE_PIN AY15     [get_ports {ja[1]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[1]}]
set_property PACKAGE_PIN AW15     [get_ports {ja[2]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[2]}]
set_property PACKAGE_PIN AV15     [get_ports {ja[3]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[3]}]
set_property PACKAGE_PIN AV16     [get_ports {ja[4]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[4]}]
set_property PACKAGE_PIN AU16     [get_ports {ja[5]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[5]}]
set_property PACKAGE_PIN AT15     [get_ports {ja[6]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[6]}]
set_property PACKAGE_PIN AT16     [get_ports {ja[7]}]
set_property IOSTANDARD  LVCMOS18 [get_ports {ja[7]}]

## Pmod Header J53 (PMOD1, Male Vertical: eFPGA UART Config Rx on jb[0], Config-Active LED on jb[1], Bank 47, SLR1 X2Y8)
## Note: Internal pull-downs omitted to avoid fighting onboard U42 pass-gate level translator
set_property PACKAGE_PIN N28      [get_ports {jb[0]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[0]}]
set_property PACKAGE_PIN M30      [get_ports {jb[1]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[1]}]
set_property PACKAGE_PIN N30      [get_ports {jb[2]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[2]}]
set_property PACKAGE_PIN P30      [get_ports {jb[3]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[3]}]
set_property PACKAGE_PIN P29      [get_ports {jb[4]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[4]}]
set_property PACKAGE_PIN L31      [get_ports {jb[5]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[5]}]
set_property PACKAGE_PIN M31      [get_ports {jb[6]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[6]}]
set_property PACKAGE_PIN R29      [get_ports {jb[7]}]
set_property IOSTANDARD  LVCMOS12 [get_ports {jb[7]}]

## ------------------------------------------------------------------------------
## Compact Bitstream-Agnostic Manhattan Floorplan (SLR1: Y5..Y8)
##
## Packs the West SoC/AXI boundary (X0Y6:X0Y7), the 11x18 FABulous tile grid
## (6 balanced overlapping 2x2 sectors inside X1Y5:X4Y8 at ~58-61% LUT density),
## and the East hardened NPU complex (X5Y6:X5Y7) into a compact 20-clock-region
## core (264,960 LUT capacity -> 57.6% raw / 55.2% CLB LUT density).
##
## Leaves u_crocoscale_soc/ext_mem_inst (24 MB = 768 URAM288s) unconstrained
## across SLR0, SLR1, and SLR2, and leaves the entire top SLR1 row (X0Y9:X5Y9)
## clear of soft-fabric congestion for the ~2,200 SLR2<->SLR1 UltraRAM SLL nets.
## ------------------------------------------------------------------------------

## West Boundary: CPU, AXI Crossbar, Connector, Bitstream Loader & West X0 I/O Tiles
## Demand: ~12.2k LUTs (41.1% of 29,760), 10 RAMB18 (12.8% of 78), 1 RAMB36 (1.4% of 72), 6 DSP48 (2.5% of 240)
create_pblock pblock_soc_west
resize_pblock [get_pblocks pblock_soc_west] -add {CLOCKREGION_X0Y6:CLOCKREGION_X0Y7}
set_property IS_SOFT TRUE [get_pblocks pblock_soc_west]
add_cells_to_pblock [get_pblocks pblock_soc_west] [get_cells -quiet [list \
    u_crocoscale_soc/u_soc_clk_rst_gen \
    u_crocoscale_soc/u_soc_rst_ctrl \
    u_crocoscale_soc/cpu_complex_inst \
    u_crocoscale_soc/axi_crossbar_inst \
    u_crocoscale_soc/manager_bridge \
    u_crocoscale_soc/gen_ctrl_bridges* \
    u_crocoscale_soc/efpga_subsystem_top_inst/efpga_connector_inst \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_Config_inst \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/inst_Frame_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X0Y*_* \
]]

## East Boundary: Hardened NPU Complex & East X10 NPU Slice Tiles
## Demand: ~13.8k LUTs (53.1% of 25,920), 24 RAMB18 (50.0% of 48), 16 DSP48 (16.7% of 96)
## Excludes cg_compute_inst/u_bufgce so it co-locates beside u_mmcm_sysclk and u_sysclk_bufg
create_pblock pblock_npu_east
resize_pblock [get_pblocks pblock_npu_east] -add {CLOCKREGION_X5Y6:CLOCKREGION_X5Y7}
set_property IS_SOFT TRUE [get_pblocks pblock_npu_east]
add_cells_to_pblock [get_pblocks pblock_npu_east] [get_cells -quiet [list \
    u_crocoscale_soc/efpga_subsystem_top_inst/npu_inst \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X10Y*_* \
]]
remove_cells_from_pblock [get_pblocks pblock_npu_east] [get_cells -quiet \
    u_crocoscale_soc/efpga_subsystem_top_inst/npu_inst/npu_compute_core/array_inst/cg_compute_inst/u_bufgce \
]

## Soft Fabric North-West Sector (X1..X3, Y0..Y8: 24 FLUT51PSDM + Tile_X1Y0_EXT_PMOD)
create_pblock pblock_fab_nw
resize_pblock [get_pblocks pblock_fab_nw] -add {CLOCKREGION_X1Y7:CLOCKREGION_X2Y8}
set_property IS_SOFT TRUE [get_pblocks pblock_fab_nw]
add_cells_to_pblock [get_pblocks pblock_fab_nw] [get_cells -quiet [list \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y0_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y8_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y8_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y8_* \
]]

## Soft Fabric North-Center Sector (X4..X6, Y1..Y8 + Tile_X3Y0_NPU_CTRL_CFG)
create_pblock pblock_fab_nc
resize_pblock [get_pblocks pblock_fab_nc] -add {CLOCKREGION_X2Y7:CLOCKREGION_X3Y8}
set_property IS_SOFT TRUE [get_pblocks pblock_fab_nc]
add_cells_to_pblock [get_pblocks pblock_fab_nc] [get_cells -quiet [list \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y0_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y8_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y8_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y8_* \
]]

## Soft Fabric North-East Sector (X7..X9, Y1..Y8 + 5x1 Tile_X5Y0_NPU_ACCUM_N)
create_pblock pblock_fab_ne
resize_pblock [get_pblocks pblock_fab_ne] -add {CLOCKREGION_X3Y7:CLOCKREGION_X4Y8}
set_property IS_SOFT TRUE [get_pblocks pblock_fab_ne]
add_cells_to_pblock [get_pblocks pblock_fab_ne] [get_cells -quiet [list \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y0_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y8_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y8_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y1_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y2_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y3_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y4_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y5_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y6_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y7_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y8_* \
]]

## Soft Fabric South-West Sector (X1..X3, Y9..Y17: 24 FLUT51PSDM + 3x SOC_DEBUG_IO)
create_pblock pblock_fab_sw
resize_pblock [get_pblocks pblock_fab_sw] -add {CLOCKREGION_X1Y5:CLOCKREGION_X2Y6}
set_property IS_SOFT TRUE [get_pblocks pblock_fab_sw]
add_cells_to_pblock [get_pblocks pblock_fab_sw] [get_cells -quiet [list \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y16_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X1Y17_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y16_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X2Y17_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y16_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X3Y17_* \
]]

## Soft Fabric South-Center Sector (X4..X6, Y9..Y16 + Tile_X4Y17_SOC_DEBUG_IO)
create_pblock pblock_fab_sc
resize_pblock [get_pblocks pblock_fab_sc] -add {CLOCKREGION_X2Y5:CLOCKREGION_X3Y6}
set_property IS_SOFT TRUE [get_pblocks pblock_fab_sc]
add_cells_to_pblock [get_pblocks pblock_fab_sc] [get_cells -quiet [list \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y16_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X4Y17_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y16_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X6Y16_* \
]]

## Soft Fabric South-East Sector (X7..X9, Y9..Y16 + 5x1 Tile_X5Y17_NPU_ACCUM_S)
create_pblock pblock_fab_se
resize_pblock [get_pblocks pblock_fab_se] -add {CLOCKREGION_X3Y5:CLOCKREGION_X4Y6}
set_property IS_SOFT TRUE [get_pblocks pblock_fab_se]
add_cells_to_pblock [get_pblocks pblock_fab_se] [get_cells -quiet [list \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X5Y17_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X7Y16_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X8Y16_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y9_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y10_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y11_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y12_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y13_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y14_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y15_* \
    u_crocoscale_soc/efpga_subsystem_top_inst/fabric_inst/eFPGA_inst/Tile_X9Y16_* \
]]

## ------------------------------------------------------------------------------
## UltraScale+ Bitstream & Configuration Settings
## ------------------------------------------------------------------------------
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
