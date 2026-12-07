#!/usr/bin/env bash
# ==============================================================================
# CrocoScale SoC — Reproducible Upstream NEORV32 RTL & Bootloader Sync Utility
# ==============================================================================
# Fetches an exact commit-pinned revision of stnolting/neorv32 in an isolated
# temporary directory, synchronizes the VHDL CPU core and XBUS-to-AXI4 bridge,
# compiles the matching internal UART bootloader ROM image linked for CrocoScale
# unified AXI RAM (DMEM_EN => false), and writes a provenance manifest to
# RTL/CPU/NEORV32_VERSION.md.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Pinned upstream NEORV32 revision (update both when bumping the CPU core)
NEORV32_REPO="https://github.com/stnolting/neorv32.git"
NEORV32_COMMIT="b1f307244928161a3fca1a010af11d5a736b5339"
NEORV32_TAG="v1.13.7"

# CrocoScale unified AXI RAM scratchpad for the internal ROM bootloader:
# Placed in the top 1 KB of the base 128 KB RAM window (0x0001_FC00..0x0001_FFFF),
# above the 64 KB Zephyr executable load region (0x0000_0000..0x0000_FFFF) and
# below SOC_BITSTREAM_BASE (0x0002_0000).
BOOTLOADER_RAM_BASE="0x0001FC00"
BOOTLOADER_RAM_SIZE="1024"
BOOTLOADER_MARCH="rv32ic_zicsr_zifencei"
BOOTLOADER_MABI="ilp32"

DRY_RUN=0

print_usage() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Synchronizes RTL/CPU/ against a pinned upstream stnolting/neorv32 commit and
rebuilds RTL/CPU/bootloader/neorv32_bootrom_image.vhd for unified AXI RAM.

Options:
  -c, --commit <sha>   Override pinned 40-character upstream Git commit SHA
                       (default: ${NEORV32_COMMIT})
  -t, --tag <label>    Upstream release tag or reference label for provenance
                       (default: ${NEORV32_TAG})
  -n, --dry-run        Fetch and inspect upstream sources in /tmp without
                       modifying RTL/CPU/
  -h, --help           Show this help message and exit

