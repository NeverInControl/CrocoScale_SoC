#include "efpga_subsystem_hal.h"

#define EFPGA_WDOG_EN_ALL_MASK (EFPGA_SLOT_CTRL_WDOG_DM_EN | EFPGA_SLOT_CTRL_WDOG_CS_EN | \
                                EFPGA_SLOT_CTRL_WDOG_DS_EN | EFPGA_SLOT_CTRL_WDOG_CM_EN)
#define EFPGA_FAULT_ANY_MASK   (EFPGA_SLOT_STATUS_PMP_R_FAULT | EFPGA_SLOT_STATUS_PMP_W_FAULT | \
                                EFPGA_SLOT_STATUS_WDOG_ALL_MASK)
#define EFPGA_CFG_SPIN_LIMIT   4096U

static inline uint8_t efpga_extract_fsm_state(uint32_t csr) {
    return (uint8_t)((csr & EFPGA_CONFIG_STATUS_FSM_STATE_MASK) >> EFPGA_CONFIG_STATUS_FSM_STATE_SHIFT);
}

static int efpga_prepare_config_stream(uintptr_t mgr_base, uint32_t *initial_count_out) {
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);

    if ((dev->CONFIG_STATUS & EFPGA_CONFIG_STATUS_UART_IN_PROGRESS) != 0U) {
        return EFPGA_ERR_UART_BUSY;
    }

    /* Isolate fabric from interconnect prior to configuration */
    if (efpga_subsystem_decouple(mgr_base, false, 100000U) != EFPGA_OK) {
        return EFPGA_ERR_DECOUPLE_TIMEOUT;
    }

    if ((dev->CONFIG_STATUS & EFPGA_CONFIG_STATUS_UART_IN_PROGRESS) != 0U) {
        return EFPGA_ERR_UART_BUSY;
    }

    /* Clear latched AXI_CONFIGURED so post-stream verification reflects this load only */
    dev->CONFIG_CLR = EFPGA_CONFIG_CLR_AXI_CONFIGURED;
    *initial_count_out = dev->CONFIG_COUNT;
    return EFPGA_OK;
}

static int efpga_finalize_config_stream(uintptr_t mgr_base, uint32_t initial_count, uint32_t expected_words) {
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);

    uint32_t words_written = dev->CONFIG_COUNT - initial_count;
    if (words_written != expected_words) {
        return EFPGA_ERR_WORD_COUNT;
    }

    /* Wait for final FrameStrobe pulse and desync settling before inspecting status */
    uint32_t csr = 0U;
    for (uint32_t spin = 0U; spin < EFPGA_CFG_SPIN_LIMIT; spin++) {
        csr = dev->CONFIG_STATUS;
        if ((csr & EFPGA_CONFIG_STATUS_UART_IN_PROGRESS) != 0U) {
            return EFPGA_ERR_UART_BUSY;
        }
        if ((csr & EFPGA_CONFIG_STATUS_AXI_IN_PROGRESS) == 0U &&
            efpga_extract_fsm_state(csr) != EFPGA_CONFIG_FSM_WAIT_STROBE) {
            break;
        }
    }

    csr = dev->CONFIG_STATUS;
    if ((csr & (EFPGA_CONFIG_STATUS_UART_IN_PROGRESS | EFPGA_CONFIG_STATUS_LAST_SRC_UART)) != 0U) {
        return EFPGA_ERR_UART_BUSY;
    }

    if ((csr & EFPGA_CONFIG_STATUS_AXI_CONFIGURED) == 0U ||
        efpga_extract_fsm_state(csr) != EFPGA_CONFIG_FSM_UNSYNCED) {
        return EFPGA_ERR_CONFIG_INCOMPLETE;
    }

    return efpga_subsystem_recouple_checked(mgr_base, 1024U);
}

