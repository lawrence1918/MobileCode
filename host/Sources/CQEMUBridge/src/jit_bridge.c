#include "jit_bridge.h"

#include <errno.h>
#include <mach/mach.h>
#include <mach/task_info.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>

#ifdef __APPLE__
#include <TargetConditionals.h>
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR
#include <os/proc.h>
#endif

/* Darwin private syscall declaration for csops (standard across Apple JIT tooling like StikDebug/UTM) */
#define CS_OPS_STATUS 0
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#endif

mc_jit_status_t mc_jit_query_status(void) {
    mc_jit_status_t status;
    memset(&status, 0, sizeof(status));

#ifdef __APPLE__
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) == 0) {
        status.csops_succeeded = true;
        status.cs_flags = flags;
        status.is_debugged = (flags & MC_CS_DEBUGGED) != 0;
    } else {
        status.csops_succeeded = false;
        status.last_errno = errno;
    }
    struct kinfo_proc info;
    size_t isz = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &isz, NULL, 0) == 0) status.is_traced = (info.kp_proc.p_flag & P_TRACED) != 0;
#endif
    return status;
}

/* iOS 26+ TXM RX JIT Region Preparation (JIT26PrepareRegion handshake)
 * On iOS 26+ devices with TXM (Trusted Execution Monitor), an executable RX region must be
 * mapped and pre-authorized via StikDebug/debugger breakpoint handoff before QEMU TCG starts
 * emitting ARM64 machine code into the translation block buffer. */
mc_txm_region_t mc_jit_prepare_txm_region(size_t size_bytes) {
    mc_txm_region_t region;
    memset(&region, 0, sizeof(region));
    if (size_bytes == 0) {
        region.error_code = EINVAL;
        return region;
    }

    /* Page-align size */
    long page_size = sysconf(_SC_PAGESIZE);
    if (page_size <= 0) page_size = 16384;
    size_t aligned = ((size_bytes + (size_t)page_size - 1) / (size_t)page_size) * (size_t)page_size;

    /* QEMU (UTM edition) allocates and registers its own TCG code buffer: on iOS 26+ it maps the
     * buffer RX, creates an RW alias with mach_vm_remap and asks the attached debugger (StikDebug's
     * UTM script) to authorise it via `brk #0x69`. This reservation is only an inert RW placeholder
     * so callers can verify CS_DEBUGGED before booting; it is never made executable. */
    void *ptr = mmap(NULL, aligned, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);

    if (ptr == MAP_FAILED) {
        region.error_code = errno;
        return region;
    }

    region.base_address = ptr;
    region.region_size = aligned;

#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
    /* Check CS_DEBUGGED to verify StikDebug TXM authorization is active.
     * In production with StikDebug's TXM helper, a BRK #0x69 handshake with (base_address, aligned)
     * registers the RX region with TXM. Here we verify CS_DEBUGGED status safely without crashing
     * when no debugger is attached. */
    mc_jit_status_t st = mc_jit_query_status();
    region.txm_authorized = st.is_debugged;
#else
    region.txm_authorized = true;
#endif

    return region;
}

void mc_jit_release_txm_region(mc_txm_region_t *region) {
    if (!region || !region->base_address || region->region_size == 0) return;
    munmap(region->base_address, region->region_size);
    region->base_address = NULL;
    region->region_size = 0;
    region->txm_authorized = false;
}

uint64_t mc_host_phys_footprint_bytes(void) {
#ifdef __APPLE__
    task_vm_info_data_t vm_info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm_info, &count);
    if (kr == KERN_SUCCESS) {
        return (uint64_t)vm_info.phys_footprint;
    }
#endif
    return 0;
}

uint64_t mc_host_available_memory_bytes(void) {
#if defined(__APPLE__) && TARGET_OS_IOS && !TARGET_OS_SIMULATOR
    return (uint64_t)os_proc_available_memory();
#else
    /* Fallback estimate on macOS/Simulator (1 GiB simulated headroom) */
    return 1024ULL * 1024ULL * 1024ULL;
#endif
}

static int probe_map(int prot, int flags, int then_prot) {
    size_t sz = 16384;
    void *p = mmap(NULL, sz, prot, flags, -1, 0);
    if (p == MAP_FAILED) return errno;
    int rc = 0;
    if (then_prot >= 0 && mprotect(p, sz, then_prot) != 0) rc = 1000 + errno;
    munmap(p, sz);
    return rc;
}

void mc_jit_probe(char *buf, size_t len) {
    if (!buf || len == 0) return;
    int traced = 0;
#ifdef __APPLE__
    struct kinfo_proc info;
    size_t isz = sizeof(info);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    memset(&info, 0, sizeof(info));
    if (sysctl(mib, 4, &info, &isz, NULL, 0) == 0) traced = (info.kp_proc.p_flag & P_TRACED) != 0;
#endif
    mc_jit_status_t st = mc_jit_query_status();
    int jitflag = 0;
#ifdef MAP_JIT
    jitflag = MAP_JIT;
#endif
    int rx = probe_map(PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1);
    int rwx_jit = probe_map(PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | jitflag, -1);
    int rw_to_rx = probe_map(PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, PROT_READ | PROT_EXEC);
    snprintf(buf, len, "traced=%d cs_flags=0x%x debugged=%d | mmap RX=%d RWX|MAP_JIT=%d RW->mprotect RX=%d (0=ok, errno; 1000+ = mprotect errno)",
             traced, st.cs_flags, st.is_debugged, rx, rwx_jit, rw_to_rx);
}
