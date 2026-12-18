#ifndef EFPGA_SUBSYSTEM_HAL_H
#define EFPGA_SUBSYSTEM_HAL_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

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
 *    0x0000 - 0x0014  | Global Management      | ID, reserved GLOBAL_CTRL, bitstream port, config status/clears
 *    0x0018 - 0x0FFF  | Reserved Gap           | Unmapped (reads return 0xBAD00000)
 *    0x1000 - 0x1014  | Slot Control & Status  | Reserved reset, decoupling, status/faults, fault clears, debug I/O
 *    0x1018 - 0x1027  | PMP Regions 0..1       | 2 Base/Limit pairs (8 bytes per region, 16B total)
 *                       - Region 0 Base        : mgr_base + 0x1018 (PFN [31:12], bits [11:2] trunc)
 *                       - Region 0 Limit       : mgr_base + 0x101C (PFN [31:12], bits [11:2] trunc)
 *                       - Region 1 Base        : mgr_base + 0x1020 (PFN [31:12], bits [11:2] trunc)
 *                       - Region 1 Limit       : mgr_base + 0x1024 (PFN [31:12], bits [11:2] trunc)
 *    0x01028 - 0x0FFFF | Unmapped PMP / Slots   | Reads return 0xBAD00002 / 0xBAD00003
 *    0x10000 - 0x1FFFF | Bitstream DMA Window   | 64 KB wildcarded INCR burst aperture for bitstream loading
 *    0x20000 - 0x3FFFF | Unmapped / Reserved    | Reads return 0xBAD00003
 *
 *    [!] Decouple-Gated Configuration Lock:
 *        SLOT_CTRL[5:4] (WB bridge enables), [8] (PMP_EN), [15:10] (DMA AxPROT), [19:16]
 *        (watchdog enables), and all PMP_BASE/LIMIT registers are hardware write-protected.
 *        Writes are ignored unless the slot is actively decoupled via efpga_subsystem_decouple().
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

/* Global Management Registers (0x0000 - 0x0014) */
#define EFPGA_REG_HW_VERSION                  0x0000U  /**< Hardware version ID & magic (RO) */
#define EFPGA_REG_GLOBAL_CTRL                 0x0004U  /**< Reserved global control aperture (RO 0) */
#define EFPGA_REG_CONFIG_DATA                 0x0008U  /**< Bitstream stream port (WO, WSTRB zero-masked, LE->BE swap) */
#define EFPGA_REG_CONFIG_COUNT                0x000CU  /**< Bitstream word count monitor (RO) */
#define EFPGA_REG_CONFIG_STATUS               0x0010U  /**< Global configuration FSM & source status flags (RO) */
#define EFPGA_REG_CONFIG_CLR                  0x0014U  /**< Global configured flags & word counter clear strobe (WO) */

/* Slot Control & Status Registers (0x1000 - 0x1014) */
#define EFPGA_REG_SLOT_RESET                  0x1000U  /**< Reserved slot reset aperture (RO 0; external SoC reset controller owns resets) */
#define EFPGA_REG_SLOT_CTRL                   0x1004U  /**< Slot isolation & feature enables (RW; [5:4],[8],[15:10],[19:16] require decoupled slot) */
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
    /* Global Management Registers (0x0000 - 0x0014) */
    uint32_t HW_VERSION;            /* mgr_base + 0x0000: Hardware Version ID & Magic (RO) */
    uint32_t GLOBAL_CTRL;           /* mgr_base + 0x0004: Reserved Global Control (RO 0) */
    uint32_t CONFIG_DATA;           /* mgr_base + 0x0008: Bitstream Stream Data (WO, WSTRB zero-masked, LE->BE) */
    uint32_t CONFIG_COUNT;          /* mgr_base + 0x000C: Bitstream Word Counter (RO) */
    uint32_t CONFIG_STATUS;         /* mgr_base + 0x0010: Configuration FSM & Source Status Flags (RO) */
    uint32_t CONFIG_CLR;            /* mgr_base + 0x0014: Configured Flags & Counter Clear Strobe (WO) */

    /* Reserved Gap to Slot 0 (0x0018 - 0x0FFF) */
    const uint32_t __res0[1018];    /* mgr_base + 0x0018: 4,072 bytes padding to 0x1000 */

    /* Slot Control & Status (0x1000 - 0x1014) */
    uint32_t SLOT_RESET;            /* mgr_base + 0x1000: Reserved Slot Reset Aperture (RO 0; external reset controller owns resets) */
    uint32_t SLOT_CTRL;             /* mgr_base + 0x1004: Slot Control & Feature Enables (RW) */
    uint32_t SLOT_STATUS;           /* mgr_base + 0x1008: Slot Status, Activity & Fault Flags (RO) */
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