uint32_t efpga_subsystem_init(uintptr_t mgr_base) {
    if (mgr_base == 0U) {
        return 0U;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t hw_ver = dev->HW_VERSION;
    if ((hw_ver & EFPGA_SUBSYSTEM_HW_VERSION_MASK) != EFPGA_SUBSYSTEM_HW_VERSION_MAGIC) {
        return 0U;
    }
    return hw_ver;
}

void efpga_subsystem_set_soft_reset(uintptr_t mgr_base, bool assert_reset) {
    if (mgr_base == 0U) {
        return;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    if (assert_reset) {
        dev->SLOT_RESET |= EFPGA_SLOT_RESET_ALL_MASK;
    } else {
        dev->SLOT_RESET &= ~EFPGA_SLOT_RESET_ALL_MASK;
    }
}

void efpga_subsystem_set_slot_reset(uintptr_t mgr_base, uint32_t reset_mask) {
    if (mgr_base == 0U) {
        return;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    dev->SLOT_RESET = reset_mask;
}

uint32_t efpga_subsystem_get_slot_reset(uintptr_t mgr_base) {
    if (mgr_base == 0U) {
        return 0U;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    return dev->SLOT_RESET;
}

int efpga_subsystem_decouple(uintptr_t mgr_base, bool force, uint32_t timeout_cycles) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);

    uint32_t ctrl = dev->SLOT_CTRL;
    if (force) {
        ctrl |= EFPGA_SLOT_CTRL_DECOUPLE_FORCE;
        ctrl &= ~EFPGA_SLOT_CTRL_DECOUPLE_REQ;
    } else {
        ctrl |= EFPGA_SLOT_CTRL_DECOUPLE_REQ;
        ctrl &= ~EFPGA_SLOT_CTRL_DECOUPLE_FORCE;
    }
    dev->SLOT_CTRL = ctrl;

    while (timeout_cycles > 0U) {
        if ((dev->SLOT_STATUS & EFPGA_SLOT_STATUS_IS_DECOUPLED) != 0U) {
            return EFPGA_OK;
        }
        timeout_cycles--;
    }

    return EFPGA_ERR_DECOUPLE_TIMEOUT;
}

void efpga_subsystem_recouple(uintptr_t mgr_base) {
    if (mgr_base == 0U) {
        return;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t ctrl = dev->SLOT_CTRL;
    ctrl &= ~(EFPGA_SLOT_CTRL_DECOUPLE_REQ | EFPGA_SLOT_CTRL_DECOUPLE_FORCE);
    dev->SLOT_CTRL = ctrl;
}

int efpga_subsystem_recouple_checked(uintptr_t mgr_base, uint32_t timeout_cycles) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);

    /* Never expose a fabric while AXI or UART configuration is actively shifting frames */
    if ((dev->CONFIG_STATUS & (EFPGA_CONFIG_STATUS_AXI_IN_PROGRESS |
                               EFPGA_CONFIG_STATUS_UART_IN_PROGRESS)) != 0U) {
        return EFPGA_ERR_UART_BUSY;
    }

    efpga_subsystem_recouple(mgr_base);

    uint32_t tries = (timeout_cycles > 0U) ? timeout_cycles : 1U;
    uint32_t stat = 0U;
    while (tries > 0U) {
        stat = dev->SLOT_STATUS;
        if ((stat & EFPGA_SLOT_STATUS_IS_DECOUPLED) == 0U) {
            return EFPGA_OK;
        }
        tries--;
    }

    if ((stat & EFPGA_FAULT_ANY_MASK) != 0U) {
        return EFPGA_ERR_FAULT_LOCKED;
    }
    return EFPGA_ERR_DECOUPLE_TIMEOUT;
}

int efpga_subsystem_get_capabilities(uintptr_t mgr_base, efpga_subsystem_capabilities_t *caps) {
    if (!caps || mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }

    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    bool was_decoupled = (dev->SLOT_STATUS & EFPGA_SLOT_STATUS_IS_DECOUPLED) != 0U;
    uint32_t orig_ctrl = dev->SLOT_CTRL;
    if (!was_decoupled) {
        if (efpga_subsystem_decouple(mgr_base, false, 100000U) != EFPGA_OK) {
            dev->SLOT_CTRL = orig_ctrl;
            return EFPGA_ERR_DECOUPLE_TIMEOUT;
        }
    }

    uint32_t decoupled_ctrl = dev->SLOT_CTRL;
    uint32_t probe_mask = EFPGA_SLOT_CTRL_PMP_EN | EFPGA_SLOT_CTRL_WB_SLAVE_EN |
                          EFPGA_SLOT_CTRL_WB_MASTER_EN | EFPGA_WDOG_EN_ALL_MASK;

    /* Probe write-locked SLOT_CTRL bits while slot is isolated */
    dev->SLOT_CTRL = decoupled_ctrl | probe_mask;
    uint32_t probed = dev->SLOT_CTRL;
    dev->SLOT_CTRL = decoupled_ctrl;

    caps->has_pmp              = (probed & EFPGA_SLOT_CTRL_PMP_EN) != 0U;
    caps->has_wb_slave         = (probed & EFPGA_SLOT_CTRL_WB_SLAVE_EN) != 0U;
    caps->has_wb_master        = (probed & EFPGA_SLOT_CTRL_WB_MASTER_EN) != 0U;
    caps->has_wdog_dma_master  = (probed & EFPGA_SLOT_CTRL_WDOG_DM_EN) != 0U;
    caps->has_wdog_ctrl_slave  = (probed & EFPGA_SLOT_CTRL_WDOG_CS_EN) != 0U;
    caps->has_wdog_dma_slave   = (probed & EFPGA_SLOT_CTRL_WDOG_DS_EN) != 0U;
    caps->has_wdog_ctrl_master = (probed & EFPGA_SLOT_CTRL_WDOG_CM_EN) != 0U;

    caps->num_pmp_regions = 0U;
    if (caps->has_pmp) {
        for (uint32_t r = 0U; r < 16U; r++) {
            volatile uint32_t *pmp_base_reg = (volatile uint32_t *)((uintptr_t)mgr_base + EFPGA_REG_PMP_BASE(r));
            if (*pmp_base_reg == 0xBAD00002U) {
                break;
            }
            caps->num_pmp_regions++;
        }
    }

    if (!was_decoupled) {
        dev->SLOT_CTRL = orig_ctrl;
    }

    return EFPGA_OK;
}

int efpga_subsystem_load_bitstream(uintptr_t mgr_base, const uint8_t *bitstream_bytes, size_t byte_count) {
    if (!bitstream_bytes || byte_count == 0U || mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }

    uint32_t initial_count = 0U;
    int prep = efpga_prepare_config_stream(mgr_base, &initial_count);
    if (prep != EFPGA_OK) {
        return prep;
    }

    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    size_t words = (byte_count + 3U) / 4U;

    /* Hardware backpressures AXI during WAIT_STROBE and handles LE->BE translation */
    if (((uintptr_t)bitstream_bytes & 0x3U) == 0U && (byte_count & 0x3U) == 0U) {
        const uint32_t *word_stream = (const uint32_t *)bitstream_bytes;
        for (size_t i = 0U; i < words; i++) {
            dev->CONFIG_DATA = word_stream[i];
        }
    } else {
        for (size_t i = 0U; i < words; i++) {
            size_t offset = i * 4U;
            uint32_t word = 0U;
            size_t rem = (offset + 4U <= byte_count) ? 4U : (byte_count - offset);
            for (size_t b = 0U; b < rem; b++) {
                word |= ((uint32_t)bitstream_bytes[offset + b]) << (b * 8U);
            }
            dev->CONFIG_DATA = word;
        }
    }

    return efpga_finalize_config_stream(mgr_base, initial_count, (uint32_t)words);
}

int efpga_subsystem_load_bitstream_dma_window(uintptr_t mgr_base, const uint32_t *words, size_t word_count) {
    if (!words || word_count == 0U || mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }

    uint32_t initial_count = 0U;
    int prep = efpga_prepare_config_stream(mgr_base, &initial_count);
    if (prep != EFPGA_OK) {
        return prep;
    }

    volatile uint32_t *dma_win = EFPGA_CONFIG_DMA_PORT(mgr_base);
    const size_t window_words = EFPGA_CONFIG_DMA_WINDOW_SIZE / sizeof(uint32_t);
    size_t sent = 0U;

    while (sent < word_count) {
        size_t chunk = word_count - sent;
        if (chunk > window_words) {
            chunk = window_words;
        }
        for (size_t i = 0U; i < chunk; i++) {
            dma_win[i] = words[sent + i];
        }
        sent += chunk;
    }

    return efpga_finalize_config_stream(mgr_base, initial_count, (uint32_t)word_count);
}

int efpga_subsystem_load_fragments(uintptr_t mgr_base,
                                   const efpga_subsystem_fragment_t *fragments,
                                   size_t num_fragments) {
    if (!fragments || num_fragments == 0U || mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }

    size_t total_bytes = 0U;
    for (size_t f = 0U; f < num_fragments; f++) {
        if (fragments[f].data != NULL) {
            total_bytes += fragments[f].bin_size;
        }
    }
    if (total_bytes == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }

    uint32_t initial_count = 0U;
    int prep = efpga_prepare_config_stream(mgr_base, &initial_count);
    if (prep != EFPGA_OK) {
        return prep;
    }

    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t total_words = 0U;
    uint32_t staging_word = 0U;
    size_t staged_bytes = 0U;

    for (size_t f = 0U; f < num_fragments; f++) {
        const uint8_t *data = fragments[f].data;
        size_t size = fragments[f].bin_size;
        if (!data || size == 0U) {
            continue;
        }

        if (staged_bytes == 0U && (((uintptr_t)data & 0x3U) == 0U) && ((size & 0x3U) == 0U)) {
            const uint32_t *wptr = (const uint32_t *)data;
            size_t wlen = size / 4U;
            for (size_t i = 0U; i < wlen; i++) {
                dev->CONFIG_DATA = wptr[i];
            }
            total_words += (uint32_t)wlen;
            continue;
        }

        for (size_t i = 0U; i < size; i++) {
            staging_word |= ((uint32_t)data[i]) << (staged_bytes * 8U);
            staged_bytes++;
            if (staged_bytes == 4U) {
                dev->CONFIG_DATA = staging_word;
                total_words++;
                staging_word = 0U;
                staged_bytes = 0U;
            }
        }
    }

    if (staged_bytes > 0U) {
        dev->CONFIG_DATA = staging_word;
        total_words++;
    }

    return efpga_finalize_config_stream(mgr_base, initial_count, total_words);
}

int efpga_subsystem_get_slot_state(uintptr_t mgr_base, efpga_subsystem_slot_state_t *state) {
    if (!state || mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }

    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t status = dev->SLOT_STATUS;

    state->is_decoupled    = (status & EFPGA_SLOT_STATUS_IS_DECOUPLED) != 0U;
    state->host_active     = (status & EFPGA_SLOT_STATUS_HOST_ACT) != 0U;
    state->dma_active      = (status & EFPGA_SLOT_STATUS_DMA_ACT) != 0U;
    state->pmp_read_fault  = (status & EFPGA_SLOT_STATUS_PMP_R_FAULT) != 0U;
    state->pmp_write_fault = (status & EFPGA_SLOT_STATUS_PMP_W_FAULT) != 0U;
    state->wdog_faults     = (uint16_t)(status >> 16);
    state->wdog_fault      = (status & EFPGA_SLOT_STATUS_WDOG_ALL_MASK) != 0U;

    return EFPGA_OK;
}

void efpga_subsystem_clear_fault_mask(uintptr_t mgr_base, uint32_t raw_w1c_mask) {
    if (mgr_base == 0U || raw_w1c_mask == 0U) {
        return;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    dev->FAULT_CLEAR = raw_w1c_mask;
}

void efpga_subsystem_clear_faults(uintptr_t mgr_base,
                                  bool clear_pmp_r, bool clear_pmp_w, bool clear_wdog) {
    uint32_t clr_mask = 0U;
    if (clear_pmp_r) clr_mask |= EFPGA_SLOT_STATUS_PMP_R_FAULT;
    if (clear_pmp_w) clr_mask |= EFPGA_SLOT_STATUS_PMP_W_FAULT;
    if (clear_wdog)  clr_mask |= EFPGA_SLOT_STATUS_WDOG_ALL_MASK;

    efpga_subsystem_clear_fault_mask(mgr_base, clr_mask);
}

int efpga_subsystem_set_pmp_enable(uintptr_t mgr_base, bool enable) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    if ((dev->SLOT_STATUS & EFPGA_SLOT_STATUS_IS_DECOUPLED) == 0U) {
        return EFPGA_ERR_DECOUPLE_TIMEOUT;
    }

    uint32_t ctrl = dev->SLOT_CTRL;
    if (enable) ctrl |= EFPGA_SLOT_CTRL_PMP_EN;
    else        ctrl &= ~EFPGA_SLOT_CTRL_PMP_EN;
    dev->SLOT_CTRL = ctrl;

    if (enable && ((dev->SLOT_CTRL & EFPGA_SLOT_CTRL_PMP_EN) == 0U)) {
        return EFPGA_ERR_NOT_SUPPORTED;
    }
    return EFPGA_OK;
}

int efpga_subsystem_set_pmp_region(uintptr_t mgr_base, uint32_t region,
                                   uint32_t start_addr, uint32_t end_addr,
                                   bool read_en, bool write_en, bool req_priv, bool req_sec) {
    if (region >= EFPGA_PMP_NUM_REGIONS || start_addr >= end_addr || mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }

    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);

    /* Hardware security lock: PMP registers drop writes unless slot is actively decoupled */
    if ((dev->SLOT_STATUS & EFPGA_SLOT_STATUS_IS_DECOUPLED) == 0U) {
        return EFPGA_ERR_DECOUPLE_TIMEOUT;
    }

    /* Hardware stores Page Frame Number (bits [31:12]); bits [11:2] read back as 0 */
    uint32_t base_cfg = (start_addr & EFPGA_PMP_PAGE_MASK);
    if (read_en)  base_cfg |= EFPGA_PMP_BASE_READ_EN;
    if (write_en) base_cfg |= EFPGA_PMP_BASE_WRITE_EN;

    uint32_t limit_cfg = (end_addr & EFPGA_PMP_PAGE_MASK);
    if (req_priv) limit_cfg |= EFPGA_PMP_LIMIT_PRIV_REQ;
    if (req_sec)  limit_cfg |= EFPGA_PMP_LIMIT_SEC_REQ;

    dev->PMP[region].BASE  = base_cfg;
    dev->PMP[region].LIMIT = limit_cfg;

    uint32_t rb_base  = dev->PMP[region].BASE;
    uint32_t rb_limit = dev->PMP[region].LIMIT;
    if (rb_base == 0xBAD00002U || rb_limit == 0xBAD00002U ||
        rb_base != base_cfg || rb_limit != limit_cfg) {
        return EFPGA_ERR_NOT_SUPPORTED;
    }

    return EFPGA_OK;
}

