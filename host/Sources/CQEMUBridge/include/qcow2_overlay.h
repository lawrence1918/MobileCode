#ifndef MOBILECODE_QCOW2_OVERLAY_H
#define MOBILECODE_QCOW2_OVERLAY_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t version;
    uint32_t cluster_bits;
    uint64_t virtual_size_bytes;
    bool has_backing_file;
} mc_qcow2_info_t;

/* Inspect a QCOW2 image header (big-endian v2/v3). Returns 0 on success. */
int mc_qcow2_inspect(const char *path, mc_qcow2_info_t *out_info);

/* Create a valid QCOW2 v3 Copy-on-Write overlay image natively in-process without fork/exec
 * (critical on iOS where qemu-img cannot be spawned as a subprocess).
 * Reads virtual size & cluster_bits from base_qcow2_path and writes overlay_qcow2_path
 * referencing backing_file_name. Returns 0 on success, negative errno on error. */
int mc_qcow2_create_overlay(const char *base_qcow2_path,
                            const char *backing_file_name,
                            const char *overlay_qcow2_path);

#ifdef __cplusplus
}
#endif

#endif /* MOBILECODE_QCOW2_OVERLAY_H */