#define EFPGA_MGR(base_addr) ((mmio_efpga_manager_t *)(uintptr_t)(base_addr))
#define EFPGA_FABRIC_PORT(fabric_base_addr) ((volatile uint32_t *)(uintptr_t)(fabric_base_addr))
#define EFPGA_CONFIG_DMA_PORT(base_addr) ((volatile uint32_t *)((uintptr_t)(base_addr) + EFPGA_REG_CONFIG_DMA_WINDOW))

/* ===============================================================================================
 * Register Bitfield Definitions
 * =============================================================================================== */

/**
 * @brief ConfigFSM state encodings reported in CONFIG_STATUS[6:5].
 */
enum efpga_config_fsm_state {
    EFPGA_CONFIG_FSM_UNSYNCED             = 0U,         /**< Idle / awaiting SyncWord (0xFAB0_FAB1) */
    EFPGA_CONFIG_FSM_SYNC_HEADER          = 1U,         /**< Reading frame address / desync header */
    EFPGA_CONFIG_FSM_WRITE_DATA           = 2U,         /**< Shifting configuration frame payload words */
    EFPGA_CONFIG_FSM_WAIT_STROBE          = 3U          /**< Backpressuring AXI while FrameStrobe settles */
};

/**
 * @brief Bare-metal HAL status and error return codes.
 */
enum efpga_hal_err {
    EFPGA_OK                              =  0,
    EFPGA_ERR_INVALID_ARG                 = -1,
    EFPGA_ERR_DECOUPLE_TIMEOUT            = -2,         /**< Decoupler did not settle or slot is live */
    EFPGA_ERR_WORD_COUNT                  = -3,         /**< CONFIG_COUNT mismatch after streaming */
    EFPGA_ERR_UART_BUSY                   = -4,         /**< External UART config active or preempted AXI */
    EFPGA_ERR_CONFIG_INCOMPLETE           = -5,         /**< ConfigFSM did not complete cleanly */
    EFPGA_ERR_FAULT_LOCKED                = -6,         /**< Latched PMP/WDOG faults prevented recoupling */
    EFPGA_ERR_NOT_SUPPORTED               = -7          /**< Feature parameterized out in silicon */
};

/**
 * @brief CONFIG_STATUS register bit positions (mgr_base + 0x0010, RO).
 */
enum efpga_config_status_bits {
    EFPGA_CONFIG_STATUS_AXI_IN_PROGRESS   = (1U << 0),  /**< AXI parallel configuration in progress (RO) */
    EFPGA_CONFIG_STATUS_UART_IN_PROGRESS  = (1U << 1),  /**< External UART configuration in progress (RO) */
    EFPGA_CONFIG_STATUS_AXI_CONFIGURED    = (1U << 2),  /**< Valid AXI bitstream completed since reset/clear (RO) */
    EFPGA_CONFIG_STATUS_UART_CONFIGURED   = (1U << 3),  /**< Valid UART bitstream completed since reset/clear (RO) */
    EFPGA_CONFIG_STATUS_LAST_SRC_UART     = (1U << 4),  /**< Source of last completed bitstream: 0 = AXI, 1 = UART (RO) */
    EFPGA_CONFIG_STATUS_FSM_STATE_SHIFT   = 5U,         /**< Direct ConfigFSM state shift (0..3) */
    EFPGA_CONFIG_STATUS_FSM_STATE_MASK    = (0x3U << 5) /**< Direct ConfigFSM state bitmask (RO) */
};