int efpga_subsystem_set_wdog_enable(uintptr_t mgr_base, uint8_t wdog_mask) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    if ((dev->SLOT_STATUS & EFPGA_SLOT_STATUS_IS_DECOUPLED) == 0U) {
        return EFPGA_ERR_DECOUPLE_TIMEOUT;
    }

    uint32_t req_bits = ((uint32_t)(wdog_mask & 0xFU)) << 16;
    uint32_t ctrl = (dev->SLOT_CTRL & ~EFPGA_WDOG_EN_ALL_MASK) | req_bits;
    dev->SLOT_CTRL = ctrl;

    uint32_t actual_bits = dev->SLOT_CTRL & EFPGA_WDOG_EN_ALL_MASK;
    if ((actual_bits & req_bits) != req_bits) {
        return EFPGA_ERR_NOT_SUPPORTED;
    }
    return EFPGA_OK;
}

int efpga_subsystem_set_wb_bridges(uintptr_t mgr_base, bool wb_slave_en, bool wb_master_en) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    if ((dev->SLOT_STATUS & EFPGA_SLOT_STATUS_IS_DECOUPLED) == 0U) {
        return EFPGA_ERR_DECOUPLE_TIMEOUT;
    }

    uint32_t ctrl = dev->SLOT_CTRL;
    if (wb_slave_en)  ctrl |= EFPGA_SLOT_CTRL_WB_SLAVE_EN;
    else              ctrl &= ~EFPGA_SLOT_CTRL_WB_SLAVE_EN;
    if (wb_master_en) ctrl |= EFPGA_SLOT_CTRL_WB_MASTER_EN;
    else              ctrl &= ~EFPGA_SLOT_CTRL_WB_MASTER_EN;
    dev->SLOT_CTRL = ctrl;

    uint32_t rb = dev->SLOT_CTRL;
    if ((wb_slave_en && ((rb & EFPGA_SLOT_CTRL_WB_SLAVE_EN) == 0U)) ||
        (wb_master_en && ((rb & EFPGA_SLOT_CTRL_WB_MASTER_EN) == 0U))) {
        return EFPGA_ERR_NOT_SUPPORTED;
    }
    return EFPGA_OK;
}

