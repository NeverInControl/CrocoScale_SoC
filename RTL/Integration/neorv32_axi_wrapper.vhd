-- ================================================================================ --
-- neorv32_axi_wrapper.vhd
-- Wraps the custom NeoRV32 and XBUS-to-AXI4 bridge into a static shell for GHDL.
-- ================================================================================ --

library ieee;
use ieee.std_logic_1164.all;

-- Explicitly reference your library where neorv32_top lives
library neorv32;
use neorv32.neorv32_package.all;

entity neorv32_axi_wrapper is
  port (
    -- Global Control
    clk_i         : in  std_ulogic;
    rstn_i        : in  std_ulogic; -- Active-Low
    
    -- IO
    gpio_o        : out std_ulogic_vector(15 downto 0);
    gpio_i        : in  std_ulogic_vector(7 downto 0) := (others => '0');
    uart0_txd_o   : out std_ulogic;
    uart0_rxd_i   : in  std_ulogic;

    -- AXI4-Full Master Interface (No IDs - handled in SV)
    m_axi_awaddr  : out std_logic_vector(31 downto 0);
    m_axi_awlen   : out std_logic_vector(7 downto 0);
    m_axi_awsize  : out std_logic_vector(2 downto 0);
    m_axi_awburst : out std_logic_vector(1 downto 0);
    m_axi_awcache : out std_logic_vector(3 downto 0);
    m_axi_awprot  : out std_logic_vector(2 downto 0);
    m_axi_awvalid : out std_logic;
    m_axi_awready : in  std_logic;
    
    m_axi_wdata   : out std_logic_vector(31 downto 0);
    m_axi_wstrb   : out std_logic_vector(3 downto 0);
    m_axi_wlast   : out std_logic;
    m_axi_wvalid  : out std_logic;
    m_axi_wready  : in  std_logic;
    
    m_axi_bresp   : in  std_logic_vector(1 downto 0);
    m_axi_bvalid  : in  std_logic;
    m_axi_bready  : out std_logic;
    
    m_axi_araddr  : out std_logic_vector(31 downto 0);
    m_axi_arlen   : out std_logic_vector(7 downto 0);
    m_axi_arsize  : out std_logic_vector(2 downto 0);
    m_axi_arburst : out std_logic_vector(1 downto 0);
    m_axi_arcache : out std_logic_vector(3 downto 0);
    m_axi_arprot  : out std_logic_vector(2 downto 0);
    m_axi_arvalid : out std_logic;
    m_axi_arready : in  std_logic;
    
    m_axi_rdata   : in  std_logic_vector(31 downto 0);
    m_axi_rresp   : in  std_logic_vector(1 downto 0);
    m_axi_rlast   : in  std_logic;
    m_axi_rvalid  : in  std_logic;
    m_axi_rready  : out std_logic
  );
end entity;

architecture rtl of neorv32_axi_wrapper is

  -- Internal GPIO and XBUS signals
  signal con_gpio_in  : std_ulogic_vector(31 downto 0);
  signal con_gpio_out : std_ulogic_vector(31 downto 0);
  signal xbus_req     : xbus_req_t;
  signal xbus_rsp     : xbus_rsp_t;