/**
 * @brief CONFIG_CLR register bit positions (mgr_base + 0x0014, WO clear strobe).
 */
enum efpga_config_clr_bits {
    EFPGA_CONFIG_CLR_AXI_CONFIGURED       = (1U << 2),  /**< Clear latched AXI_CONFIGURED flag */
    EFPGA_CONFIG_CLR_UART_CONFIGURED      = (1U << 3),  /**< Clear latched UART_CONFIGURED flag */
    EFPGA_CONFIG_CLR_CONFIG_COUNT         = (1U << 7)   /**< Reset CONFIG_COUNT word counter to 0 */
};

/**
 * @brief Legacy SLOT_RESET bit definitions (mgr_base + 0x1000).
 * Retained for source compatibility; hardware reads back 0x00000000 and ignores writes
 * because slot and fabric resets are driven by the external SoC reset controller
 * (the hardened NPU complex is feed-forward and reset-free).
 */
enum efpga_slot_reset_bits {
    EFPGA_SLOT_RESET_FABRIC_0          = (1U << 0),
    EFPGA_SLOT_RESET_FABRIC_1          = (1U << 1),
    EFPGA_SLOT_RESET_FABRIC_2          = (1U << 2),
    EFPGA_SLOT_RESET_FABRIC_3          = (1U << 3),
    EFPGA_SLOT_RESET_FABRIC_MASK       = (0xFU << 0),
    EFPGA_SLOT_RESET_NPU               = (1U << 4),
    EFPGA_SLOT_RESET_WDOG              = (1U << 16),
    EFPGA_SLOT_RESET_BRIDGE_CTRL       = (1U << 24),
    EFPGA_SLOT_RESET_BRIDGE_DMA        = (1U << 25),
    EFPGA_SLOT_RESET_ALL_MASK          = (EFPGA_SLOT_RESET_FABRIC_MASK | EFPGA_SLOT_RESET_NPU | \
                                          EFPGA_SLOT_RESET_WDOG | EFPGA_SLOT_RESET_BRIDGE_CTRL | \
                                          EFPGA_SLOT_RESET_BRIDGE_DMA)
};

/**
 * @brief SLOT_CTRL register bit positions (mgr_base + 0x1004).
 * Bits [3:0] are live-writable; [5:4], [8], [15:10], and [19:16] require the slot to be decoupled.
 */
enum efpga_slot_ctrl_bits {
    EFPGA_SLOT_CTRL_DECOUPLE_REQ       = (1U << 0),
    EFPGA_SLOT_CTRL_DECOUPLE_FORCE     = (1U << 1),
    EFPGA_SLOT_CTRL_USR_IRQ_EN         = (1U << 2),
    EFPGA_SLOT_CTRL_PMOD_EN            = (1U << 3),
    EFPGA_SLOT_CTRL_WB_SLAVE_EN        = (1U << 4),
    EFPGA_SLOT_CTRL_WB_MASTER_EN       = (1U << 5),
    EFPGA_SLOT_CTRL_PMP_EN             = (1U << 8),
    EFPGA_SLOT_CTRL_AWPROT_SHIFT       = 10U,
    EFPGA_SLOT_CTRL_AWPROT_MASK        = (0x7U << 10),
    EFPGA_SLOT_CTRL_ARPROT_SHIFT       = 13U,
    EFPGA_SLOT_CTRL_ARPROT_MASK        = (0x7U << 13),
    EFPGA_SLOT_CTRL_WDOG_DM_EN         = (1U << 16),
    EFPGA_SLOT_CTRL_WDOG_CS_EN         = (1U << 17),
    EFPGA_SLOT_CTRL_WDOG_DS_EN         = (1U << 18),
    EFPGA_SLOT_CTRL_WDOG_CM_EN         = (1U << 19)
};

