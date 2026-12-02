#ifndef MOBILECODE_QEMU_BRIDGE_H
#define MOBILECODE_QEMU_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct mc_qemu_instance mc_qemu_instance_t;

typedef enum {
    MC_QEMU_STATE_STOPPED = 0,
    MC_QEMU_STATE_STARTING = 1,
    MC_QEMU_STATE_RUNNING = 2,
    MC_QEMU_STATE_STOPPING = 3,
    MC_QEMU_STATE_ERROR = 4
} mc_qemu_state_t;

typedef struct {
    const char *kernel_path;          /* ARM64 Linux Image */
    const char *initrd_path;          /* Optional initramfs */
    const char *overlay_qcow2_path;   /* Writable CoW overlay pointing to base-debian-arm64.qcow2 */
    const char *workspace_host_path;  /* iOS Documents/Workspaces shared via Virtio-9P */
    const char *qmp_socket_path;      /* Optional QMP control socket path */
    uint32_t memory_mb;               /* Clamped to 384..4096 MB (dynamically sized from host Jetsam limit) */
    uint32_t vcpu_count;              /* Typically 2..4 */
    uint32_t tcg_tb_size_mb;          /* TCG translation block cache size (e.g. 64 MB) */
    bool enable_tcg_multi_thread;     /* -accel tcg,thread=multi */
    bool enable_virtio_9p;            /* Mount workspace_host_path as mount_tag=workspace */
    const char *log_dir_path;         /* Optional: writes console.log (guest serial) and qemu.log (QEMU stderr) */
    const char *data_disk_path;       /* Optional: sparse raw data disk (/dev/vdb -> /data) for CLIs & caches */
} mc_qemu_config_t;

typedef struct {
    int ch0_host_fd; /* Host end of Virtio-Serial Channel 0 (/dev/vport0p1 raw PTY stream) */
    int ch1_host_fd; /* Host end of Virtio-Serial Channel 1 (/dev/vport0p2 JSON-RPC/ACP bus) */
} mc_qemu_channels_t;

/* Create/destroy QEMU engine handle. */
mc_qemu_instance_t *mc_qemu_create(const mc_qemu_config_t *config);
void mc_qemu_destroy(mc_qemu_instance_t *inst);

/* Build deterministic QEMU CLI argument vector (useful for libqemu qemu_init & diagnostics). */
size_t mc_qemu_build_argv(const mc_qemu_config_t *config,
                          const char *ch0_chardev_spec,
                          const char *ch1_chardev_spec,
                          char **out_argv,
                          size_t max_argv);
void mc_qemu_free_argv(char **argv, size_t argc);

/* Start/stop VM on a dedicated native pthread.
 * Populates out_channels with host-side socketpair FDs for Channel 0 & Channel 1. */
int mc_qemu_start(mc_qemu_instance_t *inst, mc_qemu_channels_t *out_channels);
int mc_qemu_stop(mc_qemu_instance_t *inst);
mc_qemu_state_t mc_qemu_get_state(const mc_qemu_instance_t *inst);

/* Slirp dynamic port forwarding rules via QMP/Slirp backend. */
int mc_qemu_slirp_add_hostfwd(mc_qemu_instance_t *inst,
                              const char *bind_addr,
                              uint16_t host_port,
                              uint16_t guest_port);
int mc_qemu_slirp_remove_hostfwd(mc_qemu_instance_t *inst,
                                 const char *bind_addr,
                                 uint16_t host_port);

/* Online block device resize via QMP `block_resize` (e.g. device_id = "datadisk"). */
int mc_qemu_block_resize(mc_qemu_instance_t *inst,
                         const char *device_id,
                         uint64_t new_size_bytes);

/* Returns true if the QEMU system emulator could be loaded: either linked statically
 * (MOBILECODE_HAS_LIBQEMU) or dlopen'ed at runtime from
 * <app>/Frameworks/qemu-aarch64-softmmu.framework (UTM's iOS build), or from $MC_QEMU_DYLIB. */
bool mc_qemu_has_native_libqemu(void);

/* Human readable reason when mc_qemu_has_native_libqemu() is false, or after QEMU exited. */
const char *mc_qemu_last_error(void);

/* Returns guest-side channel FDs when running in embedded loopback/test mode (-1 otherwise). */
int mc_qemu_get_test_guest_ch0_fd(const mc_qemu_instance_t *inst);
int mc_qemu_get_test_guest_ch1_fd(const mc_qemu_instance_t *inst);

#ifdef __cplusplus
}
#endif

#endif /* MOBILECODE_QEMU_BRIDGE_H */
