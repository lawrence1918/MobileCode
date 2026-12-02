#include "qcow2_overlay.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define QCOW2_MAGIC 0x514649FBu /* "QFI\xfb" */
#define QCOW2_EXT_MAGIC_BACKING_FORMAT 0xE2792ACAu
#define QCOW2_EXT_MAGIC_END 0x00000000u

static uint16_t read_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | p[1]);
}

static uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static uint64_t read_be64(const uint8_t *p) {
    return ((uint64_t)read_be32(p) << 32) | read_be32(p + 4);
}

static void write_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)(v & 0xFF);
}

static void write_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)((v >> 16) & 0xFF);
    p[2] = (uint8_t)((v >> 8) & 0xFF);
    p[3] = (uint8_t)(v & 0xFF);
}

static void write_be64(uint8_t *p, uint64_t v) {
    write_be32(p, (uint32_t)(v >> 32));
    write_be32(p + 4, (uint32_t)(v & 0xFFFFFFFFu));
}

int mc_qcow2_inspect(const char *path, mc_qcow2_info_t *out_info) {
    if (!path || !out_info) return -EINVAL;
    memset(out_info, 0, sizeof(*out_info));

    int fd = open(path, O_RDONLY);
    if (fd < 0) return -errno;

    uint8_t hdr[104];
    ssize_t n = read(fd, hdr, sizeof(hdr));
    close(fd);
    if (n < 72) return -EINVAL;

    if (read_be32(hdr + 0) != QCOW2_MAGIC) return -EINVAL;

    uint32_t version = read_be32(hdr + 4);
    if (version != 2 && version != 3) return -ENOTSUP;

    out_info->version = version;
    out_info->has_backing_file = (read_be64(hdr + 8) != 0 && read_be32(hdr + 16) > 0);
    out_info->cluster_bits = read_be32(hdr + 20);
    out_info->virtual_size_bytes = read_be64(hdr + 24);
    (void)read_be16;
    return 0;
}

int mc_qcow2_create_overlay(const char *base_qcow2_path,
                            const char *backing_file_name,
                            const char *overlay_qcow2_path) {
    if (!base_qcow2_path || !backing_file_name || !overlay_qcow2_path) return -EINVAL;

    mc_qcow2_info_t base_info;
    int rc = mc_qcow2_inspect(base_qcow2_path, &base_info);
    if (rc != 0) return rc;

    uint32_t cluster_bits = base_info.cluster_bits;
    if (cluster_bits < 9 || cluster_bits > 21) cluster_bits = 16; /* Default 64 KiB */
    uint64_t cluster_size = 1ULL << cluster_bits;

    size_t backing_len = strlen(backing_file_name);
    if (backing_len == 0 || backing_len > 1023 || 128 + backing_len > cluster_size) {
        return -ENAMETOOLONG;
    }

    /* Calculate L1 table geometry */
    uint64_t l2_entries = cluster_size / 8ULL;
    uint64_t bytes_per_l1_entry = l2_entries * cluster_size;
    uint64_t l1_size = (base_info.virtual_size_bytes + bytes_per_l1_entry - 1) / bytes_per_l1_entry;
    if (l1_size == 0) l1_size = 1;
    uint64_t l1_bytes = l1_size * 8ULL;
    uint64_t l1_clusters = (l1_bytes + cluster_size - 1) / cluster_size;

    uint64_t refcount_table_offset = 1ULL * cluster_size;
    uint64_t refcount_block_offset = 2ULL * cluster_size;
    uint64_t l1_table_offset = 3ULL * cluster_size;
    uint64_t total_clusters = 3ULL + l1_clusters;
    uint64_t total_file_bytes = total_clusters * cluster_size;

    uint8_t *buf = (uint8_t *)calloc(1, (size_t)total_file_bytes);
    if (!buf) return -ENOMEM;

    /* Cluster 0: QCOW2 v3 header (104 bytes) + Backing Format Extension (16 bytes) + End (8 bytes) */
    uint64_t backing_offset = 128;
    write_be32(buf + 0, QCOW2_MAGIC);
    write_be32(buf + 4, 3); /* version = 3 */
    write_be64(buf + 8, backing_offset);
    write_be32(buf + 16, (uint32_t)backing_len);
    write_be32(buf + 20, cluster_bits);
    write_be64(buf + 24, base_info.virtual_size_bytes);
    write_be32(buf + 32, 0); /* crypt_method = none */
    write_be32(buf + 36, (uint32_t)l1_size);
    write_be64(buf + 40, l1_table_offset);
    write_be64(buf + 48, refcount_table_offset);
    write_be32(buf + 56, 1); /* refcount_table_clusters = 1 */
    write_be32(buf + 60, 0); /* nb_snapshots = 0 */
    write_be64(buf + 64, 0); /* snapshots_offset = 0 */
    write_be64(buf + 72, 0); /* incompatible_features */
    write_be64(buf + 80, 0); /* compatible_features */
    write_be64(buf + 88, 0); /* autoclear_features */
    write_be32(buf + 96, 4); /* refcount_order = 4 (16-bit refcounts) */
    write_be32(buf + 100, 104); /* header_length = 104 */

    /* Header extension: Backing File Format = "qcow2" (5 bytes + 3 zero padding bytes) */
    write_be32(buf + 104, QCOW2_EXT_MAGIC_BACKING_FORMAT);
    write_be32(buf + 108, 5);
    memcpy(buf + 112, "qcow2", 5);
    /* Header extension terminator */
    write_be32(buf + 120, QCOW2_EXT_MAGIC_END);
    write_be32(buf + 124, 0);

    /* Backing file path at byte 128 */
    memcpy(buf + backing_offset, backing_file_name, backing_len);

    /* Cluster 1: Refcount table -> entry 0 points to Cluster 2 */
    write_be64(buf + refcount_table_offset, refcount_block_offset);

    /* Cluster 2: Refcount block -> mark clusters 0..(total_clusters-1) with refcount 1 */
    uint64_t max_refcount_entries = cluster_size / 2ULL;
    for (uint64_t i = 0; i < total_clusters && i < max_refcount_entries; ++i) {
        write_be16(buf + refcount_block_offset + (i * 2ULL), 1);
    }

    /* Cluster 3..: L1 table left all-zero so all reads CoW-fallback to base image */
    int out_fd = open(overlay_qcow2_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out_fd < 0) {
        int err = -errno;
        free(buf);
        return err;
    }

    size_t written = 0;
    while (written < total_file_bytes) {
        ssize_t w = write(out_fd, buf + written, (size_t)total_file_bytes - written);
        if (w < 0) {
            if (errno == EINTR) continue;
            int err = -errno;
            close(out_fd);
            free(buf);
            return err;
        }
        written += (size_t)w;
    }

    close(out_fd);
    free(buf);
    return 0;
}