/**
 * @brief SLOT_STATUS & FAULT_CLEAR register bit positions (mgr_base + 0x1008 / 0x100C).
 * Watchdog bits [31:16] use a universal layout across all parameterizations; disabled checks read 0.
 */
enum efpga_slot_status_bits {
    EFPGA_SLOT_STATUS_IS_DECOUPLED        = (1U << 0),
    EFPGA_SLOT_STATUS_HOST_ACT            = (1U << 1),
    EFPGA_SLOT_STATUS_DMA_ACT             = (1U << 2),
    EFPGA_SLOT_STATUS_PMP_R_FAULT         = (1U << 8),
    EFPGA_SLOT_STATUS_PMP_W_FAULT         = (1U << 9),

    /* DMA Master Watchdog Faults [24:16] */
    EFPGA_SLOT_STATUS_WDOG_DM_TIMEOUT     = (1U << 16),
    EFPGA_SLOT_STATUS_WDOG_DM_DROP_VALID  = (1U << 17),
    EFPGA_SLOT_STATUS_WDOG_DM_4K_CROSS    = (1U << 18),
    EFPGA_SLOT_STATUS_WDOG_DM_ILLEGAL_SZ  = (1U << 19),
    EFPGA_SLOT_STATUS_WDOG_DM_ILLEGAL_BST = (1U << 20),
    EFPGA_SLOT_STATUS_WDOG_DM_WLAST       = (1U << 21),
    EFPGA_SLOT_STATUS_WDOG_DM_WSTRB       = (1U << 22), /**< Optional: ENABLE_WDOG_WSTRB */
    EFPGA_SLOT_STATUS_WDOG_DM_UNSTABLE    = (1U << 23), /**< Optional: ENABLE_WDOG_STABILITY */
    EFPGA_SLOT_STATUS_WDOG_DM_OVERFLOW    = (1U << 24), /**< Optional: ENABLE_WDOG_OVERFLOW */

    /* Control Slave Watchdog Faults [30:25] */
    EFPGA_SLOT_STATUS_WDOG_CS_TIMEOUT     = (1U << 25),
    EFPGA_SLOT_STATUS_WDOG_CS_DROP_VALID  = (1U << 26),
    EFPGA_SLOT_STATUS_WDOG_CS_UNSOLICITED = (1U << 27),
    EFPGA_SLOT_STATUS_WDOG_CS_ILLEGAL_RSP = (1U << 28),
    EFPGA_SLOT_STATUS_WDOG_CS_UNSTABLE    = (1U << 29), /**< Optional: ENABLE_WDOG_STABILITY */
    EFPGA_SLOT_STATUS_WDOG_CS_OVERFLOW    = (1U << 30), /**< Optional: ENABLE_WDOG_OVERFLOW */

