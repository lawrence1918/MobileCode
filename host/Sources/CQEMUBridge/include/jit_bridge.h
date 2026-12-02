#ifndef MOBILECODE_JIT_BRIDGE_H
#define MOBILECODE_JIT_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Darwin CS_DEBUGGED flag from <sys/codesign.h> */
#define MC_CS_DEBUGGED 0x10000000u

typedef struct {
    bool csops_succeeded;
    uint32_t cs_flags;
    bool is_debugged;
    int last_errno;
    bool is_traced;   /* P_TRACED: a debugger is attached right now (needed for QEMU's iOS 26+ brk #0x69) */
} mc_jit_status_t;

typedef struct {
    void *base_address;
    size_t region_size;
    bool txm_authorized;
    int error_code;
} mc_txm_region_t;

/* Query current process code signing flags via Darwin csops(CS_OPS_STATUS). */
mc_jit_status_t mc_jit_query_status(void);

/* iOS 26+ TXM RX JIT region preparation (JIT26PrepareRegion protocol).
 * Allocates an executable-capable JIT backing region and prepares it for TCG codegen. */
mc_txm_region_t mc_jit_prepare_txm_region(size_t size_bytes);
void mc_jit_release_txm_region(mc_txm_region_t *region);

/* Diagnostics: tries the executable-mapping variants JIT engines use and writes a one-line
 * summary (errno per variant, P_TRACED / CS_DEBUGGED) into buf. */
void mc_jit_probe(char *buf, size_t len);

/* Query current process physical memory footprint (Mach task_vm_info phys_footprint). */
uint64_t mc_host_phys_footprint_bytes(void);

/* Query available memory headroom before Jetsam kill (uses os_proc_available_memory on iOS). */
uint64_t mc_host_available_memory_bytes(void);

#ifdef __cplusplus
}
#endif

#endif /* MOBILECODE_JIT_BRIDGE_H */