int efpga_subsystem_set_usr_irq_en(uintptr_t mgr_base, bool enable) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t ctrl = dev->SLOT_CTRL;
    if (enable) ctrl |= EFPGA_SLOT_CTRL_USR_IRQ_EN;
    else        ctrl &= ~EFPGA_SLOT_CTRL_USR_IRQ_EN;
    dev->SLOT_CTRL = ctrl;
    return EFPGA_OK;
}

int efpga_subsystem_set_pmod_en(uintptr_t mgr_base, bool enable) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t ctrl = dev->SLOT_CTRL;
    if (enable) ctrl |= EFPGA_SLOT_CTRL_PMOD_EN;
    else        ctrl &= ~EFPGA_SLOT_CTRL_PMOD_EN;
    dev->SLOT_CTRL = ctrl;
    return EFPGA_OK;
}

void efpga_subsystem_write_debug_io(uintptr_t mgr_base, uint32_t val) {
    if (mgr_base == 0U) {
        return;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    dev->DEBUG_OUT = val;
}

uint32_t efpga_subsystem_read_debug_io(uintptr_t mgr_base) {
    if (mgr_base == 0U) {
        return 0U;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    return dev->DEBUG_IN;
}

int efpga_subsystem_set_dma_prot(uintptr_t mgr_base, uint8_t awprot, uint8_t arprot) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    if ((dev->SLOT_STATUS & EFPGA_SLOT_STATUS_IS_DECOUPLED) == 0U) {
        return EFPGA_ERR_DECOUPLE_TIMEOUT;
    }
    uint32_t ctrl = dev->SLOT_CTRL;
    ctrl &= ~(EFPGA_SLOT_CTRL_AWPROT_MASK | EFPGA_SLOT_CTRL_ARPROT_MASK);
    ctrl |= (((uint32_t)(awprot & 0x7U)) << EFPGA_SLOT_CTRL_AWPROT_SHIFT);
    ctrl |= (((uint32_t)(arprot & 0x7U)) << EFPGA_SLOT_CTRL_ARPROT_SHIFT);
    dev->SLOT_CTRL = ctrl;
    return EFPGA_OK;
}

int efpga_subsystem_get_dma_prot(uintptr_t mgr_base, uint8_t *awprot, uint8_t *arprot) {
    if (mgr_base == 0U || !awprot || !arprot) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t ctrl = dev->SLOT_CTRL;
    *awprot = (uint8_t)((ctrl & EFPGA_SLOT_CTRL_AWPROT_MASK) >> EFPGA_SLOT_CTRL_AWPROT_SHIFT);
    *arprot = (uint8_t)((ctrl & EFPGA_SLOT_CTRL_ARPROT_MASK) >> EFPGA_SLOT_CTRL_ARPROT_SHIFT);
    return EFPGA_OK;
}

int efpga_subsystem_get_config_status(uintptr_t mgr_base, efpga_subsystem_config_status_t *status) {
    if (mgr_base == 0U || !status) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t csr = dev->CONFIG_STATUS;

    status->axi_in_progress  = (csr & EFPGA_CONFIG_STATUS_AXI_IN_PROGRESS) != 0U;
    status->uart_in_progress = (csr & EFPGA_CONFIG_STATUS_UART_IN_PROGRESS) != 0U;
    status->axi_configured   = (csr & EFPGA_CONFIG_STATUS_AXI_CONFIGURED) != 0U;
    status->uart_configured  = (csr & EFPGA_CONFIG_STATUS_UART_CONFIGURED) != 0U;
    status->last_src_is_uart = (csr & EFPGA_CONFIG_STATUS_LAST_SRC_UART) != 0U;
    status->fsm_state        = efpga_extract_fsm_state(csr);
    status->word_count       = dev->CONFIG_COUNT;
    return EFPGA_OK;
}

bool efpga_subsystem_is_uart_config_active(uintptr_t mgr_base) {
    if (mgr_base == 0U) {
        return false;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    return (dev->CONFIG_STATUS & EFPGA_CONFIG_STATUS_UART_IN_PROGRESS) != 0U;
}

int efpga_subsystem_wait_config_idle(uintptr_t mgr_base, uint32_t timeout_cycles) {
    if (mgr_base == 0U) {
        return EFPGA_ERR_INVALID_ARG;
    }
    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t tries = (timeout_cycles > 0U) ? timeout_cycles : 1U;
    while (tries > 0U) {
        uint32_t csr = dev->CONFIG_STATUS;
        if ((csr & (EFPGA_CONFIG_STATUS_AXI_IN_PROGRESS |
                    EFPGA_CONFIG_STATUS_UART_IN_PROGRESS)) == 0U &&
            efpga_extract_fsm_state(csr) != EFPGA_CONFIG_FSM_WAIT_STROBE) {
            return EFPGA_OK;
        }
        tries--;
    }
    return EFPGA_ERR_UART_BUSY;
}

const char *efpga_subsystem_fsm_state_str(uint8_t fsm_state) {
    static const char *const names[4] = {
        "UNSYNCED", "SYNC_HDR", "WRITE_DATA", "WAIT_STROBE"
    };
    return names[fsm_state & 0x3U];
}

void efpga_subsystem_clear_config_status(uintptr_t mgr_base,
                                         bool clear_axi_configured,
                                         bool clear_uart_configured,
                                         bool clear_config_count) {
    if (mgr_base == 0U) {
        return;
    }

    mmio_efpga_manager_t *dev = EFPGA_MGR(mgr_base);
    uint32_t clr_mask = 0U;
    if (clear_axi_configured)  clr_mask |= EFPGA_CONFIG_CLR_AXI_CONFIGURED;
    if (clear_uart_configured) clr_mask |= EFPGA_CONFIG_CLR_UART_CONFIGURED;
    if (clear_config_count)    clr_mask |= EFPGA_CONFIG_CLR_CONFIG_COUNT;

    if (clr_mask != 0U) {
        dev->CONFIG_CLR = clr_mask;
    }
}