Environment:
  RISCV_PREFIX         Optional RISC-V GCC prefix (auto-detected from PATH or
                       installed Zephyr SDK if omitted).
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--commit)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: '$1' requires a 40-character commit SHA." >&2
                exit 1
            fi
            NEORV32_COMMIT="$2"
            shift 2
            ;;
        -t|--tag)
            if [[ $# -lt 2 ]]; then
                echo "ERROR: '$1' requires a tag or label string." >&2
                exit 1
            fi
            NEORV32_TAG="$2"
            shift 2
            ;;
        -n|--dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            print_usage
            ;;
        *)
            echo "ERROR: Unknown argument '$1'." >&2
            exit 1
            ;;
    esac
done

if [[ ! "${NEORV32_COMMIT}" =~ ^[0-9a-fA-F]{40}$ ]]; then
    echo "ERROR: NEORV32_COMMIT must be a full 40-character hex SHA (got '${NEORV32_COMMIT}')." >&2
    exit 1
fi

# Auto-detect RISC-V cross-compiler prefix if not explicitly provided
detect_riscv_prefix() {
    if [[ -n "${RISCV_PREFIX:-}" ]] && command -v "${RISCV_PREFIX}gcc" >/dev/null 2>&1; then
        echo "${RISCV_PREFIX}"
        return 0
    fi
    for cand in riscv64-zephyr-elf- riscv-none-elf- riscv32-unknown-elf- riscv64-unknown-elf-; do
        if command -v "${cand}gcc" >/dev/null 2>&1; then
            echo "${cand}"
            return 0
        fi
    done
    if [[ -n "${ZEPHYR_SDK_INSTALL_DIR:-}" && -x "${ZEPHYR_SDK_INSTALL_DIR}/riscv64-zephyr-elf/bin/riscv64-zephyr-elf-gcc" ]]; then
        echo "${ZEPHYR_SDK_INSTALL_DIR}/riscv64-zephyr-elf/bin/riscv64-zephyr-elf-"
        return 0
    fi
    local sdk_gcc
    sdk_gcc="$(ls -1d "${HOME}"/zephyr-sdk-*/riscv64-zephyr-elf/bin/riscv64-zephyr-elf-gcc 2>/dev/null | sort -V | tail -n 1 || true)"
    if [[ -n "${sdk_gcc}" && -x "${sdk_gcc}" ]]; then
        echo "${sdk_gcc%gcc}"
        return 0
    fi
    return 1
}

RESOLVED_RISCV_PREFIX="$(detect_riscv_prefix || true)"
if [[ -z "${RESOLVED_RISCV_PREFIX}" ]]; then
    echo "ERROR: Could not locate a RISC-V GCC toolchain to build neorv32_bootrom_image.vhd." >&2
    echo "       Set RISCV_PREFIX=/path/to/riscv-none-elf- or install Zephyr SDK." >&2
    exit 1
fi

DST_CPU="${REPO_ROOT}/RTL/CPU"
DST_CORE="${DST_CPU}/core"
DST_BOOT="${DST_CPU}/bootloader"
DST_SYS="${DST_CPU}/system_integration"
MANIFEST_FILE="${DST_CPU}/NEORV32_VERSION.md"

TMP_WORK="$(mktemp -d /tmp/neorv32_sync_XXXXXX)"
cleanup() {
    rm -rf "${TMP_WORK}"
}
trap cleanup EXIT

echo "=============================================================================="
echo "CrocoScale SoC — Upstream NEORV32 Synchronization"
echo "  Repository   : ${NEORV32_REPO}"
echo "  Commit SHA   : ${NEORV32_COMMIT} (${NEORV32_TAG})"
echo "  RISC-V GCC   : ${RESOLVED_RISCV_PREFIX}gcc"
echo "  Mode         : $([[ ${DRY_RUN} -eq 1 ]] && echo 'DRY-RUN (read-only)' || echo 'APPLY')"
echo "=============================================================================="

# Perform isolated sparse fetch in native Linux /tmp so repository .git metadata
# on the host workspace is never touched.
git -C "${TMP_WORK}" init -q
git -C "${TMP_WORK}" remote add origin "${NEORV32_REPO}"
git -C "${TMP_WORK}" sparse-checkout init --cone
git -C "${TMP_WORK}" sparse-checkout set rtl/core rtl/system_integration sw/bootloader sw/common sw/lib sw/image_gen
git -C "${TMP_WORK}" fetch --depth 1 -q origin "${NEORV32_COMMIT}"
git -C "${TMP_WORK}" checkout -q FETCH_HEAD

FETCHED_SHA="$(git -C "${TMP_WORK}" rev-parse HEAD)"
if [[ "${FETCHED_SHA,,}" != "${NEORV32_COMMIT,,}" ]]; then
    echo "ERROR: Fetched commit '${FETCHED_SHA}' does not match requested '${NEORV32_COMMIT}'." >&2
    exit 1
fi

COMMIT_DATE="$(git -C "${TMP_WORK}" show -s --format=%ci HEAD)"
COMMIT_SUBJECT="$(git -C "${TMP_WORK}" show -s --format=%s HEAD)"

UPSTREAM_CORE="${TMP_WORK}/rtl/core"
UPSTREAM_BRIDGE="${TMP_WORK}/rtl/system_integration/xbus2axi4_bridge.vhd"
UPSTREAM_PKG="${UPSTREAM_CORE}/neorv32_package.vhd"
UPSTREAM_TOP="${UPSTREAM_CORE}/neorv32_top.vhd"
UPSTREAM_BLD_DIR="${TMP_WORK}/sw/bootloader"

for req_file in "${UPSTREAM_PKG}" "${UPSTREAM_TOP}" "${UPSTREAM_BRIDGE}" "${UPSTREAM_BLD_DIR}/Makefile"; do
    if [[ ! -f "${req_file}" ]]; then
        echo "ERROR: Missing expected file '${req_file#"${TMP_WORK}/"}' in upstream checkout." >&2
        exit 1
    fi
done

HW_VERSION_HEX="$(sed -nE 's/.*constant[[:space:]]+hw_version_c[[:space:]]*:.*x"([0-9a-fA-F]{8})".*/\1/p' "${UPSTREAM_PKG}" | head -n 1)"
if [[ -z "${HW_VERSION_HEX}" ]]; then
    HW_VERSION_HEX="unknown"
fi

echo "  Verified     : ${FETCHED_SHA}"
echo "  Commit Date  : ${COMMIT_DATE}"
echo "  Subject      : ${COMMIT_SUBJECT}"
echo "  HW Version   : 0x${HW_VERSION_HEX}"

# Ensure neorv32_top exposes CACHE_UC_BASE so uncached MMIO boundary (0x10000000)
# is configured cleanly via generic map in RTL/Integration/neorv32_axi_wrapper.vhd
if ! grep -Eq 'CACHE_UC_BASE[[:space:]]*:' "${UPSTREAM_TOP}"; then
    echo "ERROR: Generic 'CACHE_UC_BASE' not found in upstream neorv32_top.vhd!" >&2
    echo "       Verify uncached memory aperture configuration for this revision." >&2
    exit 1
fi

# Configure bootloader linker symbols for CrocoScale unified AXI RAM (no internal DMEM at 0x80000000).
# Append extra flags to Makefile rather than passing USER_FLAGS on the make command line,
# because GNU Make command-line variable assignments override file-level '+=' assignments.
sed -i -E \
    -e "s/__neorv32_ram_base=0x[0-9a-fA-F]+/__neorv32_ram_base=${BOOTLOADER_RAM_BASE}/g" \
    -e "s/__neorv32_ram_size=[0-9a-zA-Z]+/__neorv32_ram_size=${BOOTLOADER_RAM_SIZE}/g" \
    "${UPSTREAM_BLD_DIR}/Makefile"
printf '\nUSER_FLAGS += -DSPI_FLASH_EN=0 -DTWI_FLASH_EN=0\n' >> "${UPSTREAM_BLD_DIR}/Makefile"

echo "  Bootloader   : Building neorv32_bootrom_image.vhd (RAM=${BOOTLOADER_RAM_BASE}, ${BOOTLOADER_RAM_SIZE} B)..."
make -s -C "${UPSTREAM_BLD_DIR}" \
    RISCV_PREFIX="${RESOLVED_RISCV_PREFIX}" \
    MARCH="${BOOTLOADER_MARCH}" \
    MABI="${BOOTLOADER_MABI}" \
    clean_all elf bl_image >/dev/null

# Verify linked ROM (.text @ 0xffe00000) and unified AXI RAM (.bss @ 0x0001fc00) addresses
ELF_SECTIONS="$("${RESOLVED_RISCV_PREFIX}readelf" -S "${UPSTREAM_BLD_DIR}/main.elf")"
if ! echo "${ELF_SECTIONS}" | grep -Eq '\.text[[:space:]]+PROGBITS[[:space:]]+ffe00000'; then
    echo "ERROR: Bootloader .text section is not linked at 0xffe00000!" >&2
    exit 1
fi
EXPECTED_RAM_HEX="$(printf '%08x' "$((BOOTLOADER_RAM_BASE))")"
if ! echo "${ELF_SECTIONS}" | grep -Eq "\.(data|bss)[[:space:]]+(PROGBITS|NOBITS)[[:space:]]+${EXPECTED_RAM_HEX}"; then
    echo "ERROR: Bootloader RAM section is not linked at 0x${EXPECTED_RAM_HEX}!" >&2
    exit 1
fi

BUILT_BOOTIMG="${UPSTREAM_BLD_DIR}/neorv32_bootrom_image.vhd"
if [[ ! -f "${BUILT_BOOTIMG}" ]]; then
    echo "ERROR: Bootloader build did not produce ${BUILT_BOOTIMG}." >&2
    exit 1
fi

BLD_BYTES="$(sed -nE 's/.*constant[[:space:]]+image_size_c[[:space:]]*:[[:space:]]*natural[[:space:]]*:=[[:space:]]*([0-9]+);.*/\1/p' "${BUILT_BOOTIMG}" | head -n 1)"
echo "  Bootrom Size : ${BLD_BYTES:-unknown} bytes"

CORE_VHD_COUNT=0
for f in "${UPSTREAM_CORE}"/*.vhd; do
    if [[ "$(basename "${f}")" != "neorv32_bootrom_image.vhd" ]]; then
        CORE_VHD_COUNT=$((CORE_VHD_COUNT + 1))
    fi
done
echo "  Core Files   : ${CORE_VHD_COUNT} VHDL units (+1 custom-linked bootloader ROM, +1 AXI4 bridge)"

if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo ""
    echo "[DRY-RUN] Upstream RTL and unified-RAM bootloader verified cleanly. No workspace files modified."
    exit 0
fi

mkdir -p "${DST_CORE}" "${DST_BOOT}" "${DST_SYS}"

# Remove stale core VHDL units prior to copying so retired upstream modules do not linger
rm -f "${DST_CORE}"/*.vhd

for f in "${UPSTREAM_CORE}"/*.vhd; do
    base="$(basename "${f}")"
    if [[ "${base}" != "neorv32_bootrom_image.vhd" ]]; then
        cp "${f}" "${DST_CORE}/${base}"
    fi
done

cp "${BUILT_BOOTIMG}" "${DST_BOOT}/neorv32_bootrom_image.vhd"
cp "${UPSTREAM_BRIDGE}" "${DST_SYS}/xbus2axi4_bridge.vhd"

# Emit provenance and documentation reference manifest
cat << EOF > "${MANIFEST_FILE}"
# NEORV32 CPU Core — Upstream Provenance & Adaptation Manifest

This file is automatically generated by [\`scripts/update_neorv32.sh\`](../../scripts/update_neorv32.sh).
Do not edit manually; re-run \`scripts/update_neorv32.sh\` when updating the CPU core.

## Upstream Revision

| Field | Value |
| :--- | :--- |
| **Upstream Repository** | ${NEORV32_REPO%.git} |
| **Pinned Commit SHA** | \`${FETCHED_SHA}\` |
| **Release / Reference Tag** | \`${NEORV32_TAG}\` |
| **Upstream Commit Date** | \`${COMMIT_DATE}\` |
| **Upstream Commit Subject** | ${COMMIT_SUBJECT} |
| **\`hw_version_c\` BCD ID** | \`0x${HW_VERSION_HEX}\` |

## Matching Documentation Links

- **Exact Source Tree at Commit**: https://github.com/stnolting/neorv32/tree/${FETCHED_SHA}
- **AsciiDoc Datasheet & User Guide Sources**: https://github.com/stnolting/neorv32/tree/${FETCHED_SHA}/docs
- **Official Release Assets (Prebuilt PDF Datasheet & User Guide)**: https://github.com/stnolting/neorv32/releases/tag/${NEORV32_TAG}

## Synchronized File Mapping

- \`rtl/core/*.vhd\` (excluding \`neorv32_bootrom_image.vhd\`) -> \`RTL/CPU/core/*.vhd\` (${CORE_VHD_COUNT} files, verbatim upstream)
- \`rtl/system_integration/xbus2axi4_bridge.vhd\` -> \`RTL/CPU/system_integration/xbus2axi4_bridge.vhd\` (verbatim upstream)
- \`sw/bootloader/\` -> compiled to \`RTL/CPU/bootloader/neorv32_bootrom_image.vhd\` (${BLD_BYTES:-unknown} B)

## CrocoScale SoC Integration Notes

- **Unmodified Core RTL**: All files under \`RTL/CPU/core/\` and \`RTL/CPU/system_integration/\` are verbatim upstream sources from commit \`${FETCHED_SHA}\`.
- **Unified AXI RAM Bootloader (\`neorv32_bootrom_image.vhd\`)**: Because CrocoScale SoC sets \`DMEM_EN => false\` and maps unified System RAM starting at \`0x0000_0000\` over XBUS/AXI4 (nothing mapped at upstream's default \`0x8000_0000\`), \`scripts/update_neorv32.sh\` compiles \`sw/bootloader\` from commit \`${FETCHED_SHA}\` with \`__neorv32_ram_base=${BOOTLOADER_RAM_BASE}\`, \`__neorv32_ram_size=${BOOTLOADER_RAM_SIZE}\`, \`-DSPI_FLASH_EN=0 -DTWI_FLASH_EN=0\` (\`-march=${BOOTLOADER_MARCH} -mabi=${BOOTLOADER_MABI}\`).
- **Uncached MMIO Boundary (\`CACHE_UC_BASE\`)**: Configured via generic map (\`CACHE_UC_BASE => x"10000000"\`) in [\`RTL/Integration/neorv32_axi_wrapper.vhd\`](../Integration/neorv32_axi_wrapper.vhd) so \`0x0000_0000 .. 0x0FFF_FFFF\` (System RAM) is cached (I-Cache + Write-Back D-Cache with AXI4 bursts) while \`0x1000_0000 .. 0xFFFF_FFFF\` (\`efpga_manager\`, eFPGA Slot apertures, and NEORV32 internal IO) bypasses caches directly.
EOF

echo ""
echo "[OK] Synchronized NEORV32 (${NEORV32_TAG} @ ${FETCHED_SHA:0:12}) and unified-RAM bootrom into RTL/CPU/."
echo "[OK] Wrote provenance manifest to RTL/CPU/NEORV32_VERSION.md."
