## ==============================================================================
## Physical & Timing Constraints for Digilent Nexys Video (Artix-7 XC7A200T)
## Target Part: xc7a200tsbg484-1
## ==============================================================================

## Clock signal definition (100 MHz -> 10ns period)
create_clock -period 10.000 -name sys_clk_pin -waveform {0.000 5.000} -add [get_ports clk_i]

## 100 MHz Clock
set_property PACKAGE_PIN R4 [get_ports clk_i]
set_property IOSTANDARD LVCMOS33 [get_ports clk_i]

## Reset (Using Slide Switch 0: Up = Run, Down = Reset)
set_property PACKAGE_PIN E22 [get_ports rstn_i]
set_property IOSTANDARD LVCMOS12 [get_ports rstn_i]

## UART (USB RS-232 bridge)
# FPGA TX (AA19) connects to PC RX
set_property PACKAGE_PIN AA19 [get_ports uart0_txd_o]
set_property IOSTANDARD LVCMOS33 [get_ports uart0_txd_o]
# FPGA RX (V18) connects to PC TX
set_property PACKAGE_PIN V18 [get_ports uart0_rxd_i]
set_property IOSTANDARD LVCMOS33 [get_ports uart0_rxd_i]

## LEDs (gpio_o[7:0])
set_property PACKAGE_PIN T14 [get_ports {gpio_o[0]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[0]}]
set_property PACKAGE_PIN T15 [get_ports {gpio_o[1]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[1]}]
set_property PACKAGE_PIN T16 [get_ports {gpio_o[2]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[2]}]
set_property PACKAGE_PIN U16 [get_ports {gpio_o[3]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[3]}]
set_property PACKAGE_PIN V15 [get_ports {gpio_o[4]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[4]}]
set_property PACKAGE_PIN W16 [get_ports {gpio_o[5]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[5]}]
set_property PACKAGE_PIN W15 [get_ports {gpio_o[6]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[6]}]
set_property PACKAGE_PIN Y13 [get_ports {gpio_o[7]}]
set_property IOSTANDARD LVCMOS25 [get_ports {gpio_o[7]}]

## Pmod Header JA (8-bit Bidirectional eFPGA Fabric I/O)
set_property PACKAGE_PIN AB22 [get_ports {ja[0]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[0]}]
set_property PACKAGE_PIN AB21 [get_ports {ja[1]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[1]}]
set_property PACKAGE_PIN AB20 [get_ports {ja[2]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[2]}]
set_property PACKAGE_PIN AB18 [get_ports {ja[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[3]}]
set_property PACKAGE_PIN Y21 [get_ports {ja[4]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[4]}]
set_property PACKAGE_PIN AA21 [get_ports {ja[5]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[5]}]
set_property PACKAGE_PIN AA20 [get_ports {ja[6]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[6]}]
set_property PACKAGE_PIN AA18 [get_ports {ja[7]}]
set_property IOSTANDARD LVCMOS33 [get_ports {ja[7]}]

## Pmod Header JB (eFPGA BitBang Configuration: s_clk on jb[0], s_data on jb[1])
set_property PACKAGE_PIN V8 [get_ports {jb[0]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[0]}]
set_property PULLDOWN true [get_ports {jb[0]}]

set_property PACKAGE_PIN V9 [get_ports {jb[1]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[1]}]
set_property PULLDOWN true [get_ports {jb[1]}]

set_property PACKAGE_PIN W7 [get_ports {jb[2]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[2]}]
set_property PULLDOWN true [get_ports {jb[2]}]

set_property PACKAGE_PIN V7 [get_ports {jb[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[3]}]
set_property PULLDOWN true [get_ports {jb[3]}]

set_property PACKAGE_PIN Y7 [get_ports {jb[4]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[4]}]
set_property PULLDOWN true [get_ports {jb[4]}]

set_property PACKAGE_PIN Y8 [get_ports {jb[5]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[5]}]
set_property PULLDOWN true [get_ports {jb[5]}]

set_property PACKAGE_PIN W9 [get_ports {jb[6]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[6]}]
set_property PULLDOWN true [get_ports {jb[6]}]

set_property PACKAGE_PIN Y9 [get_ports {jb[7]}]
set_property IOSTANDARD LVCMOS33 [get_ports {jb[7]}]
set_property PULLDOWN true [get_ports {jb[7]}]

## Configuration options for Nexys Video
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property CFGBVS VCCO [current_design]