begin

  con_gpio_in(31 downto 8) <= (others => '0');
  con_gpio_in(7 downto 0)  <= gpio_i;
  gpio_o      <= con_gpio_out(15 downto 0);

  -- -------------------------------------------------------------------------------------------
  -- NEORV32 CPU Complex Instantiation
  -- Configured for 9.218750 MHz system clock, full RISC-V scalar/bitmanip/Zfinx extensions,
  -- 8 KB I-Cache + 8 KB Write-Back D-Cache with 64-byte AXI4 bursts, and uncached MMIO
  -- boundary at 0x1000_0000 (eFPGA Manager, Slot CSRs, and internal IO).
  -- Zaamo/Zalrsc remain disabled on single-core AXI4 XBUS because xbus2axi4_bridge does not
  -- lock external AXI4 slaves; single-core software atomics stay coherent inside D-Cache.
  -- -------------------------------------------------------------------------------------------
  neorv32_inst: entity neorv32.neorv32_top
  generic map (
    -- General & Boot --
    CLOCK_FREQUENCY   => 9_218_750,
    BOOT_MODE_SELECT  => 0,

    -- RISC-V ISA Extensions --
    RISCV_ISA_C       => true,
    RISCV_ISA_Zcb     => true,
    RISCV_ISA_M       => true,
    RISCV_ISA_U       => true,
    RISCV_ISA_Zba     => true,
    RISCV_ISA_Zbb     => true,
    RISCV_ISA_Zbs     => true,
    RISCV_ISA_Zicond  => true,
    RISCV_ISA_Zfinx   => true,
    RISCV_ISA_Zicntr  => true,
    RISCV_ISA_Zihpm   => true,

    -- Execution & Performance Tuning --
    CPU_FAST_MUL_EN   => true,
    CPU_FAST_SHIFT_EN => true,
    HPM_NUM_CNTS      => 4,
    HPM_CNT_WIDTH     => 64,

    -- Memories, Caches & External Bus --
    IMEM_EN           => false,
    DMEM_EN           => false,
    ICACHE_EN         => true,
    ICACHE_NUM_BLOCKS => 128,
    DCACHE_EN         => true,
    DCACHE_NUM_BLOCKS => 128,
    CACHE_BLOCK_SIZE  => 64,
    CACHE_BURSTS_EN   => true,
    CACHE_UC_BASE     => x"10000000",
    XBUS_EN           => true,
    XBUS_TIMEOUT      => 2048,

    -- Peripherals --
    IO_GPIO_NUM       => 16,
    IO_CLINT_EN       => true,
    IO_UART0_EN       => true,
    IO_UART0_RX_FIFO  => 1024,
    IO_UART0_TX_FIFO  => 1024,
    IO_DMA_EN         => true,
    IO_DMA_DSC_FIFO   => 16,
    IO_GPTMR_NUM      => 4,
    IO_WDT_EN         => true
  )
  port map (
    clk_i       => clk_i,
    rstn_i      => rstn_i,

    gpio_o      => con_gpio_out,
    gpio_i      => con_gpio_in,
    uart0_txd_o => uart0_txd_o,
    uart0_rxd_i => uart0_rxd_i,

    xbus_cyc_o  => xbus_req.cyc,
    xbus_stb_o  => xbus_req.stb,
    xbus_we_o   => xbus_req.we,
    xbus_sel_o  => xbus_req.sel,
    xbus_adr_o  => xbus_req.addr,
    xbus_dat_o  => xbus_req.data,
    xbus_cti_o  => xbus_req.cti,
    xbus_tag_o  => xbus_req.tag,
    xbus_dat_i  => xbus_rsp.data,
    xbus_ack_i  => xbus_rsp.ack,
    xbus_err_i  => xbus_rsp.err
  );

  -- -------------------------------------------------------------------------------------------
  -- XBUS to AXI4-Full Bridge (16-beat / 64-byte bursts matching cache line size)
  -- -------------------------------------------------------------------------------------------
  axi_bridge_inst: entity work.xbus2axi4_bridge
  generic map (
    BURST_EN  => true,
    BURST_LEN => 64
  )
  port map (
    clk           => clk_i,
    resetn        => rstn_i,

    xbus_req_i    => xbus_req,
    xbus_rsp_o    => xbus_rsp,

    m_axi_awaddr  => m_axi_awaddr,
    m_axi_awlen   => m_axi_awlen,
    m_axi_awsize  => m_axi_awsize,
    m_axi_awburst => m_axi_awburst,
    m_axi_awcache => m_axi_awcache,
    m_axi_awprot  => m_axi_awprot,
    m_axi_awvalid => m_axi_awvalid,
    m_axi_awready => m_axi_awready,
    
    m_axi_wdata   => m_axi_wdata,
    m_axi_wstrb   => m_axi_wstrb,
    m_axi_wlast   => m_axi_wlast,
    m_axi_wvalid  => m_axi_wvalid,
    m_axi_wready  => m_axi_wready,
    
    m_axi_araddr  => m_axi_araddr,
    m_axi_arlen   => m_axi_arlen,
    m_axi_arsize  => m_axi_arsize,
    m_axi_arburst => m_axi_arburst,
    m_axi_arcache => m_axi_arcache,
    m_axi_arprot  => m_axi_arprot,
    m_axi_arvalid => m_axi_arvalid,
    m_axi_arready => m_axi_arready,
    
    m_axi_rdata   => m_axi_rdata,
    m_axi_rresp   => m_axi_rresp,
    m_axi_rlast   => m_axi_rlast,
    m_axi_rvalid  => m_axi_rvalid,
    m_axi_rready  => m_axi_rready,
    
    m_axi_bresp   => m_axi_bresp,
    m_axi_bvalid  => m_axi_bvalid,
    m_axi_bready  => m_axi_bready
  );

end architecture;