    /* SoC-Side Truncated Watchdog Fault [31] */
    EFPGA_SLOT_STATUS_WDOG_SOC            = (1U << 31), /**< Optional: ENABLE_WDOG_CTRL_MASTER || ENABLE_WDOG_DMA_SLAVE */
    EFPGA_SLOT_STATUS_WDOG_ALL_MASK       = (0xFFFFU << 16)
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

typedef struct {
    const uint8_t *data;
    size_t bin_size;
} efpga_subsystem_fragment_t;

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

typedef struct {
    bool is_decoupled;
    bool host_active;
    bool dma_active;
    bool pmp_read_fault;
    bool pmp_write_fault;
    bool wdog_fault;
    uint16_t wdog_faults; /**< Raw universal watchdog fault bits (SLOT_STATUS[31:16] >> 16) */
} efpga_subsystem_slot_state_t;

typedef struct {
    bool axi_in_progress;
    bool uart_in_progress;
    bool axi_configured;
    bool uart_configured;
    bool last_src_is_uart;
    uint8_t fsm_state;    /**< enum efpga_config_fsm_state (0..3) */
    uint32_t word_count;  /**< Running bitstream word counter from CONFIG_COUNT */
} efpga_subsystem_config_status_t;

/* ===============================================================================================
 * Driver API Functions
 * =============================================================================================== */

uint32_t efpga_subsystem_init(uintptr_t mgr_base);
int efpga_subsystem_get_capabilities(uintptr_t mgr_base, efpga_subsystem_capabilities_t *caps);
int efpga_subsystem_decouple(uintptr_t mgr_base, bool force, uint32_t timeout_cycles);
void efpga_subsystem_recouple(uintptr_t mgr_base);
int efpga_subsystem_recouple_checked(uintptr_t mgr_base, uint32_t timeout_cycles);

int efpga_subsystem_load_bitstream(uintptr_t mgr_base, const uint8_t *bitstream_bytes, size_t byte_count);
int efpga_subsystem_load_bitstream_dma_window(uintptr_t mgr_base, const uint32_t *words, size_t word_count);
int efpga_subsystem_load_fragments(uintptr_t mgr_base,
                                   const efpga_subsystem_fragment_t *fragments,
                                   size_t num_fragments);

void efpga_subsystem_set_soft_reset(uintptr_t mgr_base, bool assert_reset);
void efpga_subsystem_set_slot_reset(uintptr_t mgr_base, uint32_t reset_mask);
uint32_t efpga_subsystem_get_slot_reset(uintptr_t mgr_base);

int efpga_subsystem_get_slot_state(uintptr_t mgr_base, efpga_subsystem_slot_state_t *state);
void efpga_subsystem_clear_faults(uintptr_t mgr_base,
                                  bool clear_pmp_r, bool clear_pmp_w, bool clear_wdog);
void efpga_subsystem_clear_fault_mask(uintptr_t mgr_base, uint32_t raw_w1c_mask);

int efpga_subsystem_set_pmp_enable(uintptr_t mgr_base, bool enable);
int efpga_subsystem_set_pmp_region(uintptr_t mgr_base, uint32_t region,
                                   uint32_t start_addr, uint32_t end_addr,
                                   bool read_en, bool write_en, bool req_priv, bool req_sec);
int efpga_subsystem_set_wdog_enable(uintptr_t mgr_base, uint8_t wdog_mask);
int efpga_subsystem_set_wb_bridges(uintptr_t mgr_base, bool wb_slave_en, bool wb_master_en);
int efpga_subsystem_set_usr_irq_en(uintptr_t mgr_base, bool enable);
int efpga_subsystem_set_pmod_en(uintptr_t mgr_base, bool enable);

void efpga_subsystem_write_debug_io(uintptr_t mgr_base, uint32_t val);
uint32_t efpga_subsystem_read_debug_io(uintptr_t mgr_base);

/**
 * @brief Configure slot AXI DMA protection bits (AxPROT).
 * @return 0 on success, -1 on invalid parameters, -2 if slot is not decoupled.
 */
int efpga_subsystem_set_dma_prot(uintptr_t mgr_base, uint8_t awprot, uint8_t arprot);
int efpga_subsystem_get_dma_prot(uintptr_t mgr_base, uint8_t *awprot, uint8_t *arprot);

int efpga_subsystem_get_config_status(uintptr_t mgr_base, efpga_subsystem_config_status_t *status);
bool efpga_subsystem_is_uart_config_active(uintptr_t mgr_base);
int efpga_subsystem_wait_config_idle(uintptr_t mgr_base, uint32_t timeout_cycles);
const char *efpga_subsystem_fsm_state_str(uint8_t fsm_state);
void efpga_subsystem_clear_config_status(uintptr_t mgr_base,
                                         bool clear_axi_configured,
                                         bool clear_uart_configured,
                                         bool clear_config_count);

#ifdef __cplusplus
}
#endif

#endif /* EFPGA_SUBSYSTEM_HAL_H */
