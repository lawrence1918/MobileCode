#ifndef MOBILECODE_GIT2_BRIDGE_H
#define MOBILECODE_GIT2_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Returns true if linked with real static libgit2.a for iOS. */
bool mc_git2_is_available(void);

/* Initialize / shutdown libgit2 global state. */
int mc_git2_global_init(void);
void mc_git2_global_shutdown(void);

/* Create a new Git worktree at worktree_path on branch_name from repo_path.
 * Returns 0 on success, negative error code on failure. */
int mc_git2_worktree_add(const char *repo_path,
                         const char *worktree_name,
                         const char *worktree_path,
                         const char *branch_name,
                         char *err_buf,
                         size_t err_buf_len);

/* Prune & remove a Git worktree by name. */
int mc_git2_worktree_prune(const char *repo_path,
                           const char *worktree_name,
                           char *err_buf,
                           size_t err_buf_len);

/* Generate unified diff patch text for working tree changes in worktree_path.
 * Caller must free *out_patch with mc_git2_free_string(). */
int mc_git2_diff_workdir_patch(const char *worktree_path,
                               char **out_patch,
                               char *err_buf,
                               size_t err_buf_len);

void mc_git2_free_string(char *str);

#ifdef __cplusplus
}
#endif

#endif /* MOBILECODE_GIT2_BRIDGE_H */
