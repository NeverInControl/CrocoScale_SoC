#ifndef EFPGA_SUBSYSTEM_HAL_H
#define EFPGA_SUBSYSTEM_HAL_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

/**
 * @brief Clear latched global configuration status flags and/or bitstream word counter.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param clear_axi_configured Clear latched AXI_CONFIGURED flag.
 * @param clear_uart_configured Clear latched UART_CONFIGURED flag.
 * @param clear_config_count Reset CONFIG_COUNT word counter to 0.
 */
void efpga_subsystem_clear_config_status(uintptr_t mgr_base,
                                         bool clear_axi_configured,
                                         bool clear_uart_configured,
                                         bool clear_config_count);

#ifdef __cplusplus
extern "C" {
#endif

/* ===============================================================================================
 * Subsystem Interconnect Memory Map Overview
 *
 * 1. Subsystem Manager Port (s_axil_mgr @ mgr_base):
 *    --------------------------------------------------------------------------------------------
 *    Offset Range     | Region Name            | Description
 *    --------------------------------------------------------------------------------------------
 *    0x0000 - 0x0010  | Global Management      | Identification, config FSM status/clears, bitstream streaming
 *    0x0014 - 0x0FFF  | Reserved Gap           | Unused (padding to slot boundary)
 *    0x1000 - 0x1014  | Slot Control & Status  | Soft resets, decoupling, status flags, fault clears, debug I/O
 *    0x1018 - 0x1027  | PMP Regions 0..1       | 2 Base/Limit pairs (8 bytes per region, 16B total)
 *                       - Region 0 Base        : mgr_base + 0x1018 (PFN [31:12], bits [11:2] trunc)
 *                       - Region 0 Limit       : mgr_base + 0x101C (PFN [31:12], bits [11:2] trunc)
 *                       - Region 1 Base        : mgr_base + 0x1020 (PFN [31:12], bits [11:2] trunc)
 *                       - Region 1 Limit       : mgr_base + 0x1024 (PFN [31:12], bits [11:2] trunc)
 *    0x01028 - 0x0FFFF | Unmapped PMP / Slots   | Reads return 0xBAD00002 / 0xBAD00003
 *    0x10000 - 0x1FFFF | Bitstream DMA Window   | 64 KB wildcarded INCR burst aperture for bitstream loading
 *    0x20000 - 0x3FFFF | Unmapped / Reserved    | Reads return 0xBAD00003
 *
 *    [!] PMP Security Lock:
 *        PMP registers are hardware write-protected. Writes are ignored unless the slot is
 *        actively decoupled via efpga_subsystem_decouple().
 *
 *    [!] 4KB Page Alignment & Address Truncation:
 *        Hardware enforces 4KB page granularity (PAGE_GRANULARITY = 1). When programming BASE
 *        and LIMIT, the hardware comparator stores only the upper 20 bits (Page Frame Number,
 *        address[31:12]) and the lower 2 control bits [1:0]. Bits [11:2] are discarded by
 *        hardware and read back as zero.
 *
 * 2. Fabric User Port (s_axil_ctrl @ fabric_base):
 *    --------------------------------------------------------------------------------------------
 *    Offset Range     | Region Name            | Description
 *    --------------------------------------------------------------------------------------------
 *    0x0000 - 0xFFFF  | User Fabric Design     | Direct MMIO access to accelerator inside eFPGA
 * =============================================================================================== */

/* ===============================================================================================
 * Hardware Configuration Constants
 * =============================================================================================== */

#define EFPGA_SUBSYSTEM_HW_VERSION_MASK       0xFFF00000U
#define EFPGA_SUBSYSTEM_HW_VERSION_MAGIC      0xFAB00000U
#define EFPGA_PMP_NUM_REGIONS                 2U
#define EFPGA_PMP_PAGE_SIZE                   4096U
#define EFPGA_PMP_PAGE_MASK                   (~(uint32_t)(EFPGA_PMP_PAGE_SIZE - 1U))

/* ===============================================================================================
 * Register Offset Definitions (Relative to mgr_base)
 * =============================================================================================== */

/* Global Management Registers (0x0000 - 0x0010) */
#define EFPGA_REG_HW_VERSION                  0x0000U  /**< Hardware version ID & magic (RO) */
#define EFPGA_REG_GLOBAL_CTRL                 0x0004U  /**< Global configuration FSM status flags (RO) */
#define EFPGA_REG_CONFIG_DATA                 0x0008U  /**< Bitstream stream port (WO, translates LE CPU words to BE frames) */
#define EFPGA_REG_CONFIG_COUNT                0x000CU  /**< Bitstream word count monitor (RO) */
#define EFPGA_REG_GLOBAL_CLR                  0x0010U  /**< Global configured status & counter clear strobe (WO) */

/* Slot Control & Status Registers (0x1000 - 0x1014) */
#define EFPGA_REG_SLOT_RESET                  0x1000U  /**< Reserved slot reset aperture (RO 0; external SoC reset controller owns resets) */
#define EFPGA_REG_SLOT_CTRL                   0x1004U  /**< Slot isolation & module enables (RW; WB bridge bits [25:24] require decoupled slot) */
#define EFPGA_REG_SLOT_STATUS                 0x1008U  /**< Slot activity & fault flags (RO) */
#define EFPGA_REG_FAULT_CLEAR                 0x100CU  /**< Latched fault clear strobe (WO W1C matching SLOT_STATUS fault bits) */
#define EFPGA_REG_DEBUG_OUT                   0x1010U  /**< Static debug output to fabric (RW) */
#define EFPGA_REG_DEBUG_IN                    0x1014U  /**< Static debug input from fabric (RO; clamped to 0 while decoupled) */

/* Physical Memory Protection (PMP) Region Offsets (0x1018 - 0x1024) */
#define EFPGA_REG_PMP_BASE(region)            (0x1018U + ((uint32_t)(region) * 0x08U))
#define EFPGA_REG_PMP_LIMIT(region)           (0x101CU + ((uint32_t)(region) * 0x08U))

/* Bitstream INCR DMA Window (0x10000 - 0x1FFFF) */
#define EFPGA_REG_CONFIG_DMA_WINDOW           0x10000U /**< 64 KB wildcarded INCR DMA bitstream window base (WO) */
#define EFPGA_CONFIG_DMA_WINDOW_SIZE          0x10000U /**< 65,536 bytes (16,384 32-bit words) */

/* ===============================================================================================
 * Memory-Mapped Register Layout (Unified MMIO Struct)
 * =============================================================================================== */

/**
 * @brief Complete eFPGA Subsystem Manager Memory-Mapped Register Map.
 * Provides direct struct-based access with explicit hardware address offsets.
 */
typedef volatile struct __attribute__((packed, aligned(4))) {
    /* Global Management Registers (0x0000 - 0x0010) */
    uint32_t HW_VERSION;            /* mgr_base + 0x0000: Hardware Version ID & Magic (RO) */
    uint32_t GLOBAL_CTRL;           /* mgr_base + 0x0004: Global Configuration Status Flags (RO) */
    uint32_t CONFIG_DATA;           /* mgr_base + 0x0008: Bitstream Stream FIFO Data (WO, LE to BE auto-translation) */
    uint32_t CONFIG_COUNT;          /* mgr_base + 0x000C: Bitstream Word Counter (RO) */
    uint32_t GLOBAL_CLR;            /* mgr_base + 0x0010: Global Configured Flags & Counter Clear Strobe (WO) */

    /* Reserved Gap to Slot 0 (0x0014 - 0x0FFF) */
    const uint32_t __res0[1019];    /* mgr_base + 0x0014: 4,076 bytes padding to 0x1000 */

    /* Slot Control & Status (0x1000 - 0x1014) */
    uint32_t SLOT_RESET;            /* mgr_base + 0x1000: Reserved Slot Reset Aperture (RO 0; external reset controller owns resets) */
    uint32_t SLOT_CTRL;             /* mgr_base + 0x1004: Slot Control & Feature Enables (RW) */
    uint32_t SLOT_STATUS;           /* mgr_base + 0x1008: Slot Status & Activity Flags (RO) */
    uint32_t FAULT_CLEAR;           /* mgr_base + 0x100C: Fault Clear Strobe (WO W1C) */
    uint32_t DEBUG_OUT;             /* mgr_base + 0x1010: Static Debug Output to Fabric (RW) */
    uint32_t DEBUG_IN;              /* mgr_base + 0x1014: Static Debug Input from Fabric (RO, 0 while decoupled) */

    /* Physical Memory Protection (PMP) Regions 0..1 (0x1018 - 0x1027) */
    struct {
        uint32_t BASE;              /* mgr_base + 0x1018 + (r * 8): Base 4KB PFN [31:12] & Flags [1:0] */
        uint32_t LIMIT;             /* mgr_base + 0x101C + (r * 8): Limit 4KB PFN [31:12] & Security [1:0] */
    } PMP[EFPGA_PMP_NUM_REGIONS];
} mmio_efpga_manager_t;

/* ===============================================================================================
 * Hardware Handles & Port Accessors
 * =============================================================================================== */

/**
 * @brief Obtain a typed pointer to the eFPGA Manager registers at the given interconnect base address.
 */
#define EFPGA_MGR(base_addr) ((mmio_efpga_manager_t *)(uintptr_t)(base_addr))

/**
 * @brief Obtain a pointer to the eFPGA Fabric User Port (s_axil_ctrl) at the given interconnect base address.
 * Use this pointer to exchange data directly with user accelerators instantiated in the fabric.
 */
#define EFPGA_FABRIC_PORT(fabric_base_addr) ((volatile uint32_t *)(uintptr_t)(fabric_base_addr))

/**
 * @brief Obtain a pointer to the 64 KB wildcarded INCR DMA Bitstream Window (mgr_base + 0x10000).
 * Use this base address for DMA engines that only support incrementing (INCR) burst transfers.
 */
#define EFPGA_CONFIG_DMA_PORT(base_addr) ((volatile uint32_t *)((uintptr_t)(base_addr) + EFPGA_REG_CONFIG_DMA_WINDOW))

/* ===============================================================================================
 * Register Bitfield Definitions
 * =============================================================================================== */

/**
 * @brief GLOBAL_CTRL register bit positions (mgr_base + 0x0004, RO).
 */
enum efpga_global_ctrl_bits {
    EFPGA_GLOBAL_CTRL_AXI_CFG_IN_PROGRESS  = (1U << 0),  /**< AXI parallel configuration in progress (RO) */
    EFPGA_GLOBAL_CTRL_UART_CFG_IN_PROGRESS = (1U << 1),  /**< External UART configuration in progress (RO) */
    EFPGA_GLOBAL_CTRL_AXI_CONFIGURED       = (1U << 2),  /**< At least one valid AXI bitstream completed since reset/clear (RO) */
    EFPGA_GLOBAL_CTRL_UART_CONFIGURED      = (1U << 3),  /**< At least one valid UART bitstream completed since reset/clear (RO) */
    EFPGA_GLOBAL_CTRL_LAST_CFG_SRC_UART    = (1U << 4),  /**< Source of last completed bitstream: 0 = AXI, 1 = UART (RO) */
    EFPGA_GLOBAL_CTRL_CFG_FSM_STATE_SHIFT  = 5U,         /**< Direct ConfigFSM state shift (0=UNSYNCED, 1=SYNC_HDR, 2=WRITE_DATA) */
    EFPGA_GLOBAL_CTRL_CFG_FSM_STATE_MASK   = (0x3U << 5) /**< Direct ConfigFSM state bitmask (RO) */
};

/**
 * @brief GLOBAL_CLR register bit positions (mgr_base + 0x0010, WO clear strobe).
 */
enum efpga_global_clr_bits {
    EFPGA_GLOBAL_CLR_AXI_CONFIGURED        = (1U << 2),  /**< Clear latched AXI_CONFIGURED flag */
    EFPGA_GLOBAL_CLR_UART_CONFIGURED       = (1U << 3),  /**< Clear latched UART_CONFIGURED flag */
    EFPGA_GLOBAL_CLR_CONFIG_COUNT          = (1U << 7)   /**< Reset CONFIG_COUNT word counter to 0 */
};

/**
 * @brief Legacy SLOT_RESET bit definitions (mgr_base + 0x1000).
 * Retained for source compatibility; hardware reads back 0x00000000 and ignores writes
 * because slot, fabric, and NPU resets are driven by the external SoC reset controller.
 */
enum efpga_slot_reset_bits {
    EFPGA_SLOT_RESET_FABRIC_0          = (1U << 0),  /**< Fabric soft reset line 0 */
    EFPGA_SLOT_RESET_FABRIC_1          = (1U << 1),  /**< Fabric soft reset line 1 */
    EFPGA_SLOT_RESET_FABRIC_2          = (1U << 2),  /**< Fabric soft reset line 2 */
    EFPGA_SLOT_RESET_FABRIC_3          = (1U << 3),  /**< Fabric soft reset line 3 */
    EFPGA_SLOT_RESET_FABRIC_MASK       = (0xFU << 0),/**< All 4 fabric soft reset lines */
    EFPGA_SLOT_RESET_NPU               = (1U << 4),  /**< Hardened NPU complex soft reset */
    EFPGA_SLOT_RESET_WDOG              = (1U << 16), /**< Bus watchdogs soft reset & fault clear */
    EFPGA_SLOT_RESET_BRIDGE_CTRL       = (1U << 24), /**< Control bridge (AXI-to-Wishbone / dec) soft reset */
    EFPGA_SLOT_RESET_BRIDGE_DMA        = (1U << 25), /**< DMA bridge (Wishbone-to-AXI / dec) soft reset */
    EFPGA_SLOT_RESET_ALL_MASK          = (EFPGA_SLOT_RESET_FABRIC_MASK | EFPGA_SLOT_RESET_NPU | \
                                          EFPGA_SLOT_RESET_WDOG | EFPGA_SLOT_RESET_BRIDGE_CTRL | \
                                          EFPGA_SLOT_RESET_BRIDGE_DMA)
};

/**
 * @brief SLOT_CTRL register bit positions (mgr_base + 0x1004).
 */
enum efpga_slot_ctrl_bits {
    EFPGA_SLOT_CTRL_DECOUPLE_REQ       = (1U << 0),
    EFPGA_SLOT_CTRL_DECOUPLE_FORCE     = (1U << 1),
    EFPGA_SLOT_CTRL_USR_IRQ_EN         = (1U << 2),
    EFPGA_SLOT_CTRL_PMOD_EN            = (1U << 3),
    EFPGA_SLOT_CTRL_PMP_EN             = (1U << 8),
    EFPGA_SLOT_CTRL_AWPROT_SHIFT       = 10U,
    EFPGA_SLOT_CTRL_AWPROT_MASK        = (0x7U << 10),
    EFPGA_SLOT_CTRL_ARPROT_SHIFT       = 13U,
    EFPGA_SLOT_CTRL_ARPROT_MASK        = (0x7U << 13),
    EFPGA_SLOT_CTRL_WDOG_DM_EN         = (1U << 16),
    EFPGA_SLOT_CTRL_WDOG_CS_EN         = (1U << 17),
    EFPGA_SLOT_CTRL_WDOG_DS_EN         = (1U << 18),
    EFPGA_SLOT_CTRL_WDOG_CM_EN         = (1U << 19),
    EFPGA_SLOT_CTRL_WB_SLAVE_EN        = (1U << 24),
    EFPGA_SLOT_CTRL_WB_MASTER_EN       = (1U << 25)
};

/**
 * @brief SLOT_STATUS register bit positions (mgr_base + 0x1008).
 */
enum efpga_slot_status_bits {
    EFPGA_SLOT_STATUS_IS_DECOUPLED     = (1U << 0),
    EFPGA_SLOT_STATUS_HOST_ACT         = (1U << 1),
    EFPGA_SLOT_STATUS_DMA_ACT          = (1U << 2),
    EFPGA_SLOT_STATUS_PMP_R_FAULT      = (1U << 8),
    EFPGA_SLOT_STATUS_PMP_W_FAULT      = (1U << 9),
    EFPGA_SLOT_STATUS_WDOG_DM_PR       = (1U << 16),
    EFPGA_SLOT_STATUS_WDOG_DM_TO       = (1U << 17),
    EFPGA_SLOT_STATUS_WDOG_CS_PR       = (1U << 18),
    EFPGA_SLOT_STATUS_WDOG_CS_TO       = (1U << 19),
    EFPGA_SLOT_STATUS_WDOG_SOC         = (1U << 20),
    EFPGA_SLOT_STATUS_WDOG_ALL_MASK    = (0x1FU << 16)
};

/**
 * @brief Physical Memory Protection permission and attribute bits (stored in bits [1:0]).
 */
enum efpga_pmp_cfg_bits {
    EFPGA_PMP_BASE_READ_EN             = (1U << 0),  /**< In BASE[0]: Enable fabric DMA reads */
    EFPGA_PMP_BASE_WRITE_EN            = (1U << 1),  /**< In BASE[1]: Enable fabric DMA writes */
    EFPGA_PMP_LIMIT_PRIV_REQ           = (1U << 0),  /**< In LIMIT[0]: Require privileged AXI transfer */
    EFPGA_PMP_LIMIT_SEC_REQ            = (1U << 1)   /**< In LIMIT[1]: Require secure AXI transfer */
};

/* ===============================================================================================
 * Data Structures
 * =============================================================================================== */

/**
 * @brief Memory buffer fragment for scatter-gather bitstream streaming.
 */
typedef struct {
    const uint8_t *data;
    size_t bin_size;
} efpga_subsystem_fragment_t;

/**
 * @brief Synthesized subsystem hardware features discovered dynamically at runtime.
 */
typedef struct {
    bool has_pmp;
    bool has_wb_slave;
    bool has_wb_master;
    bool has_wdog_dma_master;
    bool has_wdog_ctrl_slave;
    bool has_wdog_dma_slave;
    bool has_wdog_ctrl_master;
    uint8_t num_pmp_regions;
} efpga_subsystem_capabilities_t;

/**
 * @brief Runtime slot status snapshot.
 */
typedef struct {
    bool is_decoupled;
    bool host_active;
    bool dma_active;
    bool pmp_read_fault;
    bool pmp_write_fault;
    bool wdog_fault;
} efpga_subsystem_slot_state_t;

/* ===============================================================================================
 * Driver API Functions
 * =============================================================================================== */

/**
 * @brief Initialize the eFPGA Subsystem driver and verify hardware presence.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @return Hardware version ID on success, or 0 on communication failure.
 */
uint32_t efpga_subsystem_init(uintptr_t mgr_base);

/**
 * @brief Dynamically probe synthesized hardware features.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param caps Output capabilities structure.
 * @return 0 on success, negative error code on invalid parameters.
 */
int efpga_subsystem_get_capabilities(uintptr_t mgr_base, efpga_subsystem_capabilities_t *caps);

/**
 * @brief Decouple the eFPGA fabric from the system interconnect.
 * Must be asserted prior to configuring PMP regions or streaming bitstreams.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param force Force immediate isolation without waiting for pending in-flight transactions.
 * @param timeout_cycles Maximum polling iterations waiting for bus transactions to complete.
 * @return 0 on success, -1 on timeout.
 */
int efpga_subsystem_decouple(uintptr_t mgr_base, bool force, uint32_t timeout_cycles);

/**
 * @brief Re-couple the eFPGA fabric to the system interconnect following configuration.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 */
void efpga_subsystem_recouple(uintptr_t mgr_base);

/**
 * @brief Stream a contiguous binary bitstream into configuration memory.
 * Isolates the fabric, streams the configuration words (verifying CONFIG_COUNT), and restores coupling.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param bitstream_bytes Pointer to raw bitstream bytes.
 * @param byte_count Total size of the bitstream in bytes.
 * @return 0 on success, negative error code on failure.
 */
int efpga_subsystem_load_bitstream(uintptr_t mgr_base, const uint8_t *bitstream_bytes, size_t byte_count);

/**
 * @brief Scatter-gather bitstream streaming for fragmented memory buffers.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param fragments Array of bitstream fragments.
 * @param num_fragments Number of fragments in the array.
 * @return 0 on success, negative error code on failure.
 */
int efpga_subsystem_load_fragments(uintptr_t mgr_base,
                                   const efpga_subsystem_fragment_t *fragments,
                                   size_t num_fragments);

/**
 * @brief Legacy slot soft-reset helper (no-op on hardware where external SoC reset controller owns resets).
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param assert_reset True to write reset mask to 0x1000, False to clear.
 */
void efpga_subsystem_set_soft_reset(uintptr_t mgr_base, bool assert_reset);

/**
 * @brief Assert or release the slot soft reset mask.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param reset_mask Bitmask of subsystems to hold in reset (see efpga_slot_reset_bits).
 */
void efpga_subsystem_set_slot_reset(uintptr_t mgr_base, uint32_t reset_mask);

/**
 * @brief Read back the current slot soft reset register value.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @return 32-bit active reset mask.
 */
uint32_t efpga_subsystem_get_slot_reset(uintptr_t mgr_base);

/**
 * @brief Read runtime slot status snapshot (decoupling state, bus activity, fault flags).
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param state Output slot state structure.
 * @return 0 on success, negative error code on invalid parameters.
 */
int efpga_subsystem_get_slot_state(uintptr_t mgr_base, efpga_subsystem_slot_state_t *state);

/**
 * @brief Clear latched fault flags (watchdog timeouts, PMP violations).
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param clear_pmp_r Clear PMP read violations.
 * @param clear_pmp_w Clear PMP write violations.
 * @param clear_wdog Clear all watchdog timeouts.
 */
void efpga_subsystem_clear_faults(uintptr_t mgr_base,
                                  bool clear_pmp_r, bool clear_pmp_w, bool clear_wdog);

/**
 * @brief Configure a Physical Memory Protection (PMP) region.
 *
 * Requirements & Constraints:
 * 1. The slot MUST be actively decoupled before calling this function (hardware security lock).
 * 2. Addresses must be 4KB page-aligned. Hardware comparator operates on Page Frame Numbers
 *    (bits [31:12]). In-page offset bits [11:2] are truncated by hardware and read back as zero.
 *
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param region Region index (0 or 1).
 * @param start_addr Base physical address (automatically masked to 4KB page boundary).
 * @param end_addr Limit physical address (automatically masked to 4KB page boundary).
 * @param read_en Allow fabric DMA reads.
 * @param write_en Allow fabric DMA writes.
 * @param req_priv Require privileged AXI access.
 * @param req_sec Require secure AXI access.
 * @return 0 on success, -1 on invalid parameters, -2 if slot is not decoupled (security lock).
 */
int efpga_subsystem_set_pmp_region(uintptr_t mgr_base, uint32_t region,
                                   uint32_t start_addr, uint32_t end_addr,
                                   bool read_en, bool write_en, bool req_priv, bool req_sec);

/**
 * @brief Write to the static debug output register.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param val 32-bit value driven to the fabric debug input wires.
 */
void efpga_subsystem_write_debug_io(uintptr_t mgr_base, uint32_t val);

/**
 * @brief Read from the static debug input register.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @return 32-bit value captured from the fabric debug output wires.
 */
uint32_t efpga_subsystem_read_debug_io(uintptr_t mgr_base);

/**
 * @brief Configure slot AXI DMA protection bits (AxPROT).
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param awprot 3-bit AWPROT attribute value driven onto fabric DMA write requests.
 * @param arprot 3-bit ARPROT attribute value driven onto fabric DMA read requests.
 * @return 0 on success, negative error code on invalid parameters.
 */
int efpga_subsystem_set_dma_prot(uintptr_t mgr_base, uint8_t awprot, uint8_t arprot);

/**
 * @brief Read configured slot AXI DMA protection bits (AxPROT).
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param awprot Output pointer for AWPROT.
 * @param arprot Output pointer for ARPROT.
 * @return 0 on success, negative error code on invalid parameters.
 */
int efpga_subsystem_get_dma_prot(uintptr_t mgr_base, uint8_t *awprot, uint8_t *arprot);

/**
 * @brief Clear latched global configuration status flags and/or bitstream word counter.
 * @param mgr_base Interconnect base address of the eFPGA Subsystem Manager.
 * @param clear_axi_configured Clear latched AXI_CONFIGURED flag.
 * @param clear_uart_configured Clear latched UART_CONFIGURED flag.
 * @param clear_config_count Reset CONFIG_COUNT word counter to 0.
 */
void efpga_subsystem_clear_config_status(uintptr_t mgr_base,
                                         bool clear_axi_configured,
                                         bool clear_uart_configured,
                                         bool clear_config_count);

#ifdef __cplusplus
}
#endif

#endif /* EFPGA_SUBSYSTEM_HAL_H */
